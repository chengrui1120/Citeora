import { cloudSync, fileIo as fs, fileUri } from '@kit.CoreFileKit'
import { CloudSyncFailure, CloudSyncFeedback } from '../model/CloudSyncFailure'
import { zlib } from '@kit.BasicServicesKit'
import common from '@ohos.app.ability.common'
import deviceInfo from '@ohos.deviceInfo'
import { BusinessError } from '@kit.BasicServicesKit'
import { hilog } from '@kit.PerformanceAnalysisKit'
import util from '@ohos.util'
import { taskpool } from '@kit.ArkTS'
import { hashCloudFile } from '../utils/CloudPdfWorker'
import { OrganizationConflict, OrganizationDecision } from '../model/CloudOrganization'
import { AsyncHasher, Sha256Compat } from '../utils/Sha256Compat'
import {
  CloudStorageClient,
  WebDavClient,
  WebDavEntry,
  WebDavListResult,
  WebDavResponse
} from './WebDavClient'
import { HuaweiCloudClient } from './HuaweiCloudClient'
import {
  LibraryTransferService,
  LibraryTransferResult,
  SingleItemArchiveDescriptor
} from './LibraryTransferService'
import { CloudAutoWork, CloudSyncObjectRecord, CloudSyncTombstoneRecord, DBHelper } from '../model/DBHelper'
import { DirectoryProgress, StorageService } from './StorageService'
import { TrashService } from './TrashService'
import { LiteratureItem } from '../model/LiteratureItem'
import { RssFeed } from '../model/RssFeed'
import { Website } from '../model/Website'
import { Collection } from '../model/Collection'
import { Attachment } from '../model/Attachment'
import { Note } from '../model/Note'
import { Tag } from '../model/Tag'
import { PreferencesUtil } from '../utils/PreferencesUtil'
import { I18nUtil } from '../utils/I18nUtil'

interface MirrorFile {
  remote: string
  source: string
  text: string
  isMetadata: boolean
  objectKey: string
  itemId: number
  itemKey: string
  attachmentId: string
  sha256: string
  revision: number
  recovered?: MirrorRevision
  neutralDigest?: string
}

interface MirrorArchiveAttachment {
  attachment: Attachment
  relativePath: string
  sha256: string
}

interface MirrorArchiveItem {
  sourceId: number
  item: LiteratureItem
  collectionIds?: number[]
  tags?: Tag[]
  notes?: Array<Note | string>
  attachments: MirrorArchiveAttachment[]
}

interface MirrorArchiveRecord {
  recordType: string
  kind?: string
  schemaVersion?: number
  itemCount?: number
  attachmentCount?: number
  origin?: string
  item: MirrorArchiveItem
}

// Only the app's cache holds partial bytes. Reopening an old file without
// the corresponding in-process hash state is never allowed.
interface MirrorLookupState {
  paused: boolean
}

interface MirrorSearchStep {
  category: string
  folder: string
  depth: number
}

class MirrorSearch {
  pending: MirrorSearchStep[] = []
  fallback: MirrorSearchStep[] = []
}

class SplitDownload {
  path: string = ''
  owner: string = ''
  index: string = ''
  tag: string = ''
  received: number = 0
  digests: string[] = []
  verified: number = 0
  hasher: AsyncHasher = Sha256Compat.createHasher()
}

interface SplitZipMerge {
  itemId: number
  source: string
  alias?: boolean
  manifest: string
  transfer: WebDavResponse
  forwardVerified?: boolean
}

interface MirrorItemPlan {
  item: LiteratureItem
  segments: Array<string>
  files: Array<MirrorFile>
  pins: Map<Attachment, string>
  sizes: Map<Attachment, number>
  descriptorSuffix?: string
  recheckFolder?: boolean
  folderConflict?: boolean
  existingPairOnly?: boolean
  assignmentKey?: string
  assignedFolders?: string[]
  assignedIndex?: number
}

class MirrorFolderIndex {
  tracked: Set<string> = new Set<string>()
  siblings: Map<string, string[]> = new Map<string, string[]>()
  companions: Map<string, string[]> = new Map<string, string[]>()
  categories: Map<string, Set<string> | null> = new Map<string, Set<string> | null>()
  unsupported: Set<string> = new Set<string>()
}

class MirrorTarget {
  etag: string = ''
  predecessor: string = ''
  current: boolean = false
  staged: boolean = false
}

// Each pair or stale path gets one turn per scan, even if an earlier
// occupant conflicts. A new scan retries the failures from scratch.
class MirrorScan {
  verified: Set<string> = new Set<string>()
  rechecked: Set<string> = new Set<string>()
  finalized: Set<string> = new Set<string>()
  failed: Set<string> = new Set<string>()
  conflicts: Set<string> = new Set<string>()
  descriptors: Map<string, MirrorRevision> = new Map<string, MirrorRevision>()
  originHints: Map<string, string> = new Map<string, string>()
  unsupported: Set<string> = new Set<string>()
  assignments: Map<string, string[]> = new Map<string, string[]>()
  restrictedMembers: Set<string> = new Set<string>()
  partialGroup: string = ''
  partialChoices: Map<string, string> = new Map<string, string>()
  planOrder: Map<string, number> = new Map<string, number>()
}

interface MirrorRevision {
  etag: string
  digest: string
  // Strong validators are scoped to a resource, never to its siblings.
  path?: string
  suffix?: string
  portableDigest?: string
  origin?: string
  pdfDigest?: string
}

// Each slice must match the same strong tag. The local candidate bounds
// the bytes retained for the device-independent descriptor comparison.
class MirrorRange {
  wire: string = ''
  etag: string = ''
  checkedPdf: string = ''
  checkedTag: string = ''
  checkedDigest: string = ''
  metadataHeader: string = ''
  metadataBody: boolean = false
  longHeader: boolean = false
  metadataHasher?: AsyncHasher
  descriptorBytes?: Uint8Array
  total: number = 0
  offset: number = 0
  hasher: AsyncHasher = Sha256Compat.createHasher()
}

interface OriginalBinding {
  proof: string
  scope: string
  itemKey: string
}

interface ZipUploadReceipt {
  origin: string
  name: string
  count: number
  path: string
  itemId: number
  itemKey: string
  manifest: string
  archiveDigest: string
  revision: number
  etag: string
  pins: Map<Attachment, string>
  sizes: Map<Attachment, number>
}

/** One mirror PUT whose cloud arrival is not yet confirmed by the provider
 * transport; rolled back to 'pending' when the round fails or times out. */
interface MirrorUploadRecord {
  objectKey: string
  itemId: number
  itemKey: string
  attachmentId: string
  localPath: string
  remotePath: string
  sha256: string
  revision: number
  etag: string
}

class VisibleCloudImportState {
  changed: boolean = false
  imported: number = 0
  failed: number = 0
  lastError: string = ''
  seenFiles: Record<string, boolean> = {}
}

/** Cloud directory usage for the maintenance UI. */
export class CloudUsageInfo {
  fileCount: number = 0
  totalBytes: number = 0
  deliveredFiles: number = 0
  archiveReady: boolean = false
  objectsPdfReady: number = 0
  objectsMetaReady: number = 0
  mirrorFilesReady: number = 0
}

/** Staged restore status for the diagnostics view: shows the user where a
 * fresh device is in the metadata/PDF recovery pipeline and what is still
 * pending (usually the system's incremental record sync, not the app). */
export class RestoreStatusInfo {
  deliveredFiles: number = 0
  deliveredBytes: number = 0
  archiveReady: boolean = false
  localItems: number = 0
  itemsWithoutPdf: number = 0
  pdfsPulled: number = 0
  /** Materialized (size>0) PDFs under objects/pdf. */
  objectsPdfReady: number = 0
  /** Readable metadata.json count under objects/meta. */
  objectsMetaReady: number = 0
  /** Materialized files in the visible mirror tree. */
  mirrorFilesReady: number = 0
}

const TAG: string = 'CloudSyncService'
const DOMAIN: number = 0xA000





export interface CloudFileIssue {
  itemId: number
  count: number
  name: string
  status: number
  waiting: boolean
  download: boolean
  unconfirmedPdf?: boolean
  verifyReason?: string
  atStep?: string
}

/** Keep receipt material in memory only. A restart re-reads the mounted
 * archive and merges it normally, without trusting an old daemon result. */
interface CloudPublication {
  target: string
  started: number
  throughId?: number
  catalogRevision?: number
  manualRetries?: ManualUploadRetries
  snapshot: LibraryTransferResult
  tag: string
  digest: string
  attachmentsComplete: boolean
}

/** Only local IDs are persisted. They confer no permission to replace a remote
 * file: the normal owner, digest, version and conditional-write checks still run. */
interface AutoSyncHints {
  legacy: number[]
  retry: number[]
  cursor: number
  unchecked?: number
}

interface ManualUploadRetries {
  saved: string
  confirmed: Set<number>
}

class AutoSyncPlan {
  scope: string
  throughId: number
  catalog: boolean
  deleted: number
  dirty: Set<number>
  identity: number[]
  downloads: Set<number>
  olderCopies: Set<number>
  legacy: Set<number> = new Set<number>()
  cursor: number = 0
  unchecked: number = 0
  saved: string = ''
  pending: boolean = false
  progressed: boolean = false
  rebuildHints: boolean = false

  constructor(scope: string, work: CloudAutoWork, catalog: boolean) {
    this.scope = scope
    this.throughId = work.eventId
    this.catalog = catalog || work.hasChanges
    this.deleted = work.deleted
    this.dirty = new Set<number>(work.uploadIds)
    this.identity = work.identityIds
    this.downloads = new Set<number>(work.downloadIds)
    this.olderCopies = new Set<number>(work.remoteIds)
  }
}

/** Counts belong to the current phase, not an estimate of the whole sync. */
export class CloudTaskSnapshot {
  autoSteps: string[] = []
  autoDeletes: number = 0
  autoUploads: number = 0
  autoDownloads: number = 0
  // A successful write to Huawei's mount alone is NEVER a cloud receipt.
  publication: string = ''
  canCheck: boolean = false
  fileSyncFailure: CloudSyncFailure | null = null
  packageFailure: CloudSyncFailure | null = null
  items: number = 0
  collections: number = 0
  tags: number = 0
  marks: number = 0
  pdfChecked: number = 0
  pdfConfirmed: number = 0
  files: CloudFileIssue[] = []
  conflicts: OrganizationConflict[] = []
  arranged: number = 0
  uploadedZips: number = 0
  failedAttachment: string = ''
  kind: string = ''
  provider: string = ''
  target: string = ''
  step: string = 'prepare'
  substep: string = ''
  retryUploads: boolean = false
  retryDownloads: boolean = false
  retryIndex: number = 0
  retryTotal: number = 0
  partialQueues: string[] = []
  // A Huawei attachment package can be local until the daemon and the
  // per-package checks both finish. Keep this separate from uploadedZips.
  queuedZips: number = 0
  started: number = 0
  ended: number = 0
  done: number = 0
  total: number = -1
  current: string = ''
  imported: number = 0
  merged: number = 0
  pdfs: number = 0
  // Accepted requests for cloud paths are not files imported into this library.
  downloadRequests: number = 0
  success: boolean = false
  deferred: boolean = false
  message: string = ''
}

interface CloudActivitySummary {
  kind: string
  step: string
  success: boolean
  deferred: boolean
  imported: number
  merged: number
  pdfs: number
  elapsed: number
  fileSyncFailure?: CloudSyncFailure
  zipIssues?: Record<string, number>
  downloadRequests?: number
  retryAttempt?: number
  autoUploads?: number
  autoDownloads?: number
  autoDeletes?: number
  pdfConfirmed?: number
  publication?: string
}

export class CloudSyncResult {
  success: boolean = false
  catalogPublished: boolean = false
  moreDownloads: boolean = false
  scanningOnly: boolean = false
  rateLimited: boolean = false
  message: string = ''
  changed: boolean = false
  downloadRequests: number = 0
  uploadedDelta: boolean = false
  cloudHasArchive: boolean = false
  /** True when the sync completed as a DEFERRED pull: the cloud archive has
   * not been delivered to this device yet, so the push was skipped and a
   * bounded gradient retry ladder should be (re)scheduled by the caller.
   * success stays true so the manual-sync UI shows the explanatory message
   * instead of an error; callers must branch on this flag — never on the
   * message text. */
  deferred: boolean = false
}

/**
 * Incremental provider-independent sync with a user-visible category projection.
 *
 * Remote layout inside the configured folder:
 *   <primary category>/<content hash prefix>/<PDF + metadata.json>
 *   .citeora-sync/library.citeora
 *   .citeora-sync/deltas/<ts>-<device>.citeora
 *   .citeora-sync/manifest.json
 *
 * Semantics:
 *  - Upload is pull-then-push: remote deltas the device has not seen are
 *    replayed first, then a delta of local changes (dateModified > local
 *    watermark) is appended. Deltas are append-only, so concurrent devices
 *    never overwrite each other's files.
 *  - Merge on import is last-writer-wins per item (LibraryTransferService):
 *    the archive's dateModified decides whether an entry is updated.
 *  - Delete intent is retained in local tombstones; cross-device tombstone
 *    publication/acknowledgement is intentionally left disabled until the
 *    manifest update can use optimistic concurrency rather than last-write.
 */
export class CloudSyncService {
  private static readonly CONTROL_DIR: string = '.citeora-sync'
  static readonly MANIFEST_FILE: string = '.citeora-sync/manifest.json'
  static readonly ARCHIVE_FILE: string = '.citeora-sync/library.citeora'
  private static readonly UNVERIFIED_SPLIT: string =
    'WebDAV 无法在请求限额内核验所有旧分片，已保留云端原分片，暂停发布新备份'
  private static readonly DELTAS_DIR: string = '.citeora-sync/deltas'
  private static readonly OBJECTS_DIR: string = '.citeora-sync/objects'
  private static readonly LEGACY_MANIFEST_FILE: string = 'citeora.manifest.json'
  private static syncInProgress: boolean = false
  private static activeTask: CloudTaskSnapshot | null = null
  private static pendingPublication: CloudPublication | null = null
  // Only the active report can be retried. Keep its protected object bindings
  // in memory through retries and confirmation, never in activity history.
  private static retryOriginals = new Map<number, OriginalBinding>()
  private static lastTaskUpdate: number = 0
  private static taskTimer: number = -1

  private static publication(result: LibraryTransferResult, state: string): void {
    const task: CloudTaskSnapshot | null = CloudSyncService.activeTask
    if (!task) return
    task.publication = state
    task.items = result.cloudItemCount ?? 0
    task.collections = result.cloudCollectionCount ?? 0
    task.tags = result.cloudTagCount ?? 0
    task.marks = result.cloudMarkCount ?? 0
    CloudSyncService.publishTask(true)
  }

  /** The mounted archive may have been replaced by delivery even when the
   * size and timestamp appear identical. Verify its bytes after the round. */
  private static async confirmArchive(client: CloudStorageClient, tag: string, digest: string): Promise<boolean> {
    const key: string = CloudSyncService.ARCHIVE_FILE
    try {
      return !!tag && !!digest && await CloudSyncService.zipHead(client, key) === tag &&
        await CloudSyncService.mountedDigest(client, key) === digest &&
        await CloudSyncService.zipHead(client, key) === tag
    } catch (_unavailable) {
      return false
    }
  }

  private static async commitPublication(snapshot: LibraryTransferResult, tag: string, started: number,
    changed: boolean, scope: string, pulled: boolean = true, catalogRevision: number = 0): Promise<void> {
    if (scope !== PreferencesUtil.cloudTargetPrefix()) throw new Error('Cloud target changed')
    if (changed) {
      PreferencesUtil.setCloudPushedSha(snapshot.contentSha)
      PreferencesUtil.setCloudRemoteEtag(tag)
      if (pulled) PreferencesUtil.setCloudLastForcedPullAt(Date.now())
    }
    if (snapshot.annotationRevisions.size > 0) {
      await DBHelper.completePublishedAnnotations(snapshot.annotationRevisions, started)
    }
    if (scope !== PreferencesUtil.cloudTargetPrefix()) throw new Error('Cloud target changed')
    if (catalogRevision > 0) PreferencesUtil.confirmCloudCatalog?.(scope, catalogRevision)
    CloudSyncService.publication(snapshot, 'confirmed')
  }

  private static async completeSync(scope: string, started: number, throughId?: number,
    manualRetries?: ManualUploadRetries): Promise<void> {
    if (scope !== PreferencesUtil.cloudTargetPrefix()) throw new Error('Cloud target changed')
    await DBHelper.completeCloudSyncEventsCreatedBefore(started, throughId)
    if (manualRetries) await CloudSyncService.retireManualRetries(scope, manualRetries)
    if (scope !== PreferencesUtil.cloudTargetPrefix()) throw new Error('Cloud target changed')
    PreferencesUtil.setCloudLastSync(Date.now(), CloudSyncService.deviceName())
    PreferencesUtil.setCloudLastPushAt(Date.now())
    CloudSyncService.markSyncSucceeded()
    CloudSyncService.markConnected(true)
  }

  private static copyReceipt(task: CloudTaskSnapshot, previous: CloudTaskSnapshot): void {
    task.publication = previous.publication
    task.canCheck = previous.canCheck
    task.items = previous.items
    task.collections = previous.collections
    task.tags = previous.tags
    task.marks = previous.marks
    task.pdfChecked = previous.pdfChecked
    task.pdfConfirmed = previous.pdfConfirmed
    if (task.kind === 'confirmation') {
      // The receipt belongs to the original transfer, even after multiple
      // checks. Its activity log must not count the transfer a second time.
      task.imported = previous.imported
      task.merged = previous.merged
      task.pdfs = previous.pdfs
      task.downloadRequests = previous.downloadRequests
      task.arranged = previous.arranged
      task.uploadedZips = previous.uploadedZips
      task.queuedZips = previous.queuedZips
      task.packageFailure = previous.packageFailure
    }
    task.files = previous.files.slice()
    task.failedAttachment = task.files[0]?.name ?? ''
  }

  /** The explicit confirmation action must never export later edits or issue
   * a PUT. Only acknowledge the exact previous pass and its original cutoff. */
  static async checkPublication(previous: CloudTaskSnapshot): Promise<void> {
    const pending = CloudSyncService.pendingPublication
    if (!pending || !previous.canCheck || !previous.ended || CloudSyncService.syncInProgress ||
      pending.target !== previous.target || pending.target !== PreferencesUtil.cloudTargetPrefix() ||
      AppStorage.get<CloudTaskSnapshot>('cloudTaskSnapshot')?.started !== previous.started) return
    CloudSyncService.syncInProgress = true
    const result = new CloudSyncResult()
    try {
      CloudSyncService.beginTask('confirmation')
      const task = CloudSyncService.activeTask
      if (!task) return
      CloudSyncService.copyReceipt(task, previous)
      CloudSyncService.phase('verify')
      const client = CloudSyncService.clientFromConfig()
      const verdict = await CloudSyncService.waitForFileSyncRound(30000, task)
      if (pending.target !== PreferencesUtil.cloudTargetPrefix()) throw new Error('Cloud target changed')
      if (verdict !== 'completed') {
        result.deferred = verdict === 'timeout'
        task.publication = result.deferred ? 'waiting' : 'unconfirmed'
        result.message = CloudSyncService.confirmationUnavailable(result.deferred)
        return
      }
      task.canCheck = false
      CloudSyncService.pendingPublication = null
      if (!await CloudSyncService.confirmArchive(client, pending.tag, pending.digest)) {
        task.publication = 'unconfirmed'
        result.message = PreferencesUtil.isAppLanguageZh() ? '无法核验已提交的版本，请重新同步。' :
          'The submitted version could not be verified. Sync again.'
        return
      }
      await CloudSyncService.commitPublication(pending.snapshot, pending.tag, pending.started, true, pending.target,
        true, pending.catalogRevision)
      if (!pending.attachmentsComplete || task.files.length) {
        result.deferred = true
        result.message = PreferencesUtil.isAppLanguageZh() ? '归档已确认，附件仍需复核。' :
          'Archive verified. Some files still need to be checked.'
        return
      }
      await CloudSyncService.completeSync(pending.target, pending.started, pending.throughId, pending.manualRetries)
      result.success = true
      CloudSyncService.cancelDeferredPullRetry()
    } catch (error) {
      result.message = (error as Error).message
    } finally {
      CloudSyncService.finishTask(result)
      CloudSyncService.syncInProgress = false
    }
  }

  private static fileIssue(id: number, name: string, count: number, status: number = 0,
    waiting: boolean = false, download: boolean = false, unconfirmedPdf: boolean = false,
    verifyReason: string = ''): void {
    const task: CloudTaskSnapshot | null = CloudSyncService.activeTask
    if (!task) return
    const label: string = (name || ('#' + id.toString())).substring(0, 140)
    if (!task.failedAttachment) task.failedAttachment = label
    const issue: CloudFileIssue = { itemId: id, count: count, name: label, status: status, waiting: waiting, download: download }
    issue.atStep = task.step
    if (verifyReason) issue.verifyReason = verifyReason
    if (unconfirmedPdf) issue.unconfirmedPdf = true
    task.files.push(issue)
    task.pdfChecked += count
  }

  private static verifiedFiles(count: number): void {
    const task: CloudTaskSnapshot | null = CloudSyncService.activeTask
    if (!task) return
    task.pdfChecked += count
    task.pdfConfirmed += count
  }

  private static beginTask(kind: string, retry: CloudFileIssue[] = [], plan?: AutoSyncPlan,
    queueUnavailable: boolean = false): void {
    if (!queueUnavailable && kind !== 'attachment' && kind !== 'confirmation') {
      CloudSyncService.pendingPublication = null
      CloudSyncService.retryOriginals.clear()
    }
    const task: CloudTaskSnapshot = new CloudTaskSnapshot()
    task.kind = kind
    if (plan || queueUnavailable) {
      task.autoSteps = ['prepare']
      task.autoDeletes = plan?.deleted ?? 0
    }
    task.retryUploads = retry.some((row: CloudFileIssue): boolean => !row.download)
    task.retryDownloads = retry.some((row: CloudFileIssue): boolean => row.download)
    task.retryTotal = retry.length
    task.started = Date.now()
    try {
      task.provider = PreferencesUtil.getCloudProvider()
      task.target = PreferencesUtil.cloudTargetPrefix()
    } catch (_unavailable) {
      return
    }
    CloudSyncService.activeTask = task
    CloudSyncService.publishTask(true)
  }

  /** A task can contain document titles and actionable retries. Neither
   * should remain available after logout, reset or a destination change. */
  static clearTaskReport(): void {
    CloudSyncService.retryOriginals.clear()
    CloudSyncService.pendingPublication = null
    if (CloudSyncService.taskTimer !== -1) {
      clearTimeout(CloudSyncService.taskTimer)
      CloudSyncService.taskTimer = -1
    }
    try {
      if (AppStorage.has('cloudTaskSnapshot')) {
        AppStorage.setOrCreate<CloudTaskSnapshot>('cloudTaskSnapshot', new CloudTaskSnapshot())
      }
    } catch (_detached) {
      // No mounted UI in a background operation.
    }
  }

  private static publishTask(force: boolean): void {
    const task: CloudTaskSnapshot | null = CloudSyncService.activeTask
    if (!task) return
    const now: number = Date.now()
    const wait = 200 - (now - CloudSyncService.lastTaskUpdate)
    if (!force && wait > 0) {
      // Publish the latest title even when a long PDF check follows several
      // fast records in the same frame. One timer at most, scoped to this run.
      if (CloudSyncService.taskTimer === -1) {
        CloudSyncService.taskTimer = setTimeout(() => {
          CloudSyncService.taskTimer = -1
          if (CloudSyncService.activeTask === task) CloudSyncService.publishTask(true)
        }, Math.min(wait, 200))
      }
      return
    }
    if (CloudSyncService.taskTimer !== -1) {
      clearTimeout(CloudSyncService.taskTimer)
      CloudSyncService.taskTimer = -1
    }
    CloudSyncService.lastTaskUpdate = now
    try {
      // The overlay registers this key. A headless sync must not require a
      // live ability or mutate a snapshot already held by a renderer.
      if (AppStorage.has('cloudTaskSnapshot')) {
        AppStorage.setOrCreate<CloudTaskSnapshot>('cloudTaskSnapshot', JSON.parse(JSON.stringify(task)) as CloudTaskSnapshot)
      }
    } catch (_detached) {
    }
  }

  private static phase(step: string, done: number = 0, total: number = -1, current: string = '',
    substep: string = ''): void {
    const task: CloudTaskSnapshot | null = CloudSyncService.activeTask
    if (!task) return
    // A later phase has superseded any recoverable start-up probe failure.
    if (step !== task.step) task.fileSyncFailure = null
    if (step !== task.step && task.done < task.total &&
      (task.step === 'pdfDownload' || task.step === 'pdfSweep' || task.step === 'pdfUpload') &&
      !task.partialQueues.includes(task.step)) {
      task.partialQueues.push(task.step)
    }
    const force: boolean = task.step !== step || task.total !== total || done === total ||
      (!current && task.substep !== substep) ||
      done < task.done || (typeof current === 'string' && current.length > 0 && !task.current)
    if (task.autoSteps?.length && !task.autoSteps.includes(step)) task.autoSteps.push(step)
    task.step = step
    task.substep = substep
    task.done = done
    task.total = total
    task.current = typeof current === 'string' ? current.substring(0, 140) : ''
    CloudSyncService.publishTask(force)
  }

  // Report generation also runs during background teardown. It must not
  // prevent the final snapshot and sync lock release if settings are unavailable.
  private static feedbackInChinese(): boolean {
    try {
      return PreferencesUtil.isAppLanguageZh()
    } catch (_unavailable) {
      return true
    }
  }

  private static confirmationUnavailable(timeout: boolean): string {
    const zh = CloudSyncService.feedbackInChinese()
    if (timeout) return zh ? '等待华为云空间确认超时。同步可能仍在进行，请稍后点「检查确认」。' :
      'Huawei Cloud did not respond in time. Sync may still be running. Select “Check again” later.'
    return zh ? '华为云空间未返回确认结果。请稍后点「检查确认」复核本次同步。' :
      'Huawei Cloud did not confirm this sync. Select “Check again” later.'
  }

  private static finishTask(result: CloudSyncResult): void {
    const task: CloudTaskSnapshot | null = CloudSyncService.activeTask
    if (!task) return
    // The local WebDAV request window can close between two ZIP probes.
    // Only budget waits use the automatic retry ladder. Preserve actual HTTP failures.
    if (task.kind === 'auto' && task.provider === 'webdav' && !result.success && task.files.length &&
      task.files.every((file: CloudFileIssue): boolean => file.waiting && file.status === 0)) {
      result.deferred = true
    }
    task.ended = Date.now()
    task.current = ''
    task.substep = ''
    task.success = result.success
    task.deferred = result.deferred
    const zipIssues: Record<string, number> = {}
    for (const file of task.files) {
      if (file.verifyReason) zipIssues[file.verifyReason] = (zipIssues[file.verifyReason] ?? 0) + 1
    }
    if (task.success && !task.deferred && task.publication === 'confirmed' && task.downloadRequests > 0) {
      // The archive has its receipt. Only the user-facing transfer report
      // still has work outstanding. Do not resubmit or requeue the archive.
      task.deferred = true
      result.downloadRequests = task.downloadRequests
      result.message = CloudSyncService.feedbackInChinese() ?
        '文库已确认。华为云空间已接受 ' + task.downloadRequests + ' 个后台下载请求，附件尚待复核。稍后点「重新同步」检查到达情况。' :
        'Library confirmed. Huawei Cloud accepted ' + task.downloadRequests +
        ' background download request(s). Select “Sync again” later to check the attachments.'
    }
    if (task.success && !task.deferred) {
      task.fileSyncFailure = null
      task.packageFailure = null
    } else if (!task.fileSyncFailure && task.files.length && task.publication === 'confirmed') {
      // A successful archive round does not resolve a failed package round.
      task.fileSyncFailure = task.packageFailure
      if (!task.fileSyncFailure && task.files.every((row: CloudFileIssue): boolean => !!row.verifyReason)) {
        const zh = CloudSyncService.feedbackInChinese()
        const reasons = Object.keys(zipIssues)
        const cause = reasons.length === 1 ? CloudSyncFeedback.packageReason(reasons[0], zh) :
          CloudSyncFeedback.packageSummary(zipIssues, zh)
        result.message = zh ? '文库已确认。' + task.files.length + ' 个附件包未通过核验，' + cause +
          '。已保留本机文件，请点「重试失败项」。' : 'Library confirmed. ' + task.files.length +
          ' package(s) pending. ' + cause + '. Local files were kept. Select “Retry failed”.'
      }
    }
    if (task.fileSyncFailure) {
      const zh = CloudSyncService.feedbackInChinese()
      const action = task.canCheck ? (zh ? '检查确认' : 'Check again') :
        task.publication === 'confirmed' && task.files.length ? (zh ? '重试失败项' : 'Retry failed') :
        (zh ? '重新同步' : 'Sync again')
      result.message = CloudSyncFeedback.guidance(task.fileSyncFailure, zh, action, task.pdfs)
      if (task.fileSyncFailure.step === 'prepare' && result.deferred) {
        result.message += zh ? '尚未收到云端文库，已暂停上传。' : ' Uploads are on hold until the cloud library arrives.'
      }
    }
    const retryAttempt = task.kind === 'auto' && task.target === CloudSyncService.deferredRetryScope ?
      CloudSyncService.deferredRetryAttempts : 0
    if (result.deferred && !result.moreDownloads && retryAttempt >= CloudSyncService.DEFERRED_RETRY_DELAYS_MS.length) {
      result.message += CloudSyncService.feedbackInChinese() ?
        ' 已达到本轮自动重试上限，任务已保留，下次同步时继续。' :
        ' Automatic retry limit reached. Pending tasks were kept for the next sync.'
    }
    task.message = result.message
    CloudSyncService.cloudUsageCacheInfo = null
    try {
      if (task.target === PreferencesUtil.cloudTargetPrefix()) {
        // Persist only counts and enums, never titles, paths or provider errors.
        const check = task.kind === 'confirmation'
        const summary: CloudActivitySummary = {
          kind: task.kind, step: task.step, success: task.success, deferred: task.deferred,
          imported: check ? 0 : task.imported, merged: check ? 0 : task.merged, pdfs: check ? 0 : task.pdfs,
          elapsed: Math.max(0, task.ended - task.started)
        }
        if (task.fileSyncFailure) summary.fileSyncFailure = task.fileSyncFailure
        if (Object.keys(zipIssues).length > 0) summary.zipIssues = zipIssues
        if (task.downloadRequests > 0) summary.downloadRequests = task.downloadRequests
        if (retryAttempt > 0) summary.retryAttempt = retryAttempt
        if (task.autoSteps?.length) {
          summary.autoUploads = task.autoUploads
          summary.autoDownloads = task.autoDownloads
          summary.autoDeletes = task.autoDeletes
          summary.pdfConfirmed = task.pdfConfirmed
          summary.publication = task.publication
        }
        PreferencesUtil.appendCloudActivityLog(JSON.stringify(summary))
      }
    } catch (_unavailable) {
    }
    CloudSyncService.publishTask(true)
    CloudSyncService.activeTask = null
  }

  private static markConnected(value: boolean): void {
    try {
      const task: CloudTaskSnapshot | null = CloudSyncService.activeTask
      if (task && task.target === PreferencesUtil.cloudTargetPrefix()) {
        PreferencesUtil.setCloudConnectedFlag(value)
      }
    } catch (_unavailable) {
    }
  }

  /** Signal after the transaction (including rollback attempts), before any
   * remote upload, transport wait or fallible read-snapshot maintenance.
   * A collection-only archive does not contribute to the two record counts. */
  private static async mergeCloudArchive(path: string, context: common.UIAbilityContext,
    digest: boolean, choices: OrganizationDecision[] = [], plan?: AutoSyncPlan): Promise<LibraryTransferResult> {
    CloudSyncService.phase('merge')
    try {
      const result: LibraryTransferResult = plan ?
        await LibraryTransferService.importLibraryFile(path, context, digest,
          '', undefined, false, undefined, undefined, choices, CloudSyncService.mergeProgress,
          '', '', '', true, plan.dirty) :
        await LibraryTransferService.importLibraryFile(path, context, digest,
          '', undefined, false, undefined, undefined, choices, CloudSyncService.mergeProgress)
      // Commit independent edits, but never overwrite the remote side, mark
      // events delivered or skip the next pull while a decision is pending.
      if (result.success && result.organizationConflicts?.length) {
        PreferencesUtil.setCloudRemoteEtag('')
        result.success = false
        result.message = PreferencesUtil.isAppLanguageZh() ? '分类或标签变更待确认，已暂停上传' :
          'Review collection or tag changes before uploading.'
      }
      const task: CloudTaskSnapshot | null = CloudSyncService.activeTask
      if (task) {
        task.conflicts = result.organizationConflicts ?? []
        task.arranged += result.organizationChanges || 0
        task.imported += result.imported || 0
        task.merged += result.merged || 0
        task.pdfs += result.attachments || 0
        if (task.autoSteps?.length) task.autoDownloads += result.attachments || 0
        CloudSyncService.publishTask(true)
      }
      return result
    } finally {
      CloudSyncService.bumpFeedAndWebsiteVersions()
    }
  }

  private static mergeProgress(stage: number, items: number = 0, _files: number = 0,
    total: number = -1, current: string = '', _bytes?: number, _size?: number, directory?: DirectoryProgress): void {
    if (stage === 4) CloudSyncService.phase('merge', 0, -1, '', 'rollback')
    else if (directory) {
      CloudSyncService.phase('merge', directory.completed, directory.total, directory.name, 'dir.' + directory.phase)
    } else if (stage >= 2) CloudSyncService.phase('merge', items, total, current)
  }

  private static exportProgress(stage: number, items: number = 0, _files: number = 0,
    total: number = -1, current: string = '', _bytes?: number, _size?: number,
    _directory?: DirectoryProgress, substep: string = ''): void {
    if (stage === 1) CloudSyncService.phase('export', items, total, current, substep || 'records')
    else if (stage >= 2 && stage <= 4) {
      CloudSyncService.phase('export', 0, -1, '', stage === 2 ? 'compress' : stage === 3 ? 'copy' : 'packageCheck')
    }
  }

  // Resume HEAD verification where the previous WebDAV budget ran out.
  private static zipProbeCursor: Map<string, number> = new Map<string, number>()
  // Only definite 404s can advance this per-target legacy ZIP search.
  private static zipDownloadCursor: Map<string, number> = new Map<string, number>()
  private static metadataCursor: Map<string, number> = new Map<string, number>()
  private static zipUploadCursor: Map<string, number> = new Map<string, number>()
  private static pendingZipMerges: Map<string, SplitZipMerge> = new Map<string, SplitZipMerge>()
  private static pendingZipReads: Map<string, WebDavResponse> = new Map<string, WebDavResponse>()
  private static splitDownloads: Map<string, SplitDownload> = new Map<string, SplitDownload>()
  // Give an already located, budget-deferred ZIP the next window before
  // spending another full round of probes on old metadata spellings.
  private static zipRetry: Map<string, string> = new Map<string, string>()
  // Keep the digests of an already imported legacy archive across request
  // windows. Publication resumes against the same index and part digests.
  private static pendingMigrations: Map<string, WebDavResponse> = new Map<string, WebDavResponse>()
  // Only for the gap between a successful mirror PUT and its DB receipt.
  private static unrecordedMirrorWrites: Map<string, MirrorUploadRecord> = new Map<string, MirrorUploadRecord>()
  // Verified pairs are reusable only while finishing the same budget-limited
  // scan. An independent rebuild must inspect the remote occupants again.
  private static mirrorContinuation: Map<string, MirrorScan> = new Map<string, MirrorScan>()
  private static mirrorRanges: Map<string, MirrorRange> = new Map<string, MirrorRange>()
  private static readonly MIRROR_PAUSED: string = 'WebDAV 请求额度暂时不足，请在下个请求窗口继续同步'
  private static readonly MIRROR_SERVER_BACKOFF: string = 'WebDavServerBackoff'
  private static readonly MIRROR_DESCRIPTOR_CHANGED: string = 'Cloud mirror descriptor changed during verification'
  /** Set when the manifest lists a base whose file is absent on cloud; the
   * next push must rebuild a fresh baseline instead of appending a delta. */
  private static baseMissingOnCloud: boolean = false
  /** True when the last ensureItemPdfReady saw the cloud reachable but could
   * not download (provider throttling) — the UI should offer a retry instead
   * of silently opening the article's web page. */
  static lastPdfFetchThrottled: boolean = false
  /** Set when a pull was skipped because Jianguoyun's download quota is
   * exhausted (409). The push phase must then NOT advance cloudLastSyncAt,
   * otherwise the deferred base/deltas would never be pulled. */
  private static pullDeferredForQuota: boolean = false

  private static markSyncSucceeded(): void {
    PreferencesUtil.setCloudLastSuccess(Date.now(), CloudSyncService.deviceName())
  }

  static isSyncInProgress(): boolean {
    return CloudSyncService.syncInProgress
  }

  /** A local archive reads or restores the same files and metadata as a sync.
   * The auto-sync scheduler already retries when this lock is taken. */
  static async withLibraryTransfer(context: common.UIAbilityContext,
    work: () => Promise<LibraryTransferResult>): Promise<LibraryTransferResult> {
    if (CloudSyncService.syncInProgress) throw new Error(CloudSyncService.busyMessage(context))
    CloudSyncService.syncInProgress = true
    try {
      return await work()
    } finally {
      CloudSyncService.syncInProgress = false
    }
  }

  private static busyMessage(context: common.UIAbilityContext): string {
    return I18nUtil.getString(context, $r('app.string.cloud_sync_busy').id)
  }

  static clientFromConfig(): CloudStorageClient {
    if (PreferencesUtil.getCloudProvider() === 'huawei') {
      const context: common.UIAbilityContext | undefined =
        AppStorage.get<common.UIAbilityContext>('abilityContext') ?? undefined
      if (!context || context.cloudFileDir.length === 0) {
        const hint: string = context ? I18nUtil.getString(context,
          $r('app.string.cloud_err_dir_missing_huawei').id) :
          'Huawei Cloud Space directory is unavailable'
        throw new Error(hint)
      }
      return new HuaweiCloudClient(context.cloudFileDir)
    }
    return new WebDavClient(PreferencesUtil.getCloudServer(),
      PreferencesUtil.getCloudUser(), PreferencesUtil.getCloudAppPassword())
  }

  static remotePath(fileName: string): string {
    return CloudSyncService.remoteDirName().length > 0 ?
      CloudSyncService.remoteDirName() + '/' + fileName : fileName
  }

  /** Provider-aware root folder for every remote operation. */
  private static remoteDirName(): string {
    const configuredDir: string = PreferencesUtil.getCloudProvider() === 'huawei' ?
      'Citeora' : PreferencesUtil.getCloudRemoteDir()
    return configuredDir.trim().replace(/^\/+|\/+$/g, '')
  }

  /** Database paths include the target, while wire paths stay relative to its root. */
  private static dbRemotePath(relativePath: string): string {
    return PreferencesUtil.cloudTargetPrefix() + relativePath
  }

  /** Turn a stored provider-namespaced path back into a downloadable path. */
  static stripDbRemotePath(path: string): string {
    const prefix: string = PreferencesUtil.cloudTargetPrefix()
    return path.startsWith(prefix) ? path.substring(prefix.length) : ''
  }

  private static isMirrorRecord(path: string): boolean {
    const relative: string = CloudSyncService.stripDbRemotePath(path)
    return relative.length > 0 && !relative.startsWith(CloudSyncService.CONTROL_DIR + '/') &&
      !relative.startsWith('attachments/')
  }

  /** Pull or publish the application cloud directory through HarmonyOS.
   * The OS transports cloudFileDir contents on its own schedule; start() is
   * only a nudge. A busy/not-ready start must never fail the whole sync —
   * the files are moved anyway (system log confirms errorCode=0 rounds). */
  /** Set when FileSync.start() reports 22400001 (cloud status not ready):
   * with a Huawei account signed in this means the app's cloud sync switch
   * is OFF in system cloud space settings, so remote data can never arrive
   * on this device — no matter how long the pull waits for materialization. */
  private static huaweiSwitchBlocked: boolean = false
  /**
   * Soft variant of the above: the device HAS synced successfully recently
   * (persisted cloudLastSuccessAt within the trust window), so the account
   * and the per-app switch were fine — a persistent 22400001 is a session
   * warm-up hiccup, not a sign-in problem. The "not signed in" banner is
   * suppressed in this mode; sync keeps running under its existing guards
   * and the next successful start() clears the flag.
   */
  private static huaweiSessionPending: boolean = false
  private static readonly HUAWEI_SESSION_TRUST_MS: number = 72 * 60 * 60 * 1000
  /** Background self-heal: bounded nudges after the in-call ladder gives up. */
  private static selfHealTimerId: number = -1
  private static selfHealAttempts: number = 0
  /** Deferred pulls resume only outstanding work on a
   * 1/5/15/15 minute gradient (max 4 attempts, ~36min window) so the pull
   * recovers by itself instead of stalling until the next user event.
   * Independent of the session self-heal timer above. */
  private static deferredRetryTimerId: number = -1
  private static deferredRetryAttempts: number = 0
  private static deferredRetryScope: string = ''
  private static readonly DEFERRED_RETRY_DELAYS_MS: Array<number> =
    [60000, 300000, 900000, 900000]

  /** True when the most recent transport trigger saw the cloud sync switch
   * off; the UI offers guidance instead of a misleading "cloud is empty". */
  static isHuaweiSyncSwitchBlocked(): boolean {
    return CloudSyncService.huaweiSwitchBlocked
  }

  /** Soft warm-up state (recently-working device, transient 22400001). */
  static isHuaweiSessionPending(): boolean {
    return CloudSyncService.huaweiSessionPending
  }

  private static clearSelfHeal(): void {
    if (CloudSyncService.selfHealTimerId !== -1) {
      clearTimeout(CloudSyncService.selfHealTimerId)
      CloudSyncService.selfHealTimerId = -1
    }
  }

  private static async tryStart(fileSync: cloudSync.FileSync): Promise<boolean> {
    try {
      return await HuaweiCloudClient.withTimeout<boolean>(fileSync.start().then((): boolean => true), 10000, false)
    } catch (_e) {
      return false
    }
  }

  /** Tell Index the transport recovered so it runs a full sync on its own. */
  private static notifySessionRecovered(): void {
    const v: number = AppStorage.get<number>('cloudSessionRecovered') ?? 0
    AppStorage.setOrCreate<number>('cloudSessionRecovered', v + 1)
  }

  /**
   * Keep nudging the daemon after the in-call ladder gives up (2min, 5min).
   * The account service refreshes its session by itself once the network is
   * up — when a nudge finally succeeds, notify so data flows with zero user
   * action. Bounded: two background attempts per failure episode.
   */
  private static scheduleSelfHeal(): void {
    CloudSyncService.clearSelfHeal()
    if (CloudSyncService.selfHealAttempts >= 2) {
      CloudSyncService.selfHealAttempts = 0
      hilog.info(DOMAIN, TAG, 'session self-heal: paused until the next sync trigger')
      return
    }
    CloudSyncService.selfHealAttempts++
    const scope = PreferencesUtil.cloudTargetPrefix()
    const delay: number = CloudSyncService.selfHealAttempts === 1 ?
      2 * 60 * 1000 : 5 * 60 * 1000
    CloudSyncService.selfHealTimerId = setTimeout((): void => {
      CloudSyncService.selfHealTimerId = -1
      const attempt = async (): Promise<void> => {
        if (PreferencesUtil.getCloudProvider() !== 'huawei' || scope !== PreferencesUtil.cloudTargetPrefix()) return
        const fileSync: cloudSync.FileSync = new cloudSync.FileSync()
        const started = await CloudSyncService.tryStart(fileSync)
        if (PreferencesUtil.getCloudProvider() !== 'huawei' || scope !== PreferencesUtil.cloudTargetPrefix()) return
        if (started) {
          CloudSyncService.selfHealAttempts = 0
          CloudSyncService.huaweiSwitchBlocked = false
          CloudSyncService.huaweiSessionPending = false
          hilog.info(DOMAIN, TAG, 'session self-heal: transport recovered')
          CloudSyncService.notifySessionRecovered()
        } else {
          CloudSyncService.scheduleSelfHeal()
        }
      }
      attempt()
    }, delay)
  }

  /** Diagnostic: is a deferred-pull retry currently scheduled? */
  static isDeferredRetryScheduled(): boolean {
    return CloudSyncService.deferredRetryTimerId !== -1
  }

  static resumeAutoSyncRetries(): void {
    if (!CloudSyncService.isDeferredRetryScheduled() &&
      CloudSyncService.deferredRetryAttempts >= CloudSyncService.DEFERRED_RETRY_DELAYS_MS.length) {
      CloudSyncService.cancelDeferredPullRetry()
    }
  }

  /**
   * Background transfers may await a Huawei file or WebDAV request window.
   * Foreground WebDAV remains under the user's control. The timer is
   * idempotent while a rung is already pending; stops for good once all 4
   * rungs have fired — the next user event (data change / app open /
   * session recovery) restarts the ladder from scratch via cancel+schedule.
   * The timer itself only bumps the 'cloudDeferredRetryTick' AppStorage
   * key; Index listens and re-enters the normal auto-sync path, so retry
   * and manual syncs share the same syncInProgress lock.
   */
  static scheduleDeferredPullRetry(automatic: boolean = false): void {
    if (!automatic && PreferencesUtil.getCloudProvider() !== 'huawei') return
    const scope = PreferencesUtil.cloudTargetPrefix()
    if (CloudSyncService.deferredRetryScope !== scope) CloudSyncService.cancelDeferredPullRetry()
    CloudSyncService.deferredRetryScope = scope
    if (CloudSyncService.deferredRetryTimerId !== -1) return
    if (CloudSyncService.deferredRetryAttempts >=
      CloudSyncService.DEFERRED_RETRY_DELAYS_MS.length) {
      hilog.info(DOMAIN, TAG,
        'deferred retry ladder exhausted; waiting for the next sync trigger')
      return
    }
    const attempt: number = CloudSyncService.deferredRetryAttempts
    const delay: number = CloudSyncService.DEFERRED_RETRY_DELAYS_MS[attempt]
    const total: number = CloudSyncService.DEFERRED_RETRY_DELAYS_MS.length
    CloudSyncService.deferredRetryAttempts = attempt + 1
    hilog.info(DOMAIN, TAG,
      `deferred retry ${(attempt + 1).toString()}/${total.toString()} scheduled in ${delay.toString()}ms`)
    CloudSyncService.deferredRetryTimerId = setTimeout((): void => {
      CloudSyncService.deferredRetryTimerId = -1
      if (scope !== PreferencesUtil.cloudTargetPrefix() || !PreferencesUtil.isCloudSyncConfigured(true)) {
        CloudSyncService.cancelDeferredPullRetry()
        return
      }
      hilog.info(DOMAIN, TAG,
        `deferred retry ${(attempt + 1).toString()}/${total.toString()}: re-triggering cloud sync`)
      const tick: number = AppStorage.get<number>('cloudDeferredRetryTick') ?? 0
      AppStorage.setOrCreate<number>('cloudDeferredRetryTick', tick + 1)
    }, delay)
  }

  /** Cancel the retry ladder and reset its counter: called when a sync
   * completes for real (success or genuine failure), when the provider
   * switches away from Huawei, and on logout/cloud reset. */
  static cancelDeferredPullRetry(): void {
    if (CloudSyncService.deferredRetryTimerId !== -1) {
      clearTimeout(CloudSyncService.deferredRetryTimerId)
      CloudSyncService.deferredRetryTimerId = -1
      hilog.info(DOMAIN, TAG, 'deferred retry cancelled (recovered)')
    }
    CloudSyncService.deferredRetryAttempts = 0
    CloudSyncService.deferredRetryScope = ''
  }

  static async syncProviderTransport(): Promise<void> {
    if (PreferencesUtil.getCloudProvider() !== 'huawei') return
    CloudSyncService.clearSelfHeal()
    const fileSync: cloudSync.FileSync = new cloudSync.FileSync()
    let errCode: number = 0
    try {
      if (!await HuaweiCloudClient.withTimeout<boolean>(fileSync.start().then((): boolean => true), 10000, false)) {
        throw new Error('Cloud transport start timed out')
      }
      CloudSyncService.huaweiSwitchBlocked = false
      CloudSyncService.huaweiSessionPending = false
      return
    } catch (e) {
      errCode = (e as BusinessError).code ?? 0
    }
    if (errCode !== 22400001) {
      // Other codes (internal errors etc.) are transient daemon hiccups —
      // never claim the switch is off.
      CloudSyncService.huaweiSwitchBlocked = false
      CloudSyncService.huaweiSessionPending = false
      hilog.warn(DOMAIN, TAG,
        `cloud file sync trigger skipped: code=${errCode}`)
      return
    }
    // 22400001 also fires while the account session is still warming up
    // (right after boot, offline, pending token refresh). The persisted
    // last-success timestamp is the trust anchor: a device that synced
    // recently had a working account and switch, so it earns a spaced retry
    // ladder and background self-heal — the session comes back on its own,
    // no trip to the cloud-space sign-in page. An unknown device fails fast
    // to guidance instead.
    const trusted: boolean =
      Date.now() - PreferencesUtil.getCloudLastSuccessAt() <
      CloudSyncService.HUAWEI_SESSION_TRUST_MS
    const delays: Array<number> = trusted ? [5000, 15000] : [5000]
    let recovered: boolean = false
    for (let i: number = 0; i < delays.length && !recovered; i++) {
      hilog.info(DOMAIN, TAG,
        `sync switch reported off; warm-up retry ${i + 1}/${delays.length} in ${delays[i]}ms`)
      await new Promise<void>((resolve: () => void) => setTimeout(resolve, delays[i]))
      recovered = await CloudSyncService.tryStart(fileSync)
    }
    if (recovered) {
      CloudSyncService.huaweiSwitchBlocked = false
      CloudSyncService.huaweiSessionPending = false
      hilog.info(DOMAIN, TAG, 'cloud transport recovered during retry ladder')
      CloudSyncService.notifySessionRecovered()
      return
    }
    CloudSyncService.huaweiSwitchBlocked = !trusted
    CloudSyncService.huaweiSessionPending = trusted
    if (trusted) {
      CloudSyncService.scheduleSelfHeal()
    }
    hilog.warn(DOMAIN, TAG,
      `cloud file sync trigger unavailable: trusted=${trusted ? '1' : '0'}`)
  }

  /**
   * After a write pass, check if any cloud files are flagged as conflicting
   * and clear those flags. This is a safety net: the default auto-conflict
   * resolution creates (1) copies, but in case the daemon marks files as
   * conflicting without resolving them, clearing the flags unblocks the
   * upload. Non-critical — errors are silently skipped.
   */
  static async clearCloudConflictFlags(context: common.UIAbilityContext, batch?: ZipUploadReceipt[]): Promise<void> {
    if (PreferencesUtil.getCloudProvider() !== 'huawei') return
    try {
      const fileVersion: cloudSync.FileVersion = new cloudSync.FileVersion()
      let cleared: number = 0
      // Only touch the exact publication batch. Unrelated files, old
      // packages and another device's conflict copies are never cleared.
      const paths: string[] = []
      if (batch) {
        for (const record of batch) {
          const relative = CloudSyncService.stripDbRemotePath(record.path)
          if (/^attachments\/(?:[a-f0-9]{16}|preserved-[a-f0-9]{64})\.zip$/.test(relative)) {
            paths.push(context.cloudFileDir + '/Citeora/' + relative)
          }
        }
      } else {
        paths.push(context.cloudFileDir + '/Citeora/' + CloudSyncService.ARCHIVE_FILE)
      }
      for (let i: number = 0; i < paths.length; i++) {
        try {
          const uri: string = fileUri.getUriFromPath(paths[i])
          const isConflict: boolean = await fileVersion.isFileConflict(uri)
          if (isConflict) {
            await fileVersion.clearFileConflict(uri)
            cleared++
          }
        } catch (_e) {
          // File may not exist or API unavailable — skip
        }
      }
      if (cleared > 0) {
        hilog.info(DOMAIN, TAG,
          `cleared conflict flags on ${cleared.toString()} cloud file(s)`)
      }
    } catch (_e) {
      // FileVersion API may not be available on all devices
    }
  }

  /** Stable across devices, independent of local database ids. */
  static itemIdentityKey(item: LiteratureItem): string {
    return LibraryTransferService.publicItemIdentity(item)
  }

  /**
   * Stable cross-device identity for the item's cloud artifacts. MUST be
   * device-independent: both ends compute it from the item's own metadata
   * (DOI, or title/year/author) and must arrive at the SAME value. A
   * local UUID alone would break lookup for independent imports. The
   * archive origin only corroborates changes to an existing citation.
   */
  static async identityKeyFor(item: LiteratureItem): Promise<string> {
    const key: string = CloudSyncService.itemIdentityKey(item)
    if (!item.id || (!key.startsWith('meta2:') && !key.startsWith('doi:'))) return key
    return await LibraryTransferService.artifactIdentity?.(item) ?? key
  }

  private static requestBudgetExhausted(client: CloudStorageClient): boolean {
    return client instanceof WebDavClient && WebDavClient.budgetExhausted()
  }

  // A restore can add attachments without changing the article revision.
  // Track the same file attributes as the file-hash cache, including changes
  // made outside Citeora that leave the file length intact.
  private static attachmentManifest(attachments: Array<Attachment>, context: common.UIAbilityContext): string {
    const rows: Array<string> = attachments.map((file: Attachment): string => {
      const path: string = StorageService.resolveAttachmentPath(file, context)
      if (path.length === 0) throw new Error('Missing PDF for attachment ' + file.id)
      const stat: fs.Stat = fs.statSync(path)
      if (stat.size <= 100 || (stat.size < file.fileSize && !StorageService.hasPdfEnvelope(path))) {
        throw new Error('Incomplete PDF for attachment ' + file.id)
      }
      return JSON.stringify([file.id, file.fileName, String(stat.size), file.isPrimary ? '1' : '0',
        String(file.createdTime), file.mimeType, String(stat.mtime), String(stat.ctime)])
    })
    return Sha256Compat.hashSmallStringSync(JSON.stringify(rows.sort()))
  }

  /** Short, file-safe cloud name for one item's attachment zip. */
  private static async itemZipName(itemKey: string): Promise<string> {
    try {
      const hex: string = /^sha256:[a-f0-9]{64}$/.test(itemKey) ? itemKey.substring(7) : await Sha256Compat.hashString(itemKey)
      return 'attachments/' + hex.substring(0, 16) + '.zip'
    } catch (_e) {
      return ''
    }
  }

  private static async preservedName(itemKey: string, digest: string, proof: string): Promise<string> {
    if (!itemKey || !/^[a-f0-9]{64}:[a-f0-9]{64}$/.test(proof) ||
      !proof.startsWith(digest + ':')) throw new Error('Invalid preserved PDF owner')
    const hash: string = await Sha256Compat.hashString(itemKey + '\n' + proof)
    return 'attachments/preserved-' + hash + '.zip'
  }

  /**
   * Build one item's attachment package (single-item archive + its PDFs) as a
   * zip in cache staging. The layout matches importLibraryFile's package
   * expectations: library.jsonl at the root plus files/<attachmentId>/<name>.
   * Returns the zip path; caller removes the staging tree.
   */
  static async buildItemZip(itemId: number,
    context: common.UIAbilityContext, itemKey: string = '', manifest: string = '',
    pins?: Map<Attachment, string>, sizes?: Map<Attachment, number>,
    preserved?: Map<string, string>, proof?: string[]): Promise<string> {
    const staging: string = context.cacheDir + '/citeora-itemzip-' +
      Date.now().toString() + '-' + Math.floor(Math.random() * 10000).toString()
    const unpacked: string = staging + '/unpacked'
    await CloudSyncService.ensureDirectory(unpacked)
    try {
      let digests: Map<string, string> = new Map<string, string>()
      let json: string = ''
      if (preserved) {
        digests = preserved
        json = await LibraryTransferService.buildPreservedPdfArchiveJson(itemId, context, itemKey, digests, proof)
      } else {
        json = await LibraryTransferService.buildSingleItemArchiveJson(itemId, context, '', pins, digests, sizes)
      }
      if (json.length === 0) {
        throw new Error('single item archive is empty')
      }
      if (!preserved && itemKey.length > 0 && !LibraryTransferService.matchesItemMetadata(json, itemKey)) {
        throw new Error('Article changed during ZIP creation')
      }
      const jsonFile: fs.File = await fs.open(unpacked + '/library.jsonl',
        fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC)
      try {
        const written: number = await fs.write(jsonFile.fd, json)
        if (itemKey || typeof written === 'number') {
          const length: number = new util.TextEncoder().encodeInto(json).byteLength
          if (written !== length) throw new Error('Incomplete ZIP metadata write')
        }
      } finally {
        await fs.close(jsonFile)
      }
      const attachments: Array<Attachment> = await DBHelper.queryAttachmentsByItemId(itemId)
      if (manifest.length > 0 && CloudSyncService.attachmentManifest(attachments, context) !== manifest) {
        throw new Error('Attachments changed during ZIP creation')
      }
      let copied: number = 0
      for (let i: number = 0; i < attachments.length; i++) {
        const src: string = StorageService.resolveAttachmentPath(attachments[i], context)
        // The JSONL already references each of these files. Publishing a
        // partial zip could replace a complete, recoverable cloud copy.
        if (src.length === 0) throw new Error('Missing PDF for attachment ' + attachments[i].id)
        const rel: string = 'files/' +
          LibraryTransferService.safeSegment(attachments[i].id, 'attachment') + '/' +
          LibraryTransferService.safeSegment(attachments[i].fileName, 'original.pdf')
        const dest: string = unpacked + '/' + rel
        await CloudSyncService.ensureDirectory(dest.substring(0, dest.lastIndexOf('/')))
        await fs.copyFile(src, dest)
        if (!digests.has(attachments[i].id) ||
          await CloudSyncService.byteDigest(dest) !== digests.get(attachments[i].id)) {
          throw new Error('PDF changed during ZIP creation')
        }
        copied++
      }
      if (copied === 0) {
        throw new Error('item has no readable attachment files')
      }
      if (manifest.length > 0 && CloudSyncService.attachmentManifest(attachments, context) !== manifest) {
        throw new Error('Attachment files changed during ZIP creation')
      }
      const zipPath: string = staging + '/item.zip'
      const options: zlib.Options = {
        level: zlib.CompressLevel.COMPRESS_LEVEL_DEFAULT_COMPRESSION
      }
      await zlib.compressFile(unpacked, zipPath, options)
      return zipPath
    } catch (e) {
      await CloudSyncService.removeTreeSafe(staging)
      throw e as Error
    }
  }

  private static async removeTreeSafe(root: string): Promise<void> {
    try {
      if (!(await fs.access(root))) return
      if ((await fs.stat(root)).isDirectory()) {
        const names: Array<string> = await fs.listFile(root)
        for (let i: number = 0; i < names.length; i++) {
          await CloudSyncService.removeTreeSafe(root + '/' + names[i])
        }
        await fs.rmdir(root)
      } else {
        await fs.unlink(root)
      }
    } catch (_e) {
    }
  }

  /**
   * Clean up leftover citeora-itemzip-* staging directories in the cache.
   * Each buildItemZip() call creates one; they are removed per-item in the
   * upload loop now, but older builds accumulated them.
   */
  private static async removeItemZipStagingDirs(
    context: common.UIAbilityContext): Promise<void> {
    try {
      const names: Array<string> = await fs.listFile(context.cacheDir)
      for (let i: number = 0; i < names.length; i++) {
        if (names[i].indexOf('citeora-itemzip-') === 0) {
          await CloudSyncService.removeTreeSafe(context.cacheDir + '/' + names[i])
        }
      }
    } catch (_e) {
    }
  }

  private static notifyPulledPdfs(count: number): void {
    if (count <= 0) return
    if (CloudSyncService.activeTask) {
      CloudSyncService.activeTask.pdfs += count
      if (CloudSyncService.activeTask.autoSteps?.length) CloudSyncService.activeTask.autoDownloads += count
      CloudSyncService.publishTask(false)
    }
    PreferencesUtil.addCloudPdfPulledTotal(count)
    const version: number = AppStorage.get<number>('pdfStoreReadyVersion') ?? 0
    AppStorage.setOrCreate<number>('pdfStoreReadyVersion', version + 1)
  }

  /** A directory listing can prove a known revision is still present.
   * Absence from a partial listing is never evidence that a file is missing. */
  private static async zipValidators(client: CloudStorageClient): Promise<Map<string, string>> {
    const tags: Map<string, string> = new Map<string, string>()
    if (!(client instanceof WebDavClient) || CloudSyncService.requestBudgetExhausted(client)) return tags
    try {
      const listing: WebDavListResult = await client.listCollection(CloudSyncService.remotePath('attachments'))
      if (listing.ok) {
        for (const entry of listing.entries) {
          if (!entry.isCollection && WebDavClient.isStrongEtag(entry.etag)) {
            tags.set('attachments/' + entry.name, entry.etag)
          }
        }
      }
    } catch (_unsupported) {
      // Some providers disallow PROPFIND. Fall back to per-object HEADs.
    }
    return tags
  }

  private static async zipHead(client: CloudStorageClient, remote: string): Promise<string | null> {
    if (CloudSyncService.requestBudgetExhausted(client)) throw new Error('ZIP request budget exhausted')
    const head: WebDavResponse | null = await client.head(CloudSyncService.remotePath(remote))
    if (head?.budgetPaused) throw new Error(CloudSyncService.MIRROR_PAUSED)
    if (head === null || head.status === 404) return null
    if (!head.ok) throw new Error('HTTP ' + head.status.toString())
    return head.headers['etag'] ?? ''
  }

  private static async mountedDigest(client: CloudStorageClient, remote: string): Promise<string> {
    const path: string = (client as HuaweiCloudClient).pathFor(CloudSyncService.remotePath(remote))
    try {
      return await taskpool.execute(hashCloudFile, path) as string
    } catch (_unavailable) {
      return CloudSyncService.byteDigest(path)
    }
  }

  // Verify every byte and the file identity. An archive or a byte-for-byte
  // copy requires no PDF revision scan and must never seed the revision cache.
  private static async byteDigest(path: string): Promise<string> {
    return StorageService.sha256File(path, true, '', false, false, { digestOnly: true })
  }

  private static async putGuarded(client: CloudStorageClient, remote: string,
    buffer: ArrayBuffer, tag: string, conditions: string = '', digest?: string): Promise<WebDavResponse> {
    const path: string = CloudSyncService.remotePath(remote)
    if (client instanceof WebDavClient) return client.putBufferIfMatch(path, buffer, tag, conditions)
    if (client instanceof HuaweiCloudClient) return client.putBuffer(path, buffer, tag, digest)
    throw new Error('Cloud client does not support conditional writes')
  }

  // HuaweiCloudClient builds a local validator from size, mtime and inode.
  // Only a change of filesystem attributes with the same declared size can
  // be a candidate for a *new* receipt. Opaque revisions are never rebound.
  private static zipTagChange(previous: string, current: string): string {
    if (!previous || !current) return 'unversioned'
    if (previous === current) return ''
    const format: RegExp = /^"([1-9]\d*)-(\d+)(?:-(-?\d+))?"$/
    const first = previous.match(format)
    const last = current.match(format)
    if (!first || !last) return 'revision'
    if (first[1] !== last[1]) return 'size'
    if (first[2] !== last[2]) return first[3] === last[3] ? 'mtime' : 'attributes'
    return 'inode'
  }

  // Older pending rows contain a manifest and a mount tag, not a ZIP digest.
  // Compare only for diagnostics. A previous pending row can never authorize a write.
  private static async logPendingZip(path: string, id: number, key: string,
    tag: string | null, manifest: string): Promise<void> {
    try {
      const prior = await DBHelper.queryZipReceipt(path, true)
      if (!prior || prior.itemId !== id || prior.itemKey !== key) return
      const change = tag === null ? 'missing' : CloudSyncService.zipTagChange(prior.etag, tag) || 'same'
      const sameLocal = prior.sha256 === manifest
      hilog.info(DOMAIN, TAG, 'ZIP prior pending: tag=' + change + ' localManifest=' + (sameLocal ? 'same' : 'different'))
    } catch (_unavailable) {
      // A diagnostic read must not change verification or the staging transaction.
    }
  }

  // The first observation of a replaced inode / timestamp is not a receipt.
  // Pin the exact new tag only between two identical HEADs and a full digest,
  // then wait for a separate FileSync round and repeat the strict check.
  private static async verifyMountedZip(context: common.UIAbilityContext, client: CloudStorageClient,
    record: ZipUploadReceipt, recheck: boolean): Promise<string> {
    const remote = CloudSyncService.stripDbRemotePath(record.path)
    if (!remote || !record.etag || !record.archiveDigest) return 'unversioned'
    try {
      const before = await CloudSyncService.zipHead(client, remote)
      if (before === null) return 'missing'
      const change = CloudSyncService.zipTagChange(record.etag, before)
      if (change === 'unversioned' || change === 'revision' || change === 'size') return change
      if (change && recheck) return 'unstable'
      const digest = await CloudSyncService.mountedDigest(client, remote)
      // A large mounted read can outlive a local edit. Validate the whole
      // set, including new supplements which were not part of the saved pins.
      if (!change && digest === record.archiveDigest) {
        try {
          const owner = DBHelper.queryActiveLiteratureItemById ?
            await DBHelper.queryActiveLiteratureItemById(record.itemId) :
            (await DBHelper.queryAllLiteratureItems()).find((row: LiteratureItem): boolean => row.id === record.itemId)
          if (!owner || owner.deletedAt > 0 || await CloudSyncService.identityKeyFor(owner) !== record.itemKey) return 'local'
          const files = await DBHelper.queryAttachmentsByItemId(record.itemId)
          if (CloudSyncService.attachmentManifest(files, context) !== record.manifest) return 'local'
        } catch (_changed) {
          return 'local'
        }
      }
      const after = await CloudSyncService.zipHead(client, remote)
      if (after === null) return 'missing'
      if (!after || before !== after) return 'unstable'
      if (!digest) return 'read'
      if (digest !== record.archiveDigest) return 'content'
      if (!change) return ''
      // This replaces only the in-memory candidate, never the staged DB tag.
      record.etag = before
      hilog.info(DOMAIN, TAG, 'ZIP same bytes: tag=' + change + ' source=' + record.origin)
      return 'recheck'
    } catch (_unavailable) {
      return 'read'
    }
  }

  private static async confirmZipBatch(context: common.UIAbilityContext, client: CloudStorageClient,
    scope: string, pending: ZipUploadReceipt[], confirmedIds?: Set<number>): Promise<boolean> {
    const retry: ZipUploadReceipt[] = []
    let batch = pending
    let i = 0
    let complete = true
    try {
      if (scope !== PreferencesUtil.cloudTargetPrefix()) throw new Error('Cloud target changed')
      CloudSyncService.phase('zipVerify', 0, -1, '', 'waitReceipts')
      await CloudSyncService.clearCloudConflictFlags(context, pending)
      for (let pass = 0; pass < 2; pass++) {
        const recheck = pass === 1
        if (recheck) {
          if (retry.length === 0) break
          batch = retry
          i = 0
          CloudSyncService.phase('zipVerify', 0, batch.length, '', 'waitRecheck')
        }
        if (scope !== PreferencesUtil.cloudTargetPrefix()) throw new Error('Cloud target changed')
        const verdict = await CloudSyncService.waitForFileSyncRound(
          Math.min(recheck ? 90000 : 15 * 60 * 1000, 30000 + batch.length * 5000), CloudSyncService.activeTask)
        hilog.info(DOMAIN, TAG, (recheck ? 'item zip recheck round: ' : 'item zip upload round: ') +
          verdict + ' (' + batch.length.toString() + ' zips)')
        const stage = verdict !== 'completed' ? 'pending' : recheck ? 'recheck' : 'receipts'
        for (; i < batch.length; i++) {
          const record = batch[i]
          CloudSyncService.phase('zipVerify', i, batch.length, record.name, stage)
          if (scope !== PreferencesUtil.cloudTargetPrefix()) throw new Error('Cloud target changed')
          if (verdict !== 'completed') {
            complete = false
            await DBHelper.markCloudSyncObjectPending(record.path)
            CloudSyncService.fileIssue(record.itemId, record.name, record.count, 0, verdict === 'timeout')
            continue
          }
          const reason = await CloudSyncService.verifyMountedZip(context, client, record, recheck)
          if (scope !== PreferencesUtil.cloudTargetPrefix()) throw new Error('Cloud target changed')
          if (reason) {
            await DBHelper.markCloudSyncObjectPending(record.path)
            if (reason === 'recheck') {
              retry.push(record)
              continue
            }
            complete = false
            hilog.warn(DOMAIN, TAG, 'ZIP verification held: reason=' + reason + ' source=' + record.origin)
            CloudSyncService.fileIssue(record.itemId, record.name, record.count, 0, false, false, false, reason)
            continue
          }
          if (record.pins.size > 0 || record.sizes.size > 0) {
            await DBHelper.refreshBackupDigests(record.pins, record.sizes)
          }
          if (scope !== PreferencesUtil.cloudTargetPrefix()) throw new Error('Cloud target changed')
          await DBHelper.upsertCloudSyncObject(record.path, record.itemId, record.itemKey, '', '', record.path,
            record.manifest + ':' + record.archiveDigest, record.revision, 'synced', record.etag)
          confirmedIds?.add(record.itemId)
          CloudSyncService.verifiedFiles(record.count)
          if (CloudSyncService.activeTask) CloudSyncService.activeTask.uploadedZips++
        }
        CloudSyncService.phase('zipVerify', batch.length, batch.length, '', stage)
      }
    } finally {
      // Include candidates held aside for a second pass if the first pass
      // throws. Once pass two begins, only its unvisited tail is outstanding.
      if (batch !== retry) {
        for (const deferred of retry) CloudSyncService.fileIssue(deferred.itemId, deferred.name, deferred.count)
      }
      for (; i < batch.length; i++) {
        const record = batch[i]
        CloudSyncService.fileIssue(record.itemId, record.name, record.count)
      }
    }
    return complete
  }

  /**
   * ZIP CHANNEL — upload: for every item with local PDFs, pack one zip and
   * write it to `attachments/<keyhash>.zip`. One file per item, one write,
   * original file names preserved inside the zip (immune to delivery-layer
   * renaming). Huawei pin changes require a confirmed daemon round. A
   * timeout can revalidate the staged package without rewriting its bytes.
   */
  static async uploadItemZips(context: common.UIAbilityContext,
    client: CloudStorageClient, archiveRequests: number = 0, onlyId: number = 0,
    snapshot?: LibraryTransferResult, selected?: number[], confirmedIds?: Set<number>): Promise<number> {
    const items: Array<LiteratureItem> = onlyId > 0 ? await CloudSyncService.retryCandidate(onlyId) :
      selected ? await CloudSyncService.activeCandidates(selected) : await DBHelper.queryAllLiteratureItems()
    if (selected && !items.length) return 0
    let folderReady: boolean = false
    let incomplete: boolean = false
    let failedStatus: number = 0
    let unverifiedSplit: boolean = false
    let uploaded: number = 0
    const pendingReceipt: ZipUploadReceipt[] = []
    const huawei: boolean = PreferencesUtil.getCloudProvider() === 'huawei'
    // A targeted retry needs one HEAD, never another full folder listing.
    let validators: Map<string, string> | null = onlyId > 0 || (selected && selected.length <= 10) ?
      new Map<string, string>() : null
    const scope: string = PreferencesUtil.cloudTargetPrefix()
    const start: number = onlyId > 0 || selected ? 0 : CloudSyncService.zipProbeCursor.get(scope) ?? 0
    // Give new files, modified records and unfinished uploads first access
    // to the queue. A scheduling hint never replaces the per-object proof.
    if (huawei && !onlyId && !selected && start === 0 && DBHelper.confirmedZipItems) {
      const confirmed = await DBHelper.confirmedZipItems(scope)
      items.sort((a: LiteratureItem, b: LiteratureItem): number =>
        Number(confirmed.has(a.id)) - Number(confirmed.has(b.id)))
    }
    let paused: boolean = false
    let firstDeferred: number = -1
    let nextDeferred: number = -1
    let retryAddress: string = ''
    let foreignZip: string = ''
    // These are reconciliation candidates, not a promise to upload N PDFs.
    if (CloudSyncService.activeTask) CloudSyncService.activeTask.queuedZips = 0
    CloudSyncService.phase('pdfUpload', 0, items.length)
    for (let i: number = 0; i < items.length; i++) {
      if (scope !== PreferencesUtil.cloudTargetPrefix()) break
      const index: number = (start + i) % items.length
      const item: LiteratureItem = items[index]
      CloudSyncService.phase('pdfUpload', i, items.length, item.title, 'inspect')
      const reserved: string = retryAddress
      const rejected: string = foreignZip
      retryAddress = ''
      foreignZip = ''
      if (item.deletedAt > 0) continue
      const attachments: Array<Attachment> = await DBHelper.queryAttachmentsByItemId(item.id)
      if (!attachments.length && onlyId > 0) throw new Error('No PDF to retry')
      if (attachments.length === 0) continue
      let fileCount = attachments.length
      const displayName = fileCount === 1 && attachments[0].fileName ? attachments[0].fileName : item.title
      const itemKey: string = reserved || await CloudSyncService.identityKeyFor(item)
      const binding = onlyId ? CloudSyncService.retryOriginals.get(item.id) : undefined
      const originalProof = binding?.proof ?? snapshot?.cloudOriginals?.get(item.id) ?? ''
      if (binding && (binding.scope !== scope || binding.itemKey !== itemKey)) {
        throw new Error('Preserved PDF owner changed')
      }
      if (originalProof) {
        const owner = snapshot?.cloudOriginalOwners?.get(item.id)
        if (owner && owner !== CloudSyncService.itemIdentityKey(item)) {
          throw new Error('Preserved PDF owner changed since catalog export')
        }
        CloudSyncService.retryOriginals.set(item.id, { proof: originalProof, scope: scope, itemKey: itemKey })
      }
      const remote: string = itemKey.length > 0 ? await CloudSyncService.itemZipName(itemKey) : ''
      if (remote.length === 0) {
        CloudSyncService.fileIssue(item.id, displayName, fileCount)
        incomplete = true
        continue
      }
      const dbPath: string = scope + remote
      let zipPath: string = ''
      let incoming: string = ''
      let nextAlias: number = CloudSyncService.zipUploadCursor.get(dbPath) ?? 1
      let budgetPaused: boolean = false
      let split: SplitZipMerge | undefined = CloudSyncService.pendingZipMerges.get(dbPath)
      try {
        let manifest: string = ''
        try {
          manifest = CloudSyncService.attachmentManifest(attachments, context)
        } catch (_missingFile) {
          // A surviving DB row can point at a lost PDF. Probe even a previously
          // acknowledged package for a repair, but never publish a partial set.
          hilog.warn(DOMAIN, TAG, 'Probing ZIP for missing local attachment of item ' + item.id.toString())
        }
        if (originalProof && manifest) {
          const path = await CloudSyncService.preservedName(itemKey, originalProof.split(':')[0], originalProof)
          const receipt = await DBHelper.queryZipReceipt(CloudSyncService.dbRemotePath(path))
          if (receipt && receipt.itemId === item.id && receipt.itemKey === itemKey &&
            WebDavClient.isStrongEtag(receipt.etag) && receipt.sha256.split(':')[0] === manifest &&
            await CloudSyncService.zipHead(client, path) === receipt.etag &&
            (!huawei || await CloudSyncService.mountedDigest(client, path) === receipt.sha256.split(':')[1])) {
            confirmedIds?.add(item.id)
            CloudSyncService.verifiedFiles(fileCount)
            continue
          }
        }
        if (originalProof) split = undefined
        const receipt: CloudSyncObjectRecord | null = originalProof ? null : await DBHelper.queryZipReceipt(dbPath)
        // A server can stop sending the library ETag between windows.
        // Re-evaluate an obsolete reservation instead of waiting forever.
        if (split && split.transfer.legacyPublicationReserve > 0 &&
          split.transfer.legacyPublicationReserve + archiveRequests < WebDavClient.REQUEST_BUDGET &&
          WebDavClient.budgetExhausted(split.transfer.legacyPublicationReserve)) {
          budgetPaused = true
          throw new Error('Pending split ZIP requires a fresh WebDAV window')
        }
        if (validators === null && !split && !originalProof) validators = await CloudSyncService.zipValidators(client)
        const listed: string | undefined = validators?.get(remote)
        if (!listed && CloudSyncService.requestBudgetExhausted(client)) {
          // PROPFIND may be incomplete or unsupported. Rotate probes to avoid
          // starving the back of the library. Never acknowledge a dirty ZIP.
          if (!paused && !onlyId && !selected) CloudSyncService.zipProbeCursor.set(scope, index)
          paused = true
          if (onlyId || selected || !manifest || receipt === null || receipt.itemId !== item.id ||
            receipt.sha256 !== manifest || !WebDavClient.isStrongEtag(receipt.etag)) {
            incomplete = true
            CloudSyncService.fileIssue(item.id, displayName, fileCount, 0, true)
          }
          continue
        }
        const head: string | null = originalProof ? null : listed ?? await CloudSyncService.zipHead(client, remote)
        if (huawei && !originalProof && !receipt) {
          await CloudSyncService.logPendingZip(dbPath, item.id, itemKey, head, manifest)
        }
        if (scope !== PreferencesUtil.cloudTargetPrefix()) throw new Error('Cloud target changed')
        if (split && (head !== null || split.itemId !== item.id || split.manifest !== manifest ||
          (split.source !== remote && (await CloudSyncService.zipHead(client, split.source) !== null ||
            await CloudSyncService.zipHead(client, remote + '.idx') !== null)))) {
          split = undefined
        }
        // A transient HEAD failure above is not a changed alias. Keep the
        // already imported package and verification cursor until all probes finish.
        CloudSyncService.pendingZipMerges.delete(dbPath)
        if (head !== null) {
          CloudSyncService.zipUploadCursor.delete(dbPath)
          await CloudSyncService.discardAliasDownloads(CloudSyncService.dbRemotePath(itemKey))
        }
        let known: boolean = manifest.length > 0 && head !== null && WebDavClient.isStrongEtag(head) &&
          receipt !== null && receipt.itemId === item.id && receipt.etag === head && receipt.sha256.length > 0
        // A Huawei mount tag describes file attributes. In-place delivery
        // can replace the contents without changing any of those attributes.
        // Older receipts carry only the attachment manifest, so remerge them.
        const recorded: string[] = (receipt?.sha256 ?? '').split(':')
        if (known && huawei) {
          known = recorded.length === 2 && recorded[1].length > 0 &&
            await CloudSyncService.mountedDigest(client, remote) === recorded[1]
        }
        if (known && recorded[0] === manifest && !originalProof) {
          // Older Huawei builds wrote the receipt before the daemon and the
          // digest transaction completed. A stale primary pin must rejoin
          // verification even though neither the manifest nor ETag changed.
          const pinned: Attachment | undefined = huawei ?
            attachments.find((file: Attachment): boolean => file.isPrimary && !!file.promotionDigest) : undefined
          const local = pinned ? StorageService.resolveAttachmentPath(pinned, context, true) : ''
          const stamp = pinned && snapshot?.cloudPrimaryHashes ?
            LibraryTransferService.cloudFileStamp(pinned, local) : ''
          if (!pinned || (stamp && snapshot?.cloudPrimaryHashes.get(stamp) === pinned.promotionDigest) ||
            await CloudSyncService.byteDigest(local) === pinned.promotionDigest) {
            confirmedIds?.add(item.id)
            CloudSyncService.verifiedFiles(fileCount)
            continue
          }
          known = false
        }
        let tag: string = head ?? ''
        let predecessor: string = huawei && known ? recorded[1] : ''
        // Old receipts have no validator. Never replace an unknown package
        // with a partial local set, even when the metadata revision matches.
        const keys: Array<string> = originalProof ? [] :
          head === null ? await CloudSyncService.artifactKeys(item, itemKey) : [itemKey]
        let matchedRemote: boolean = false
        for (let k: number = 0; !known && !split && k < keys.length; k++) {
          if (k > 0 && k < nextAlias) continue
          const source: string = k === 0 ? remote : await CloudSyncService.itemZipName(keys[k])
          if (!source) throw new Error('Cannot resolve legacy ZIP')
          if (k > 0 && source === rejected) {
            nextAlias = k + 1
            continue
          }
          if (CloudSyncService.requestBudgetExhausted(client)) throw new Error('ZIP request budget exhausted')
          // A legacy alias may consist solely of .idx and .pN files.
          // The downloader verifies both layouts and distinguishes a
          // confirmed miss from a failed or budget-paused index probe.
          if (!incoming) incoming = context.cacheDir + '/citeora-merge-' + item.id.toString() + '-' + Date.now().toString() + '.zip'
          const transfer: WebDavResponse = new WebDavResponse()
          if (k > 0) transfer.legacyOwner = CloudSyncService.dbRemotePath(itemKey)
          const plainMissing: boolean = k === 0 && head === null
          const resumeKey: string = client instanceof WebDavClient ? CloudSyncService.dbRemotePath(source) : ''
          const found: boolean = plainMissing ?
            await CloudSyncService.getLarge(client, CloudSyncService.remotePath(source), incoming, transfer, true,
              resumeKey, archiveRequests) :
            await CloudSyncService.downloadArchiveTo(client, CloudSyncService.remotePath(source), incoming, transfer,
              resumeKey, archiveRequests)
          if (!found) {
            if ((k > 0 || plainMissing) && transfer.status === 404) {
              if (k > 0) nextAlias = k + 1
              continue
            }
            budgetPaused = transfer.budgetPaused
            failedStatus = transfer.status
            throw new Error('Cannot verify remote ZIP ' + String(transfer.status))
          }
          const merged: LibraryTransferResult =
            await LibraryTransferService.importLibraryFile(incoming, context, false, itemKey, item)
          // A former citation owner may still occupy the public path.
          // Restart this item once at its own address, with fresh validators,
          // merge state and receipt. Never carry the other owner's ETag over.
          if (!reserved && !merged.success && merged.zipIdentityMismatch && source === remote &&
            itemKey.startsWith('meta2:') && itemKey === CloudSyncService.itemIdentityKey(item)) {
            const address: string = await LibraryTransferService.reserveArtifactAddress(item)
            if (address && address !== itemKey) {
              retryAddress = address
              foreignZip = source
              break
            }
          }
          if (!merged.success && !(source !== remote && merged.zipIdentityMismatch)) {
            throw new Error(merged.message)
          }
          if (k > 0 && !merged.success) nextAlias = k + 1
          if (merged.success) {
            if (merged.attachments > 0) {
              CloudSyncService.notifyPulledPdfs(merged.attachments)
              uploaded++
            }
            const files: Array<Attachment> = await DBHelper.queryAttachmentsByItemId(item.id)
            fileCount = files.length
            manifest = CloudSyncService.attachmentManifest(files, context)
            if (head === null && transfer.legacyIndexText) {
              split = { itemId: item.id, source: source, alias: source !== remote, manifest: manifest, transfer: transfer }
            }
            if (source === remote && !plainMissing) {
              // Pin any write to the revision whose bytes were actually
              // merged, never to a later HEAD or an earlier listing.
              tag = transfer.headers['etag'] ?? ''
              if (files.length === merged.pdfAttachmentReferences) {
                // A previous round may have staged the complete ZIP and
                // timed out. Verify it and await a new receipt without PUT.
                const pins: Map<Attachment, string> = merged.matchedBackupPins ?? new Map<Attachment, string>()
                const sizes: Map<Attachment, number> = merged.matchedBackupSizes ?? new Map<Attachment, number>()
                // A process or DB failure immediately after PUT can leave
                // no staging row at all. Any Huawei ZIP lacking a verified
                // receipt must rejoin the daemon round, even without pins.
                if (huawei) {
                  pendingReceipt.push({ origin: 'existing', name: displayName, count: fileCount, path: dbPath,
                    itemId: item.id, itemKey: itemKey,
                    manifest: manifest, archiveDigest: await CloudSyncService.byteDigest(incoming),
                    revision: item.dateModified, etag: tag, pins: pins, sizes: sizes })
                  if (CloudSyncService.activeTask) CloudSyncService.activeTask.queuedZips = pendingReceipt.length
                } else if (pins.size > 0 || sizes.size > 0) {
                  await DBHelper.refreshBackupDigests(pins, sizes)
                }
                await DBHelper.upsertCloudSyncObject(dbPath, item.id, itemKey, '', '', dbPath,
                  manifest, item.dateModified, huawei ? 'staged' : 'synced', tag)
                if (!huawei) {
                  confirmedIds?.add(item.id)
                  CloudSyncService.verifiedFiles(fileCount)
                }
                matchedRemote = true
                break
              }
              if (!WebDavClient.isStrongEtag(tag)) throw new Error('Cannot replace unversioned ZIP')
              if (huawei) predecessor = await CloudSyncService.byteDigest(incoming)
            }
            break
          }
        }
        if (retryAddress) {
          i--
          continue
        }
        if (matchedRemote) continue
        if (!manifest) throw new Error('Cannot recover missing local attachment')
        if (CloudSyncService.requestBudgetExhausted(client)) throw new Error('ZIP request budget exhausted')
        if (split) folderReady = true
        if (!folderReady) {
          await CloudSyncService.ensureRemoteFolder(context, 'attachments')
          folderReady = true
        }
        if (CloudSyncService.requestBudgetExhausted(client)) throw new Error('ZIP request budget exhausted')
        const pins: Map<Attachment, string> = new Map<Attachment, string>()
        const sizes: Map<Attachment, number> = new Map<Attachment, number>()
        CloudSyncService.phase('pdfUpload', i, items.length, displayName, 'pack')
        let destination: string = remote
        let existing: WebDavResponse | null = null
        if (!originalProof) {
          zipPath = await CloudSyncService.buildItemZip(item.id, context, itemKey, manifest, pins, sizes)
        } else {
          // Only a byte-identical original with a local import receipt may
          // take this path. It never replaces a normal ZIP or advances a pin.
          const originals = new Map<string, string>()
          const proof: string[] = []
          zipPath = await CloudSyncService.buildItemZip(item.id, context, itemKey, manifest, pins, sizes, originals, proof)
          const primary = attachments.find((file: Attachment): boolean => file.isPrimary)
          const digest = primary ? originals.get(primary.id) ?? '' : ''
          if (originalProof !== proof[0]) throw new Error('Preserved PDF changed since catalog export')
          destination = await CloudSyncService.preservedName(itemKey, digest, proof[0])
          tag = ''
          predecessor = ''
          const savedTag = await CloudSyncService.zipHead(client, destination)
          if (huawei) {
            await CloudSyncService.logPendingZip(CloudSyncService.dbRemotePath(destination), item.id, itemKey,
              savedTag, manifest)
          }
          if (savedTag !== null) {
            if (!incoming) incoming = context.cacheDir + '/citeora-original-' + item.id + '-' + Date.now() + '.zip'
            existing = new WebDavResponse()
            if (!WebDavClient.isStrongEtag(savedTag) || !await CloudSyncService.downloadArchiveTo(
              client, CloudSyncService.remotePath(destination), incoming, existing, '', archiveRequests) ||
              existing.headers['etag'] !== savedTag || !await LibraryTransferService.verifyPreservedPdfArchive(
                incoming, context, itemKey, digest, originals) ||
              await CloudSyncService.zipHead(client, destination) !== savedTag) {
              throw new Error('Cannot verify preserved PDF archive')
            }
            existing.ok = true
          } else if (!await LibraryTransferService.verifyPreservedPdfArchive(
            zipPath, context, itemKey, digest, originals)) {
            throw new Error('Invalid staged original PDF archive')
          }
        }
        const receiptPath = scope + destination
        if (scope !== PreferencesUtil.cloudTargetPrefix()) throw new Error('Cloud target changed')
        if (!existing && CloudSyncService.requestBudgetExhausted(client)) throw new Error('ZIP request budget exhausted')
        const data: ArrayBuffer = existing ? new ArrayBuffer(0) : await CloudSyncService.readAllBytes(zipPath)
        if (split && !await CloudSyncService.verifyLegacyIndex(client, CloudSyncService.remotePath(split.source),
          split.transfer, true, split, archiveRequests)) {
          budgetPaused = true
          throw new Error('Cannot yet verify split ZIP for publication')
        }
        if (scope !== PreferencesUtil.cloudTargetPrefix()) throw new Error('Cloud target changed')
        CloudSyncService.phase('pdfUpload', i, items.length, displayName, 'submit')
        const put: WebDavResponse = existing ?? await CloudSyncService.putGuarded(client, destination, data, tag,
          split?.transfer.legacyPublicationIf ?? '', predecessor)
        if (!put.ok) {
          incomplete = true
          failedStatus = put.status
          CloudSyncService.fileIssue(item.id, displayName, fileCount, put.status, !!put.budgetPaused)
          hilog.warn(DOMAIN, TAG,
            `item zip upload failed ${remote}: ${CloudSyncService.httpErrorMessage(put)}`)
          if (put.status === 409 || put.status === 503) break
          continue
        }
        CloudSyncService.zipUploadCursor.delete(dbPath)
        // Writing to Huawei's local mount is only staging. Preserve the
        // previous recoverable revision until the daemon confirms arrival.
        if (huawei) {
          pendingReceipt.push({ origin: existing ? 'preserved' : 'staged', name: displayName, count: fileCount,
            path: receiptPath, itemId: item.id, itemKey: itemKey,
            manifest: manifest, archiveDigest: existing ? await CloudSyncService.byteDigest(incoming) :
              await CloudSyncService.bufferDigest(data),
            revision: item.dateModified, etag: put.headers['etag'] ?? '', pins: pins, sizes: sizes })
          if (CloudSyncService.activeTask) CloudSyncService.activeTask.queuedZips = pendingReceipt.length
        } else if (pins.size > 0 || sizes.size > 0) await DBHelper.refreshBackupDigests(pins, sizes)
        if (!existing) {
          uploaded++
          if (CloudSyncService.activeTask?.autoSteps?.length) CloudSyncService.activeTask.autoUploads++
        }
        // A crash between staging and the daemon callback must not create
        // a skip receipt. Retry by inspecting the staged bytes after restart.
        await DBHelper.upsertCloudSyncObject(receiptPath, item.id, itemKey, '', '', receiptPath,
          manifest, item.dateModified, huawei ? 'staged' : 'synced', put.headers['etag'] ?? '')
        if (!huawei) {
          confirmedIds?.add(item.id)
          CloudSyncService.verifiedFiles(fileCount)
          if (CloudSyncService.activeTask) CloudSyncService.activeTask.uploadedZips++
        }
      } catch (packError) {
        incomplete = true
        const reason: string = (packError as Error).message
        if (reason === CloudSyncService.MIRROR_PAUSED) budgetPaused = true
        const status = reason.match(/HTTP (\d{3})|Cannot verify remote ZIP (\d{3})/)
        // A staged PUT can outlive a failed staging-receipt write. Keep
        // it in this round for confirmation and count the verdict once.
        if (pendingReceipt[pendingReceipt.length - 1]?.itemId !== item.id) {
          CloudSyncService.fileIssue(item.id, displayName, fileCount,
            status ? Number(status[1] || status[2]) : 0, budgetPaused || reason === 'ZIP request budget exhausted',
            false, reason === 'Unconfirmed PDF revision')
        }
        if (reason === CloudSyncService.UNVERIFIED_SPLIT) unverifiedSplit = true
        if (reason === 'HTTP 409') failedStatus = 409
        if (reason === 'HTTP 503') failedStatus = 503
        if (split && (reason === 'HTTP 409' || reason === 'HTTP 503')) {
          CloudSyncService.pendingZipMerges.set(dbPath, split)
        }
        hilog.warn(DOMAIN, TAG, `item zip build failed ${item.id}: ` +
          reason)
        if (budgetPaused || CloudSyncService.requestBudgetExhausted(client)) {
          if (split && (budgetPaused || reason === 'ZIP request budget exhausted')) {
            // Resume pending verification in a fresh window. Keep only
            // digests for a fully merged package, never the PDF data.
            CloudSyncService.pendingZipMerges.set(dbPath, split)
          }
          if (nextAlias > 1) CloudSyncService.zipUploadCursor.set(dbPath, nextAlias)
          // A large split may need a fresh window even when hundreds of
          // requests are still available to the following ordinary items.
          if (budgetPaused && reason !== CloudSyncService.MIRROR_PAUSED && !CloudSyncService.requestBudgetExhausted(client)) {
            if (firstDeferred < 0) firstDeferred = index
            else if (nextDeferred < 0) nextDeferred = index
            continue
          }
          if (!paused && !onlyId && !selected) CloudSyncService.zipProbeCursor.set(scope, index)
          paused = true
          break
        }
        if (failedStatus === 409 || failedStatus === 503) break
      } finally {
        if (incoming.length > 0) {
          try {
            await fs.unlink(incoming)
          } catch (_cleanupError) {
          }
        }
        // The staging directory (citeora-itemzip-XXX/) contains the unpacked/
        // subdirectory with library.jsonl and file copies alongside the zip.
        // Only the zip path was cleaned before; the unpacked tree leaked.
        try {
          if (zipPath.length > 0) {
            // Derive staging root from zip path: staging = dirname(zipPath)
            const stagingDir: string = zipPath.substring(0, zipPath.lastIndexOf('/'))
            if (stagingDir.length > 0) {
              await CloudSyncService.removeTreeSafe(stagingDir)
            }
          }
        } catch (_e) {
        }
      }
    }
    if (!paused && !failedStatus) CloudSyncService.phase('pdfUpload', items.length, items.length)
    // Give a late split one fresh window. If it still cannot finish,
    // rotate to the unvisited tail instead of always restarting at it.
    if (!onlyId && !selected && firstDeferred >= 0 && (firstDeferred !== start || !paused)) {
      CloudSyncService.zipProbeCursor.set(scope,
        firstDeferred === start && nextDeferred >= 0 ? nextDeferred : firstDeferred)
    } else if (!onlyId && !selected && !paused) CloudSyncService.zipProbeCursor.delete(scope)
    if (huawei && pendingReceipt.length > 0) {
      const writes = pendingReceipt.filter((record: ZipUploadReceipt): boolean => record.origin === 'staged').length
      hilog.info(DOMAIN, TAG, 'ZIP candidates=' + pendingReceipt.length + ' writes=' + writes)
      if (!await CloudSyncService.confirmZipBatch(context, client, scope, pendingReceipt, confirmedIds)) incomplete = true
    }
    if (scope !== PreferencesUtil.cloudTargetPrefix()) throw new Error('Cloud target changed')
    if (incomplete) {
      const detail: string = failedStatus > 0 ? ' (HTTP ' + failedStatus.toString() + ')' : ''
      // With an exceptionally large untagged library the budget may be
      // gone before the ZIP index is even reachable. No split is known yet.
      const archiveLimit: boolean = client instanceof WebDavClient &&
        archiveRequests + 5 > WebDavClient.REQUEST_BUDGET && CloudSyncService.requestBudgetExhausted(client)
      throw new Error(I18nUtil.getString(context, $r('app.string.cloud_zip_upload_pending').id) + detail +
        (unverifiedSplit ? ' ' + CloudSyncService.UNVERIFIED_SPLIT :
          archiveLimit ? ' WebDAV 主库下载占用了大部分请求额度，剩余额度不足以完成附件核验' : ''))
    }
    return uploaded
  }

  // Older providers could mix precomposed and decomposed characters even
  // within one name. Split only at code points that actually decompose.
  // Bound the search: a name containing n accents has 2^n possible forms.
  private static legacySpellings(value: string, exhaustive: boolean = false): string[] {
    const nfc: string = value.normalize('NFC')
    if (nfc === nfc.normalize('NFD')) return [nfc]
    const offsets: number[] = []
    for (let i: number = 0; i < nfc.length;) {
      const point: string = String.fromCodePoint(nfc.codePointAt(i) as number)
      if (point !== point.normalize('NFD')) offsets.push(i)
      if (exhaustive && offsets.length > 6) return []
      i += point.length
    }
    // A single imported accent may occur at either end of a long name.
    // Keep the original singleton order. The final budget is applied after
    // deduplicating paths so these cannot evict the last masks prematurely.
    const variants: Set<string> = new Set<string>([nfc])
    for (let j: number = 0; j < offsets.length && variants.size < 32; j++) {
      const slot: number = j % 2 === 0 ? j / 2 : offsets.length - Math.ceil(j / 2)
      const pos: number = offsets[slot]
      const point: string = String.fromCodePoint(nfc.codePointAt(pos) as number)
      const left: string = nfc.substring(0, pos)
      const right: string = nfc.substring(pos + point.length)
      variants.add(left + point.normalize('NFD') + right)
      if (variants.size < 32) variants.add(left.normalize('NFD') + point + right.normalize('NFD'))
    }
    const maskBits: number = Math.min(exhaustive ? 6 : 5, offsets.length)
    for (let mask: number = 1; mask < Math.pow(2, maskBits); mask++) {
      let spelling: string = nfc
      for (let k: number = maskBits - 1; k >= 0; k--) {
        if ((mask & (1 << k)) === 0) continue
        const pos: number = offsets[k]
        const point: string = String.fromCodePoint(nfc.codePointAt(pos) as number)
        spelling = spelling.substring(0, pos) + point.normalize('NFD') + spelling.substring(pos + point.length)
      }
      variants.add(spelling)
    }
    return Array.from(variants)
  }

  private static zipKeys(item: LiteratureItem, itemKey: string): Array<string> {
    const keys: Array<string> = [itemKey]
    if (itemKey.startsWith('doi:')) {
      // Legacy writers stripped the URL only. Keep their exact whitespace
      // and optional 'doi:' prefix for reads, never for new uploads.
      const prior: string = (item.doi ?? '').trim().toLowerCase().replace(/^https?:\/\/(dx\.)?doi\.org\//, '')
      if (prior && 'doi:' + prior !== itemKey) keys.push('doi:' + prior)
      return keys
    }
    if (!itemKey.startsWith('meta2:')) return keys
    // Older versions published four-field keys before issue metadata
    // distinguished otherwise identical citations. Probe only for reads.
    const canonical: string[] = JSON.parse(itemKey.substring(6)) as string[]
    if (canonical.length > 4) keys.push('meta2:' + JSON.stringify(canonical.slice(0, 4)))
    if (canonical.length === 12) keys.push('meta2:' + JSON.stringify(canonical.slice(0, 10)))
    // Before NFC normalization the cloud path depended on the encoding
    // supplied by the metadata provider. Probe those addresses read-only.
    const title: string = (item.title ?? '').trim().toLowerCase().replace(/\s+/g, ' ')
    const author: string = (item.author ?? '').trim().toLowerCase().replace(/\s+/g, ' ')
    const year: string = (item.year ?? 0).toString()
    const link: string = (item.link ?? '').trim()
    // The two fields can originate from different providers, so historical
    // addresses may have used different Unicode forms within one key.
    const names: string[][] = [[title, author],
      [title.normalize('NFD'), author.normalize('NFD')],
      [title.normalize('NFC'), author.normalize('NFD')],
      [title.normalize('NFD'), author.normalize('NFC')]]
    const titles: string[] = CloudSyncService.legacySpellings(title)
    const authors: string[] = CloudSyncService.legacySpellings(author)
    // Interleave changes to the two fields so neither monopolizes the
    // bounded list when supplied with very long international metadata.
    for (let n: number = 1; n < titles.length + authors.length - 1 && names.length < 64; n++) {
      for (let j: number = 0; j <= n && names.length < 64; j++) {
        if (j < titles.length && n - j < authors.length) names.push([titles[j], authors[n - j]])
      }
    }
    const oldKeys: string[] = [LibraryTransferService.legacyItemIdentity(item)]
    const extraKeys: string[] = []
    for (let i: number = 0; i < names.length; i++) {
      const name: string[] = names[i]
      if (name[0] === name[0].normalize('NFC') && name[1] === name[1].normalize('NFC')) continue
      const address: string = 'meta2:' + JSON.stringify([name[0], year, name[1], link])
      // Reserve the original 35 pairs and their aliases. Use spare probes
      // for mixed spellings of the actual title/author and URL.
      if (i >= 35) {
        extraKeys.push(address)
        continue
      }
      keys.push(address)
      oldKeys.push('meta:' + name[0] + '|' + year + '|' + name[1].split(',')[0])
    }
    if (link) {
      const linked: string[] = keys.slice()
      for (let i: number = 0; i < linked.length; i++) {
        const fields: string[] = JSON.parse(linked[i].substring(6)) as string[]
        fields[3] = ''
        keys.push('meta2:' + JSON.stringify(fields))
      }
    }
    return Array.from(new Set<string>(keys.concat(oldKeys, extraKeys))).slice(0, 108)
  }

  // Preserve the existing probe order. A mixed spelling added late in the
  // first pass may also predate the URL or the full-author key format. Try
  // these aliases last, within the same per-request WebDAV budget.
  private static zipLookupKeys(item: LiteratureItem, itemKey: string): string[] {
    const keys: string[] = CloudSyncService.zipKeys(item, itemKey)
    if (!itemKey.startsWith('meta2:')) return keys
    const all: Set<string> = new Set<string>(keys)
    for (let i: number = 0; i < keys.length; i++) {
      if (!keys[i].startsWith('meta2:')) continue
      const fields: string[] = JSON.parse(keys[i].substring(6)) as string[]
      fields[3] = ''
      all.add('meta2:' + JSON.stringify(fields))
      all.add('meta:' + fields[0] + '|' + fields[1] + '|' + fields[2].split(',')[0])
    }
    // The short list above prioritizes previous spellings. Complete the
    // cross-product for up to six accents across both fields, including
    // the pre-URL and first-author formats (64 spellings × 3 addresses).
    const canonical: string[] = JSON.parse(itemKey.substring(6)) as string[]
    const titles: string[] = CloudSyncService.legacySpellings(canonical[0], true)
    const authors: string[] = CloudSyncService.legacySpellings(canonical[2], true)
    if (titles.length * authors.length <= 64) {
      for (const title of titles) {
        for (const author of authors) {
          all.add('meta2:' + JSON.stringify([title, canonical[1], author, canonical[3]]))
          all.add('meta2:' + JSON.stringify([title, canonical[1], author, '']))
          all.add('meta:' + title + '|' + canonical[1] + '|' + author.split(',')[0])
        }
      }
    }
    // Completing a citation changes the ten-field address. Check the
    // previous subsets with and without a URL. An edit may add both.
    if (canonical.length === 10) {
      const positions: number[] = []
      for (let i: number = 4; i < 10; i++) if (canonical[i]) positions.push(i)
      const full: number = (1 << positions.length) - 1
      for (let mask: number = 1; mask < full; mask++) {
        const prior: string[] = canonical.slice()
        for (let i: number = 0; i < positions.length; i++) {
          if ((mask & (1 << i)) === 0) prior[positions[i]] = ''
        }
        all.add('meta2:' + JSON.stringify(prior))
        if (prior[3]) {
          prior[3] = ''
          all.add('meta2:' + JSON.stringify(prior))
        }
      }
    }
    return Array.from(all).slice(0, canonical.length === 10 ? 320 : (canonical.length > 4 ? 256 : 192))
  }

  private static async artifactKeys(item: LiteratureItem, itemKey: string): Promise<string[]> {
    const base: string = itemKey.startsWith('meta2:') || itemKey.startsWith('doi2:') ? CloudSyncService.itemIdentityKey(item) : itemKey
    const keys: string[] = base !== itemKey ? [itemKey, base] : CloudSyncService.zipLookupKeys(item, itemKey)
    if (!item.id || !itemKey.startsWith('meta2:')) return keys
    // Keep historical scoped addresses ahead of a shared fallback. A
    // replica can adopt a peer's origin without moving the original ZIP.
    const scoped: string = await LibraryTransferService.boundArtifactAddress(item)
    const historical: string[] = scoped ? [scoped].concat(await LibraryTransferService.artifactAliases(item)) : []
    let prior: string[] = item.author?.trim() || item.year ? [] : await DBHelper.priorSparseAddresses(item.id)
    prior = prior.map((key: string): string => key.replace(/^alias256:/, 'sha256:'))
    if (prior.length && scoped) {
      const aliases: string[] = (await DBHelper.itemSyncAliases(item.id)).get(item.id) ?? []
      prior = LibraryTransferService.sparseArtifactKeys(prior, await DBHelper.itemSyncOrigin(item.id), aliases)
    }
    return Array.from(new Set<string>([itemKey].concat(historical, prior, keys)))
  }

  // Only for searches spanning a full request window. A listing may be
  // partial, so use positive matches in their usual order as hints only.
  private static async listedLegacyZip(client: WebDavClient, keys: string[]): Promise<string> {
    try {
      const listing: WebDavListResult = await client.listCollection(CloudSyncService.remotePath('attachments'))
      if (!listing.ok || listing.entries.length === 0) return ''
      const names: Set<string> = new Set<string>()
      for (const entry of listing.entries) {
        if (!entry.isCollection) names.add('attachments/' + entry.name)
      }
      for (let i: number = 1; i < keys.length; i++) {
        const path: string = await CloudSyncService.itemZipName(keys[i])
        if (path && (names.has(path) || names.has(path + '.idx'))) return CloudSyncService.remotePath(path)
      }
    } catch (_unsupported) {
      // Some providers disable PROPFIND. Continue the resumable GETs.
    }
    return ''
  }

  /** Try another address only after absence or a confirmed owner mismatch. Failed or
   * throttled requests must not turn into a cached negative or a stale pull.
   * The importer verifies the complete identity inside either package. */
  private static async downloadItemZip(client: CloudStorageClient, item: LiteratureItem,
    itemKey: string, local: string, transfer: WebDavResponse, queue?: Array<string>,
    acceptCandidate?: () => Promise<boolean>, afterMirror: boolean = false): Promise<boolean> {
    const keys: Array<string> = await CloudSyncService.artifactKeys(item, itemKey)
    const scope: string = client instanceof WebDavClient && keys.length > 1 ?
      CloudSyncService.dbRemotePath(itemKey) : ''
    const resume: number = CloudSyncService.zipDownloadCursor.get(scope) ?? 0
    let hint: string = ''
    let mismatch: boolean = false
    for (let i: number = 0; i < keys.length; i++) {
      // Recheck the canonical package on every pass; a newer upload may
      // have appeared since the last window. Each miss also checks .idx.
      if (i > 0 && i < resume) continue
      transfer.status = 0
      if (client instanceof WebDavClient && WebDavClient.budgetExhausted(1)) {
        if (scope && i > 0) CloudSyncService.zipDownloadCursor.set(scope, i)
        if (i === 0 || afterMirror) transfer.budgetPaused = true
        return false
      }
      const name: string = await CloudSyncService.itemZipName(keys[i])
      if (name.length === 0) return false
      const remote: string = CloudSyncService.remotePath(name)
      if (remote === hint) continue
      if (client instanceof HuaweiCloudClient && queue !== undefined && !await client.isMaterialized(remote)) {
        queue.push(remote)
        // A placeholder is the current version, even if its bytes are not here yet.
        if (i + 1 < keys.length && await client.head(remote) === null) continue
        return false
      }
      transfer.legacyOwner = i > 0 ? scope : ''
      if (await CloudSyncService.downloadArchiveTo(client, remote, local, transfer, '', 0, true)) {
        if (acceptCandidate && !await acceptCandidate()) {
          mismatch = true
          continue
        }
        if (!i && scope) await CloudSyncService.discardAliasDownloads(scope)
        if (scope) CloudSyncService.zipDownloadCursor.delete(scope)
        if (i > 0) transfer.headers['etag'] = '' // A legacy ETag cannot guard writes to the new address.
        return true
      }
      if (transfer.status !== 404) {
        if (scope && i > 0 && transfer.budgetPaused) CloudSyncService.zipDownloadCursor.set(scope, i)
        return false
      }
      // PROPFIND is a first-pass shortcut. Replaying a rejected split
      // hint on every window can consume the budget before the cursor.
      if (i === 0 && !resume && client instanceof WebDavClient && keys.length * 3 > WebDavClient.REQUEST_BUDGET &&
        !WebDavClient.budgetExhausted(2)) {
        hint = await CloudSyncService.listedLegacyZip(client, keys)
        if (hint && !WebDavClient.budgetExhausted(1)) {
          transfer.status = 0
          transfer.legacyOwner = scope
          if (await CloudSyncService.downloadArchiveTo(client, hint, local, transfer, '', 0, true)) {
            if (acceptCandidate && !await acceptCandidate()) {
              mismatch = true
              continue
            }
            CloudSyncService.zipDownloadCursor.delete(scope)
            transfer.headers['etag'] = ''
            return true
          }
          if (transfer.status !== 404) return false
        }
      }
    }
    if (scope) CloudSyncService.zipDownloadCursor.delete(scope)
    if (mismatch) transfer.status = 0
    return false
  }

  // A partial PROPFIND can suggest a different paper using the same legacy
  // key. Only an identity mismatch permits continuing to another candidate.
  private static async fetchItemZip(context: common.UIAbilityContext, client: CloudStorageClient,
    item: LiteratureItem, itemKey: string, local: string, transfer: WebDavResponse,
    queue?: Array<string>, mirrorDigest: string = '', requiredPdf: string = ''): Promise<LibraryTransferResult | null> {
    const proof: string[] = []
    const original = await LibraryTransferService.pendingPreservedPdfDigest?.(item.id, proof) ?? ''
    if (original) {
      if (requiredPdf && requiredPdf !== original) {
        transfer.status = 412
        return null
      }
      const path = CloudSyncService.remotePath(await CloudSyncService.preservedName(itemKey, original, proof[0]))
      if (!await CloudSyncService.downloadArchiveTo(client, path, local, transfer, '', 0, true)) {
        // Unlike a document with no PDF, the manifest promises this package.
        // A missing copy must remain visible and eligible for the next pass.
        if (transfer.status === 404 || !transfer.status) {
          if (queue && client instanceof HuaweiCloudClient) queue.push(path)
          transfer.status = 503
        }
        return null
      }
      transfer.headers['etag'] = ''
      return LibraryTransferService.importPreservedPdfArchive(local, context, item, itemKey, original)
    }
    let imported: LibraryTransferResult | null = null
    const acceptCandidate = async (): Promise<boolean> => {
      const result: LibraryTransferResult =
        await LibraryTransferService.importLibraryFile(local, context, false, itemKey, item,
          false, undefined, undefined, undefined, undefined, '', requiredPdf)
      if (!result.success && result.zipIdentityMismatch) return false
      imported = result
      return true
    }
    if (!await CloudSyncService.downloadItemZip(client, item, itemKey, local, transfer, queue, acceptCandidate, !!mirrorDigest)) {
      if (queue === undefined && transfer.budgetPaused) {
        CloudSyncService.zipRetry.set(CloudSyncService.dbRemotePath(itemKey), mirrorDigest)
      }
      return null
    }
    return imported ?? await LibraryTransferService.importLibraryFile(local, context, false, itemKey, item,
      false, undefined, undefined, undefined, undefined, '', requiredPdf)
  }

  /**
   * ZIP CHANNEL — download: for every item that has no local PDF, fetch its
   * zip (single GET / one materialized file) and import it through the
   * standard package pipeline; the PDF lands in internal attachment storage
   * and the item becomes complete. Skips items whose zip has not materialized
   * yet — the daemon delivers progressively, later passes pick them up.
   */
  static async downloadItemZips(context: common.UIAbilityContext,
    client: CloudStorageClient, maxItems: number,
    onProgress: (done: number, total: number, title: string) => void = (_d: number,
      _t: number, _title: string): void => {}, onlyId: number = 0, selected?: number[],
    received?: Set<number>): Promise<number> {
    // Items whose zip was confirmed missing (HTTP 404) are blacklisted for
    // 24h like the pdf sweep does — without this, a library of PDF-less
    // entries costs 2 requests per item per pass and starves the WebDAV
    // request budget before the zips that DO exist get their turn.
    const probeCutoff: number = Date.now() - 24 * 60 * 60 * 1000
    const absentPrefix: string = CloudSyncService.dbRemotePath('absent|zip|')
    const items: Array<LiteratureItem> = onlyId > 0 ? await CloudSyncService.retryCandidate(onlyId) :
      selected ? await CloudSyncService.activeCandidates(selected.slice(0, maxItems)) :
        await DBHelper.queryLiteratureItemsWithoutPdf(maxItems, probeCutoff, absentPrefix, CloudSyncService.itemIdentityKey, true)
    if (selected && !items.length) return 0
    const total: number = items.length
    let imported: number = 0
    let failure: string = ''
    const workDir: string = context.cacheDir + '/citeora-zipdl'
    await CloudSyncService.ensureDirectory(workDir)
    // Zips the local cloud view currently cannot serve: the daemon dehydrates
    // local copies to reclaim space, and entries flap to ENOENT while it
    // reconciles. These are REQUESTED for download (batch CloudFileCache) at
    // the end of the pass instead of being silently skipped — skipping made
    // every pass idle while the full zip set sat in the cloud one stat away.
    const queuedDownloads: Array<string> = []
    let awaitingDownload = false
    let checked: number = 0
    CloudSyncService.phase('pdfDownload', 0, total)
    for (let i: number = 0; i < items.length; i++) {
      const item: LiteratureItem = items[i]
      onProgress(i, total, item.title)
      if (CloudSyncService.requestBudgetExhausted(client)) break
      CloudSyncService.phase('pdfDownload', i, total, item.title)
      checked = i + 1
      const itemKey: string = await CloudSyncService.identityKeyFor(item)
      if (itemKey.length === 0) continue
      const tmpZip: string = workDir + '/item-' + Date.now().toString() + '.zip'
      const transfer: WebDavResponse = new WebDavResponse()
      const beforeQueue = queuedDownloads.length
      // A cached older package must not satisfy a newer promised version.
      let required = ''
      if (selected) {
        const pending = await DBHelper.pendingPdfVersions(item.id)
        for (const version of pending) {
          if (version.cloudTarget && version.cloudTarget !== PreferencesUtil.cloudTargetPrefix()) continue
          if (version.cloud && version.digest && /^[a-f0-9]{64}$/.test(version.digest)) {
            required = version.digest
            if (!version.supplement) break
          }
        }
      }
      const result: LibraryTransferResult | null = await CloudSyncService.fetchItemZip(
        context, client, item, itemKey, tmpZip, transfer, queuedDownloads, '', required)
      if (result === null) {
        // A later legacy address may have satisfied an earlier missing path.
        // Only flag a queue if a document actually remained unresolved.
        if (queuedDownloads.length > beforeQueue) awaitingDownload = true
        // Confirmed 404: no zip has been uploaded for this item yet. Blacklist
        // it for 24h (WebDAV only — a Huawei "absence" is usually daemon
        // flakiness and its local probe is free).
        if (!selected && transfer.status === 404 &&
          PreferencesUtil.getCloudProvider() !== 'huawei') {
          const key: string = absentPrefix + item.id.toString()
          await DBHelper.upsertCloudSyncObject(key, item.id, itemKey, '', '', key, '', 0, 'absent')
        } else if (transfer.status !== 404 && (transfer.status > 0 || !(client instanceof HuaweiCloudClient))) {
          CloudSyncService.fileIssue(item.id, item.title, 0, transfer.status, !!transfer.budgetPaused, true)
          failure = I18nUtil.getString(context, $r('app.string.cloud_zip_upload_pending').id) +
            (transfer.status > 0 ? ' (HTTP ' + transfer.status.toString() + ')' : '')
        }
        try {
          await fs.unlink(tmpZip)
        } catch (_e) {
        }
        continue
      }
      try {
        await fs.unlink(tmpZip)
      } catch (_e) {
      }
      if (!result.success) {
        CloudSyncService.fileIssue(item.id, item.title, 0, 0, false, true)
        failure = result.message || I18nUtil.getString(context, $r('app.string.cloud_zip_upload_pending').id)
        continue
      }
      if (result.attachments > 0 || (required && result.pdfAttachmentReferences > 0)) received?.add(item.id)
      if (result.attachments > 0) {
        imported++
        CloudSyncService.notifyPulledPdfs(result.attachments)
        const tag: string = transfer.headers['etag'] ?? ''
        // A Huawei GET can read our own unconfirmed local staging file
        // even after a crash lost the pending DB row. Only the upload
        // reconciliation path may issue a Huawei publication receipt.
        if (!(client instanceof HuaweiCloudClient) && WebDavClient.isStrongEtag(tag) &&
          result.pdfAttachmentReferences > 0) {
          const files: Array<Attachment> = await DBHelper.queryAttachmentsByItemId(item.id)
          if (files.length === result.pdfAttachmentReferences) {
            const path: string = CloudSyncService.dbRemotePath(await CloudSyncService.itemZipName(itemKey))
            await DBHelper.upsertCloudSyncObject(path, item.id, itemKey, '', '', path,
              CloudSyncService.attachmentManifest(files, context), item.dateModified, 'synced', tag)
          }
        }
        hilog.info(DOMAIN, TAG,
          `item zip imported: ${item.title.substring(0, 40)}`)
      }
    }
    CloudSyncService.phase('pdfDownload', checked, total)
    if (queuedDownloads.length > 0 && client instanceof HuaweiCloudClient) {
      const requested: number = await CloudSyncService.queueCloudFileDownloads(
        context, client, queuedDownloads)
      const report = CloudSyncService.activeTask
      if (awaitingDownload && requested > 0 && report?.provider === 'huawei') {
        report.downloadRequests += requested
      }
      hilog.info(DOMAIN, TAG,
        `item zip batch download requested: ${requested.toString()} of ` +
        `${queuedDownloads.length.toString()}`)
    }
    if (failure.length > 0) throw new Error(failure)
    return imported
  }

  private static async activeCandidates(ids: number[]): Promise<LiteratureItem[]> {
    const items: LiteratureItem[] = []
    for (const id of new Set<number>(ids)) {
      if (!Number.isSafeInteger(id) || id <= 0) continue
      const item = await DBHelper.queryActiveLiteratureItemById(id)
      if (item && !item.deletedAt && item.id === id) items.push(item)
    }
    return items
  }

  private static async retryCandidate(id: number): Promise<LiteratureItem[]> {
    const item = await DBHelper.queryActiveLiteratureItemById(id)
    if (!item || item.deletedAt > 0) throw new Error('PDF owner is no longer available')
    return [item]
  }

  /** A targeted action owns the transfer lock but never acknowledges
   * unrelated events or moves the watermark for the entire library.
   * An omitted issue means retry just the pending packages in this report. */
  static async retryAttachment(context: common.UIAbilityContext, previous: CloudTaskSnapshot,
    issue?: CloudFileIssue): Promise<void> {
    if (CloudSyncService.syncInProgress || !previous.ended ||
      previous.target !== PreferencesUtil.cloudTargetPrefix() || previous.conflicts.length ||
      AppStorage.get<CloudTaskSnapshot>('cloudTaskSnapshot')?.started !== previous.started) return
    const queue: CloudFileIssue[] = issue ? previous.files.filter((row: CloudFileIssue): boolean =>
      row.itemId === issue.itemId && row.download === issue.download) : previous.files
    if (!queue.length) return
    CloudSyncService.syncInProgress = true
    const result: CloudSyncResult = new CloudSyncResult()
    try {
      CloudSyncService.beginTask('attachment', queue)
      const task: CloudTaskSnapshot | null = CloudSyncService.activeTask
      if (!task) return
      CloudSyncService.copyReceipt(task, previous)
      const client = CloudSyncService.clientFromConfig()
      await CloudSyncService.syncProviderTransport()
      for (const file of queue) {
        if (previous.target !== PreferencesUtil.cloudTargetPrefix()) throw new Error('Cloud target changed')
        if (CloudSyncService.requestBudgetExhausted(client)) break
        task.retryIndex++
        const before = task.pdfConfirmed
        task.files = task.files.filter((row: CloudFileIssue): boolean =>
          row.itemId !== file.itemId || row.download !== file.download)
        task.pdfChecked -= file.count
        try {
          if (file.download) {
            if (!await CloudSyncService.downloadItemZips(context, client, 1, undefined, file.itemId)) {
              throw new Error('PDF not available')
            }
          } else {
            await CloudSyncService.uploadItemZips(context, client, 0, file.itemId)
          }
          result.changed = true
        } catch (_error) {
          const current = task.files.find((row: CloudFileIssue): boolean =>
            row.itemId === file.itemId && row.download === file.download)
          if (!current && before === task.pdfConfirmed) {
            CloudSyncService.fileIssue(file.itemId, file.name, file.count, 0, false, file.download)
          }
          if (current?.status === 409 || current?.status === 503 || current?.status === 401 || current?.waiting) break
        }
        // A device-wide stop (heat, power, network, space) affects the rest
        // of this batch too. Untouched files remain available for retry.
        if (task.packageFailure && (task.packageFailure.error > 0 ||
          task.packageFailure.state === cloudSync.SyncState.STOPPED)) break
      }
      if (previous.target !== PreferencesUtil.cloudTargetPrefix()) throw new Error('Cloud target changed')
      result.deferred = task.files.length > 0 || task.publication !== 'confirmed'
      result.success = !result.deferred
      result.message = task.files.length > 0 ? I18nUtil.getString(context, $r('app.string.cloud_zip_upload_pending').id) :
        (PreferencesUtil.isAppLanguageZh() ? '附件已核验。完整同步后才更新上次同步时间。' :
          'Files verified. Only a full sync updates your last sync time.')
    } catch (error) {
      result.message = (error as Error).message
    } finally {
      const task: CloudTaskSnapshot | null = CloudSyncService.activeTask
      if (task) task.failedAttachment = task.files[0]?.name ?? ''
      try {
        await CloudSyncService.removeItemZipStagingDirs(context)
        await CloudSyncService.removeTreeSafe(context.cacheDir + '/citeora-zipdl')
      } finally {
        CloudSyncService.finishTask(result)
        CloudSyncService.syncInProgress = false
      }
    }
  }

  /** Hidden content-addressed PDF used by cross-device on-demand fetch. */
  private static pdfPathFor(attachmentKey: string): string {
    return CloudSyncService.OBJECTS_DIR + '/pdf/' +
      attachmentKey.replace(/[^0-9A-Za-z._-]/g, '') + '.pdf'
  }

  /**
   * Keep the visible tree reasonably compact while deriving its folder from
   * the cross-device content identity. The complete SHA-256 remains in
   * metadata.json and is used for all equality decisions.
   */
  private static visibleAttachmentFolder(sha256: string,
    legacyId: string, itemId: number): string {
    if (sha256.length >= 16) return sha256.substring(0, 16)
    if (legacyId.length > 0) return legacyId
    return 'attachment-' + itemId.toString()
  }

  // Metadata belongs to a literature item, even if another item has
  // exactly the same PDF. Keep the existing hash folder's owner and
  // assign other owners stable siblings independent of local row order.
  private static mirrorCollisions(plans: MirrorItemPlan[], index: MirrorFolderIndex): Map<string, MirrorItemPlan[]> {
    const groups: Map<string, MirrorItemPlan[]> = new Map<string, MirrorItemPlan[]>()
    for (const path of Array.from(index.tracked)) {
      const base: string = path.replace(/-[a-f0-9]{16}\/metadata\.json$/, '/metadata.json')
      if (base !== path) {
        const siblings: string[] = index.siblings.get(base) ?? []
        siblings.push(path)
        index.siblings.set(base, siblings)
      } else {
        const folder: string = path.substring(0, path.lastIndexOf('/') + 1)
        if (!/-[a-f0-9]{16}\/$/.test(folder)) continue
        const files: string[] = index.companions.get(folder) ?? []
        files.push(path)
        index.companions.set(folder, files)
      }
    }
    for (const plan of plans) {
      const path: string = CloudSyncService.dbRemotePath(plan.files[1].remote)
      const group: MirrorItemPlan[] = groups.get(path) ?? []
      group.push(plan)
      groups.set(path, group)
    }
    for (const path of Array.from(groups.keys())) {
      const members: MirrorItemPlan[] | undefined = groups.get(path)
      if (members?.length === 1 && index.tracked.has(path) && !index.siblings.has(path)) {
        members[0].recheckFolder = true
        groups.delete(path)
      }
    }
    return groups
  }

  // Match the single-record limit of LibraryTransferService. A public
  // descriptor can be larger than every item on this device.
  private static readonly MIRROR_JSONL_MAX_CHARS: number = 16 * 1024 * 1024

  // Both the original folder and a historical sibling can require
  // revision-bound range reads. Never infer absence from a refused GET.
  private static async mirrorFolderDescriptor(client: CloudStorageClient, remote: string,
    scan: MirrorScan, preceding?: MirrorScan): Promise<MirrorRevision | null> {
    if (CloudSyncService.requestBudgetExhausted(client)) throw new Error(CloudSyncService.MIRROR_PAUSED)
    const wire: string = CloudSyncService.remotePath(remote)
    const current: WebDavResponse | null = await client.getText(wire)
    CloudSyncService.checkMirrorBackoff(current)
    if (!current || current.status === 404) return null
    if (current.ok) {
      const read: MirrorRevision = {
        path: CloudSyncService.dbRemotePath(remote),
        etag: current.headers['etag'] ?? '',
        digest: await Sha256Compat.hashString(current.bodyText),
        suffix: await CloudSyncService.mirrorMetadataSuffix(current.bodyText)
      }
      read.portableDigest = await CloudSyncService.portableDigest(current.bodyText, read)
      return read
    }
    if (current.status !== 409 || !(client instanceof WebDavClient)) {
      throw new Error('Cannot verify cloud mirror folder: HTTP ' + current.status.toString())
    }
    const tag: string | null = await CloudSyncService.mirrorHead(client, remote)
    if (!tag || !WebDavClient.isStrongEtag(tag)) throw new Error('Unverified mirror descriptor')
    const path: string = CloudSyncService.dbRemotePath(remote)
    const cached: MirrorRevision | undefined = scan.descriptors.get(path) ?? preceding?.descriptors.get(path)
    const revision: MirrorRevision = cached?.etag === tag ? cached :
      await CloudSyncService.readMirrorRevision(client, wire, tag, 0, true, true,
        CloudSyncService.MIRROR_JSONL_MAX_CHARS)
    revision.path = path
    scan.descriptors.set(path, revision)
    return revision
  }

  private static async matchesMirrorFolder(metadata: MirrorFile, revision: MirrorRevision,
    retain: boolean = true): Promise<boolean> {
    if (revision.suffix !== await CloudSyncService.mirrorMetadataSuffix(metadata.text) &&
      (!revision.portableDigest || revision.portableDigest !== await CloudSyncService.portableDigest(metadata.text))) {
      return false
    }
    if (retain) metadata.recovered = revision
    return true
  }

  // A historical public key may point to a different, no-longer-local
  // article. Distinct origins only let us leave that path untouched.
  // Unknown, malformed or locally aliased ownership remains a conflict.
  private static async foreignPublicMirror(plan: MirrorItemPlan, revision: MirrorRevision): Promise<boolean> {
    const origin: string = revision.origin ?? ''
    if (!revision.portableDigest || revision.pdfDigest !== plan.files[0].sha256 ||
      !DBHelper.validItemOrigin(origin)) return false
    const local: MirrorRevision = { etag: '', digest: '' }
    if (!CloudSyncService.portableMirrorDescriptor(plan.files[1].text, local) ||
      !DBHelper.validItemOrigin(local.origin ?? '') || local.origin?.toLowerCase() === origin.toLowerCase()) return false
    // Historical aliases can use any UUID capitalization. An ambiguous
    // alias is not proof that the owner belongs to another device.
    const owner: number = await DBHelper.itemBySyncOrigin(origin, true)
    return owner >= 0 && owner !== plan.files[0].itemId
  }

  // An incomplete folder is a repair candidate only after ruling out
  // a complete copy of this revision. Preflight still verifies PDF bytes.
  private static async completeMirrorFolder(client: CloudStorageClient, plan: MirrorItemPlan,
    folder: string, scan: MirrorScan, preceding?: MirrorScan): Promise<boolean> {
    const root: string = plan.segments.slice(0, -1).join('/') + '/' + folder + '/'
    const pdf: string = plan.files[0].remote
    const name: string = pdf.substring(pdf.lastIndexOf('/') + 1)
    const revision: MirrorRevision | null = await CloudSyncService.mirrorFolderDescriptor(client,
      root + 'metadata.json', scan, preceding)
    if (!revision) return false
    if (!await CloudSyncService.matchesMirrorFolder(plan.files[1], revision)) {
      // Repairing a fragment must not conceal an edit at the other
      // address, even when its PDF is temporarily missing.
      if (client instanceof WebDavClient && plan.files[0].itemKey.startsWith('meta2:') &&
        plan.item.title?.trim() && !await CloudSyncService.foreignPublicMirror(plan, revision)) {
        throw new Error('Cloud mirror metadata changed')
      }
      return false
    }
    return await CloudSyncService.mirrorHead(client, root + name) !== null
  }

  // A descriptor proves ownership but not the integrity of its PDF.
  // Preflight can reuse this read only at the same path and revision.
  private static async verifyMirrorPdf(client: WebDavClient, pdf: MirrorFile, tag: string,
    scan: MirrorScan, preceding?: MirrorScan): Promise<void> {
    if (!WebDavClient.isStrongEtag(tag)) throw new Error('Unverified cloud mirror PDF')
    const path: string = CloudSyncService.dbRemotePath(pdf.remote)
    const cached: MirrorRevision | undefined = scan.descriptors.get(path) ?? preceding?.descriptors.get(path)
    const read: MirrorRevision = cached?.etag === tag ? cached :
      await CloudSyncService.readMirrorRevision(client, CloudSyncService.remotePath(pdf.remote), tag)
    read.path = path
    scan.descriptors.set(path, read)
    if (read.digest !== pdf.sha256) throw new Error('Cloud mirror file changed')
    pdf.recovered = read
  }

  // An unavailable validator permits a separately verified sibling.
  // Two different strong tags prove a concurrent change and must stop
  // this attempt, even if a healthy alternate pair is already present.
  private static async verifyMirrorDescriptor(client: WebDavClient, remote: string,
    revision: MirrorRevision): Promise<boolean> {
    let tag: string | null
    try {
      tag = await CloudSyncService.mirrorHead(client, remote)
    } catch (error) {
      if ((error as Error).message === CloudSyncService.MIRROR_PAUSED) throw new Error(CloudSyncService.MIRROR_PAUSED)
      tag = null
    }
    // Weak validators cannot authorize a write, but a change in their
    // opaque values still invalidates the descriptor we just inspected.
    const before: string = revision.etag.replace(/^W\//, '')
    const after: string = (tag ?? '').replace(/^W\//, '')
    if (WebDavClient.isStrongEtag(before) && WebDavClient.isStrongEtag(after) && before !== after) {
      throw new Error(CloudSyncService.MIRROR_DESCRIPTOR_CHANGED)
    }
    if (tag && WebDavClient.isStrongEtag(tag) && WebDavClient.isStrongEtag(revision.etag)) return true
    // A weak or absent tag can survive a byte change. Recheck the
    // observed descriptor before falling back to an independent copy.
    if (CloudSyncService.requestBudgetExhausted(client)) throw new Error(CloudSyncService.MIRROR_PAUSED)
    const latest: WebDavResponse | null = await client.getText(CloudSyncService.remotePath(remote))
    CloudSyncService.checkMirrorBackoff(latest)
    // The first GET established a possible owner. Failure to repeat
    // that observation is not evidence that the first body is current.
    if (!latest?.ok || await Sha256Compat.hashString(latest.bodyText) !== revision.digest) {
      throw new Error(CloudSyncService.MIRROR_DESCRIPTOR_CHANGED)
    }
    return false
  }

  // An unrelated public address does not tell us who owns the neutral
  // directory. Keep an existing fragment there for pair preflight. Only
  // move aside for a verified different origin; edits remain conflicts.
  private static async mirrorBaseState(client: CloudStorageClient, plan: MirrorItemPlan,
    scan: MirrorScan, preceding?: MirrorScan, publicFolder: string = ''): Promise<string> {
    const metadata: MirrorFile = plan.files[1]
    const pdf: MirrorFile = plan.files[0]
    let ownerConflict: boolean = false
    try {
      const revision: MirrorRevision | null = await CloudSyncService.mirrorFolderDescriptor(client,
        metadata.remote, scan, preceding)
      if (revision && !await CloudSyncService.matchesMirrorFolder(metadata, revision)) {
        if (await CloudSyncService.foreignPublicMirror(plan, revision)) return 'foreign'
        // A valid but non-foreign origin can be an edited local article
        // or one of its aliases. A healthy public copy cannot dismiss it.
        ownerConflict = !!revision.origin
        throw new Error('Cloud mirror metadata changed')
      }
      if (revision && publicFolder && client instanceof WebDavClient &&
        !await CloudSyncService.verifyMirrorDescriptor(client, metadata.remote, revision)) {
        throw new Error('Unverified cloud mirror descriptor')
      }
      if (revision) metadata.neutralDigest = revision.portableDigest
      const tag: string | null = await CloudSyncService.mirrorHead(client, pdf.remote)
      if (!revision || tag === null) return revision || tag !== null ? 'fragment' : 'empty'
      // The neutral address can win over an existing public copy only
      // after checking the bytes. Retain the digest for this exact path
      // and strong tag so preflight and later windows need not reread it.
      if (publicFolder && client instanceof WebDavClient) {
        await CloudSyncService.verifyMirrorPdf(client, pdf, tag, scan, preceding)
      }
      return 'complete'
    } catch (error) {
      // An inaccessible or unrelated base cannot authorize a write to a
      // fragment. Reuse only a matching, complete public pair; normal
      // preflight will also verify its PDF before accepting either file.
      const message: string = (error as Error).message
      if (!publicFolder || ownerConflict || message === CloudSyncService.MIRROR_PAUSED ||
        message === CloudSyncService.MIRROR_DESCRIPTOR_CHANGED) throw new Error(message)
      if (await CloudSyncService.completeMirrorFolder(client, plan, publicFolder, scan, preceding)) return 'public'
      throw new Error(message)
    }
  }

  // Older peers hashed the original UUID spelling into the folder name.
  // Read all common spellings, keeping the local spelling first for new
  // writes. Never change citation text or the case of non-UUID fields.
  private static mirrorBoundOrigin(bound: string): string {
    const start: number = bound.lastIndexOf('"origin:')
    if (start < 0 || !bound.endsWith('"]')) return ''
    const origin: string = bound.substring(start + 8, bound.length - 2)
    return DBHelper.validItemOrigin(origin) ? origin : ''
  }

  // Learning of a collision changes only the address of a citation.
  // Keep the receipt on a public/scoped transition, but never reuse a
  // different citation or a different origin of the same citation.
  private static mirrorReceiptKeyMatches(recorded: string, bound: string, item: LiteratureItem): boolean {
    if (recorded === LibraryTransferService.publicItemIdentity(item) || recorded === bound) return true
    const old: string = CloudSyncService.mirrorBoundOrigin(recorded)
    const current: string = CloudSyncService.mirrorBoundOrigin(bound)
    return !!old && old.toLowerCase() === current.toLowerCase() &&
      recorded.substring(0, recorded.length - old.length - 2) === bound.substring(0, bound.length - current.length - 2)
  }

  private static async mirrorScopedSuffixes(bound: string): Promise<string[]> {
    const keys: Set<string> = new Set<string>([bound])
    const origin: string = CloudSyncService.mirrorBoundOrigin(bound)
    if (origin) {
      const prefix: string = bound.substring(0, bound.length - origin.length - 2)
      keys.add(prefix + origin.toLowerCase() + '"]')
      keys.add(prefix + origin.toUpperCase() + '"]')
    }
    const result: string[] = []
    for (const key of Array.from(keys)) result.push((await Sha256Compat.hashString(key)).substring(0, 16))
    return result
  }

  // A mixed-case UUID cannot be inferred from its hash. A listed
  // sibling can supply the spelling, never permission to overwrite it.
  // Share each lookup across group members and resumed request windows.
  private static async listedMirrorSuffix(client: WebDavClient, plan: MirrorItemPlan, bound: string, category: string,
    prefix: string, names: Set<string>, candidates: string[], scan: MirrorScan,
    preceding?: MirrorScan): Promise<string> {
    const origin: string = CloudSyncService.mirrorBoundOrigin(bound)
    if (!origin) return ''
    const sameOrigin: string[] = []
    for (const folder of Array.from(names)) {
      if (!folder.startsWith(prefix)) continue
      const suffix: string = folder.substring(prefix.length)
      if (!/^[a-f0-9]{16}$/.test(suffix) || candidates.includes(suffix)) continue
      const path: string = category + '/' + folder + '/metadata.json'
      let hint: string | undefined = scan.originHints.get(path) ?? preceding?.originHints.get(path)
      if (hint === undefined) {
        try {
          const revision: MirrorRevision | null = await CloudSyncService.mirrorFolderDescriptor(client,
            path, scan, preceding)
          hint = revision?.origin ?? ''
        } catch (error) {
          if ((error as Error).message === CloudSyncService.MIRROR_PAUSED) throw new Error(CloudSyncService.MIRROR_PAUSED)
          hint = ''
        }
      }
      scan.originHints.set(path, hint)
      if (!DBHelper.validItemOrigin(hint) || hint.toLowerCase() !== origin.toLowerCase()) continue
      const key: string = bound.substring(0, bound.length - origin.length - 2) + hint + '"]'
      if ((await Sha256Compat.hashString(key)).substring(0, 16) === suffix) return suffix
      sameOrigin.push(folder)
    }
    // A peer may have normalized the descriptor's UUID spelling without
    // renaming the folder. Never recreate or repair an unproven address.
    // A complete, matching pair still passes the ordinary PDF preflight.
    if (sameOrigin.length > 0) {
      if (sameOrigin.length !== 1 ||
        !await CloudSyncService.completeMirrorFolder(client, plan, sameOrigin[0], scan, preceding)) {
        throw new Error('Unverified cloud mirror address')
      }
      plan.existingPairOnly = true
      return sameOrigin[0].substring(prefix.length)
    }
    return ''
  }

  private static async mirrorCategoryNames(client: CloudStorageClient, category: string,
    index: MirrorFolderIndex): Promise<Set<string> | null> {
    const folders: Map<string, Set<string> | null> = index.categories
    if (index.unsupported.has(category)) return null
    if (!folders.has(category)) {
      let listing: WebDavListResult | undefined = undefined
      try {
        listing = await client.listCollection(CloudSyncService.remotePath(category))
      } catch (_unsupported) {
      }
      if (listing) CloudSyncService.checkMirrorListing(listing)
      if (listing?.status === 405 || listing?.status === 501) index.unsupported.add(category)
      if ((listing?.ok && !listing.partial) || listing?.status === 404) {
        const names: Set<string> = new Set<string>()
        if (listing.ok) {
          for (const entry of listing.entries) names.add(entry.name)
        }
        folders.set(category, names)
      } else folders.set(category, null)
    }
    return folders.get(category) ?? null
  }

  // A fresh device may have no collision or receipts left locally, while
  // the surviving article still lives in a suffixed folder. Share one
  // directory lookup per category, with a direct probe on unsupported DAV.
  private static async mirrorSiblingSuffix(client: CloudStorageClient, plan: MirrorItemPlan,
    suffix: string, index: MirrorFolderIndex, repeated: boolean, canUseBase: boolean,
    group: MirrorItemPlan[], scan: MirrorScan, preceding?: MirrorScan): Promise<string> {
    const category: string = plan.segments.slice(0, -1).join('/')
    const baseFolder: string = plan.segments[plan.segments.length - 1]
    const prefix: string = baseFolder + '-'
    const pdf: MirrorFile = plan.files[0]
    const name: string = pdf.remote.substring(pdf.remote.lastIndexOf('/') + 1)
    let candidates: string[] = [suffix]
    // A peer may not have learned of a past citation collision. Consider
    // the same origin's public and scoped keys; neither alone authorizes
    // replacing a descriptor. The pair preflight still verifies content.
    let publicSuffix: string = ''
    let bound: string = ''
    if (!repeated && pdf.itemKey.startsWith('meta2:') && plan.item.title?.trim()) {
      const base: string = LibraryTransferService.publicItemIdentity(plan.item)
      bound = base === pdf.itemKey ? await LibraryTransferService.boundArtifactAddress(plan.item) : pdf.itemKey
      if (bound && bound !== base) {
        publicSuffix = base === pdf.itemKey ? suffix : (await Sha256Compat.hashString(base)).substring(0, 16)
        candidates = await CloudSyncService.mirrorScopedSuffixes(bound)
        candidates.push(publicSuffix)
      }
    }
    const foreign: Set<string> = new Set<string>()
    const exact: string[] = []
    const renamed: string[] = []
    const replacements: string[] = []
    const scoped: boolean = !!publicSuffix && client instanceof WebDavClient &&
      !!CloudSyncService.mirrorBoundOrigin(bound)
    for (const candidate of candidates) {
      const root: string = category + '/' + prefix + candidate + '/'
      const path: string = CloudSyncService.dbRemotePath(root + 'metadata.json')
      if (index.tracked.has(path)) {
        const row: CloudSyncObjectRecord | null =
          await DBHelper.queryZipReceipt(path) ?? await DBHelper.queryZipReceipt(path, true)
        const owner: number = row?.itemId ?? CloudSyncService.unrecordedMirrorWrites.get(path)?.itemId ?? 0
        if (owner === pdf.itemId) {
          if (!scoped) {
            plan.recheckFolder = candidates.length > 1
            return candidate
          }
          if (row?.attachmentId !== pdf.attachmentId) replacements.push(candidate)
          else if (index.tracked.has(CloudSyncService.dbRemotePath(root + name))) exact.push(candidate)
          else renamed.push(candidate)
          continue
        }
        if (candidate !== suffix && owner) foreign.add(candidate)
      }
      if (candidate === suffix && index.tracked.has(CloudSyncService.dbRemotePath(root + name))) {
        if (!scoped) {
          plan.recheckFolder = candidates.length > 1
          return candidate
        }
        replacements.push(candidate)
      }
    }
    if (!canUseBase && candidates.length === 1) return suffix
    if (scoped) {
      // The exact receipt can outlive the spelling from which a mixed
      // UUID suffix was originally derived, including on a HEAD-only DAV.
      const base: string = CloudSyncService.dbRemotePath(plan.files[1].remote)
      for (const path of index.siblings.get(base) ?? []) {
        const suffixAt: number = path.lastIndexOf('/') - 16
        const old: string = path.substring(suffixAt, suffixAt + 16)
        if (candidates.includes(old)) continue
        const row: CloudSyncObjectRecord | null =
          await DBHelper.queryZipReceipt(path) ?? await DBHelper.queryZipReceipt(path, true)
        if (!row || row.itemId !== pdf.itemId ||
          !CloudSyncService.mirrorReceiptKeyMatches(row.itemKey ?? '', bound, plan.item)) continue
        const folder: string = path.substring(0, path.lastIndexOf('/') + 1)
        if (row.attachmentId !== pdf.attachmentId) {
          // A same-byte replacement can change both ID and filename.
          // A pending receipt is an address hint only. The pair still
          // passes remote ownership checks before either file changes.
          let found: boolean = false
          for (const companion of index.companions.get(folder) ?? []) {
            const prior: CloudSyncObjectRecord | null =
              await DBHelper.queryZipReceipt(companion) ?? await DBHelper.queryZipReceipt(companion, true)
            if (prior && prior.itemId === row.itemId && prior.attachmentId === row.attachmentId &&
              prior.sha256 === pdf.sha256 && prior.itemKey === row.itemKey) {
              found = true
              break
            }
          }
          if (found) replacements.push(old)
        } else if (index.tracked.has(folder + name)) {
          exact.push(old)
        } else {
          renamed.push(old)
        }
      }
      // A paused cleanup can leave receipts for both sides of a move.
      // Resolve all spellings before considering a replaced attachment.
      // Reverting a local rename can match a vanished folder exactly.
      // Keep other known spellings even on a server without listings.
      const preferred: string[] = exact.sort().concat(renamed.sort(), replacements.sort())
      if (preferred.length) {
        plan.recheckFolder = true
        if (preferred.length === 1) return preferred[0]
        let partial: string = ''
        let orphan: string = ''
        for (const candidate of preferred) {
          const root: string = category + '/' + prefix + candidate + '/'
          // Resume a long series of stale addresses across request windows.
          // A chosen address still needs fresh preflight before any write.
          const probe: string = 'alias:' + root + name
          let previous: string | undefined = scan.partialChoices.get(probe)
          if (previous === undefined) {
            const descriptor: boolean = await CloudSyncService.mirrorHead(client, root + 'metadata.json') !== null
            const present: boolean = await CloudSyncService.mirrorHead(client, root + name) !== null
            if (descriptor && present) return candidate
            previous = descriptor ? 'descriptor' : present ? 'pdf' : ''
            scan.partialChoices.set(probe, previous)
          }
          if (!partial && previous === 'descriptor') partial = candidate
          if (!orphan && previous === 'pdf') orphan = candidate
        }
        return partial || orphan || preferred[0]
      }
    }
    const names: Set<string> | null = await CloudSyncService.mirrorCategoryNames(client, category, index)
    if (publicSuffix && names && client instanceof WebDavClient) {
      const known: string | undefined = candidates.find((key: string): boolean =>
        key !== publicSuffix && names.has(prefix + key))
      const root: string = category + '/' + prefix + known + '/'
      // A standard-case fragment is not evidence that the full pair
      // was never moved to an older, mixed-case UUID address.
      if (!known || (Array.from(names).some((folder: string): boolean =>
        folder.startsWith(prefix) && !candidates.includes(folder.substring(prefix.length))) &&
        (await CloudSyncService.mirrorHead(client, root + 'metadata.json') === null ||
        await CloudSyncService.mirrorHead(client, root + name) === null))) {
        const listed: string = await CloudSyncService.listedMirrorSuffix(client, plan, bound, category, prefix,
          names, candidates, scan, preceding)
        if (listed) candidates.unshift(listed)
      }
    }
    for (const candidate of candidates) {
      const folder: string = prefix + candidate
      if (foreign.has(candidate) || (names && !names.has(folder))) continue
      const isPublic: boolean = candidate === publicSuffix
      const checkBase: boolean = canUseBase && (!names || names.has(baseFolder))
      // A complete, matching neutral pair needs no access to a peer's
      // public descriptor. A fragment needs proof before repairing it.
      const baseState: string = isPublic && checkBase ?
        await CloudSyncService.mirrorBaseState(client, plan, scan, preceding, folder) : ''
      if (baseState === 'complete') return ''
      if (baseState === 'public') return candidate
      const root: string = category + '/' + folder + '/'
      const hasDescriptor: boolean = await CloudSyncService.mirrorHead(client, root + 'metadata.json') !== null
      // A partial upload can have only the PDF. Rejoin it only at the
      // exact current or origin-specific address after digest verification.
      if (!hasDescriptor && await CloudSyncService.mirrorHead(client, root + name) === null) continue
      const others: string[] = candidates.filter((other: string): boolean =>
        other !== candidate && !foreign.has(other) && (!names || names.has(prefix + other)))
      if ((checkBase || others.length > 0) &&
        (!hasDescriptor || await CloudSyncService.mirrorHead(client, root + name) === null)) {
        if (checkBase && !baseState) {
          if (others.includes(publicSuffix)) {
            const state: string = await CloudSyncService.mirrorBaseState(client, plan, scan, preceding, prefix + publicSuffix)
            if (state === 'complete') return ''
            if (state === 'public') return publicSuffix
          } else if (await CloudSyncService.completeMirrorFolder(client, plan, baseFolder, scan, preceding)) {
            return ''
          }
        }
        for (const other of others) {
          if (await CloudSyncService.completeMirrorFolder(client, plan, prefix + other, scan, preceding)) return other
        }
      }
      if (!hasDescriptor && isPublic && candidate !== suffix) {
        if (baseState === 'fragment') return ''
        throw new Error('Unverified public mirror owner')
      }
      if (hasDescriptor && isPublic && candidates.length > 1) {
        // Several origin-specific owners can point to the same historical
        // public key. Reserve it for the one matching its descriptor.
        const revision: MirrorRevision | null = await CloudSyncService.mirrorFolderDescriptor(client,
          root + 'metadata.json', scan, preceding)
        if (!revision) throw new Error('Missing public mirror descriptor')
        if (!await CloudSyncService.matchesMirrorFolder(plan.files[1], revision)) {
          for (const other of group) {
            if (other !== plan && await CloudSyncService.matchesMirrorFolder(other.files[1], revision, false)) {
              return canUseBase ? '' : candidates[0]
            }
          }
          if (await CloudSyncService.foreignPublicMirror(plan, revision)) {
            return baseState === 'fragment' ? '' : candidates[0]
          }
          throw new Error('Unverified public mirror owner')
        }
      }
      return candidate
    }
    if (canUseBase && candidates.length > 1 && (!names || names.has(baseFolder)) && client instanceof WebDavClient) {
      if (await CloudSyncService.mirrorBaseState(client, plan, scan, preceding) === 'foreign') return candidates[0]
    }
    return canUseBase ? '' : suffix
  }

  private static setMirrorFolder(plan: MirrorItemPlan, folder: string): void {
    plan.segments[plan.segments.length - 1] = folder
    if (plan.assignedFolders && plan.assignedIndex !== undefined) plan.assignedFolders[plan.assignedIndex] = folder
    for (const file of plan.files) {
      file.remote = plan.segments.join('/') + file.remote.substring(file.remote.lastIndexOf('/'))
      if (file.recovered?.path !== CloudSyncService.dbRemotePath(file.remote)) file.recovered = undefined
      file.objectKey = file.remote
    }
  }

  private static async mirrorPairKey(plan: MirrorItemPlan): Promise<string> {
    const pdf: MirrorFile = plan.files[0]
    const suffix: string = plan.descriptorSuffix ?? await CloudSyncService.mirrorMetadataSuffix(plan.files[1].text)
    return JSON.stringify([pdf.remote, pdf.itemId.toString(), pdf.itemKey, pdf.attachmentId,
      pdf.revision.toString(), pdf.sha256, suffix])
  }

  // A public receipt authenticates that pair only. A peer can later
  // publish an edited copy in the neutral folder, even without its PDF.
  private static async checkNeutralMirrorEdit(client: WebDavClient, plan: MirrorItemPlan, remote: string,
    origin: string, scan: MirrorScan, preceding?: MirrorScan): Promise<void> {
    let revision: MirrorRevision | null
    try {
      revision = await CloudSyncService.mirrorFolderDescriptor(client, remote, scan, preceding)
    } catch (error) {
      if ((error as Error).message === CloudSyncService.MIRROR_PAUSED) throw new Error(CloudSyncService.MIRROR_PAUSED)
      // An unreadable neutral descriptor cannot displace a public pair.
      // Its own PDF and descriptor still have to pass preflight below.
      return
    }
    if (!revision?.origin || !DBHelper.validItemOrigin(revision.origin)) return
    await CloudSyncService.verifyMirrorDescriptor(client, remote, revision)
    const metadata: MirrorFile = plan.files[1]
    if (await CloudSyncService.matchesMirrorFolder(metadata, revision, false)) {
      metadata.neutralDigest = revision.portableDigest
      return
    }
    if (origin.toLowerCase() !== revision.origin.toLowerCase()) {
      const owner: number = await DBHelper.itemBySyncOrigin(revision.origin, true)
      if (owner >= 0 && owner !== plan.files[0].itemId) return
    }
    // The neutral copy can either stay at its baseline or catch up
    // with the last published revision while we make another local edit.
    const key: string = CloudSyncService.dbRemotePath(metadata.remote)
    const saved: CloudSyncObjectRecord | null =
      await DBHelper.queryZipReceipt(key) ?? await DBHelper.queryZipReceipt(key, true)
    if (saved && saved.itemId === metadata.itemId && revision.portableDigest) {
      const baseline: string = CloudSyncService.mirrorNeutralDigest(saved.sha256)
      if (baseline === revision.portableDigest ||
        saved.sha256.split(':')[0] === revision.digest || (!!revision.suffix && saved.sha256.endsWith(revision.suffix))) {
        metadata.neutralDigest = revision.portableDigest
        return
      }
      // UUID spelling and device-local row IDs can differ. Require
      // exact published bytes and tag before comparing portable content.
      const published: MirrorRevision | null = await CloudSyncService.mirrorFolderDescriptor(client,
        metadata.remote, scan, preceding)
      if (published && published.etag === saved.etag && WebDavClient.isStrongEtag(published.etag) &&
        published.digest === saved.sha256.split(':')[0] && published.portableDigest === revision.portableDigest) {
        metadata.neutralDigest = revision.portableDigest
        metadata.recovered = published
        return
      }
    }
    throw new Error('Cloud mirror metadata changed')
  }

  // A move by a second device can leave the recorded folder empty
  // after assignment but before the first write. Rejoin a matching
  // sibling before publishing anything at the previous address.
  private static async recheckMirrorAddress(client: CloudStorageClient, plan: MirrorItemPlan,
    index: MirrorFolderIndex, scan: MirrorScan, preceding?: MirrorScan): Promise<void> {
    const pdf: MirrorFile = plan.files[0]
    const metadata: MirrorFile = plan.files[1]
    const folder: string = plan.segments[plan.segments.length - 1]
    if (!pdf.itemKey.startsWith('meta2:') || !plan.item.title?.trim()) return
    const key: string = LibraryTransferService.publicItemIdentity(plan.item)
    const bound: string = key === pdf.itemKey ? await LibraryTransferService.boundArtifactAddress(plan.item) : pdf.itemKey
    if (!bound || bound === key) return
    const base: string = pdf.sha256.substring(0, 16)
    const prefix: string = base + '-'
    const scoped: string[] = (await CloudSyncService.mirrorScopedSuffixes(bound)).map((suffix: string): string =>
      prefix + suffix)
    const shared: string = prefix + (await Sha256Compat.hashString(key)).substring(0, 16)
    if (folder !== base && folder !== shared && !scoped.includes(folder)) {
      // An attachment-specific collision folder is not an origin alias.
      const repeated: string = JSON.stringify([pdf.itemKey, pdf.attachmentId])
      if (folder === prefix + (await Sha256Compat.hashString(repeated)).substring(0, 16)) return
    }
    const here: string | null = await CloudSyncService.mirrorHead(client, metadata.remote)
    const category: string = plan.segments.slice(0, -1).join('/')
    const origin: string = CloudSyncService.mirrorBoundOrigin(bound)
    if (here !== null && await CloudSyncService.mirrorHead(client, pdf.remote) !== null) {
      if (folder === shared && client instanceof WebDavClient && origin && !plan.assignedFolders?.includes(base)) {
        await CloudSyncService.checkNeutralMirrorEdit(client, plan, category + '/' + base + '/metadata.json',
          origin, scan, preceding)
      }
      return
    }
    // Prefer a complete matching pair. A partial descriptor can be
    // repaired if no complete copy survives. Never take the directory
    // assigned to a different local member of this collision group.
    const name: string = pdf.remote.substring(pdf.remote.lastIndexOf('/') + 1)
    if (client instanceof WebDavClient && origin) {
      const names: Set<string> | null = await CloudSyncService.mirrorCategoryNames(client, category, index)
      if (names) {
        const known: string[] = scoped.concat([shared, folder]).map((path: string): string => path.substring(prefix.length))
        const listed: string = await CloudSyncService.listedMirrorSuffix(client, plan, bound, category, prefix,
          names, known, scan, preceding)
        if (listed) scoped.unshift(prefix + listed)
      }
    }
    let partial: string = ''
    let scopedPdf: string = ''
    let publicPdf: boolean = false
    for (const alternate of scoped.concat([shared, base])) {
      if (alternate === folder || plan.assignedFolders?.includes(alternate)) continue
      const root: string = category + '/' + alternate + '/'
      const remote: string = root + 'metadata.json'
      if (await CloudSyncService.mirrorHead(client, remote) === null) {
        if (alternate !== base && await CloudSyncService.mirrorHead(client, root + name) !== null) {
          if (alternate === shared) publicPdf = true
          else if (!scopedPdf) scopedPdf = alternate
        }
        continue
      }
      const revision: MirrorRevision | null = await CloudSyncService.mirrorFolderDescriptor(client, remote,
        scan, preceding)
      if (!revision) throw new Error('Missing mirror sibling descriptor')
      if (!await CloudSyncService.matchesMirrorFolder(metadata, revision)) {
        if (!scoped.includes(alternate) && await CloudSyncService.foreignPublicMirror(plan, revision)) continue
        throw new Error('Cloud mirror metadata changed')
      }
      if (await CloudSyncService.mirrorHead(client, root + name) !== null) {
        CloudSyncService.setMirrorFolder(plan, alternate)
        return
      }
      if (!partial) partial = alternate
    }
    // A public PDF alone cannot establish its owner. An origin-specific
    // PDF still needs the normal preflight digest verification.
    if (here !== null) return
    if (partial || scopedPdf) {
      CloudSyncService.setMirrorFolder(plan, partial || scopedPdf)
    } else if (publicPdf && await CloudSyncService.mirrorHead(client, pdf.remote) === null) {
      throw new Error('Unverified public mirror owner')
    }
  }

  // A group can contain a failed base pair and valid siblings. Remember
  // the selected directories within this scan, not permission to write.
  // Each pair still passes its receipt, preflight and final checks.
  private static async resolveMirrorFolders(client: CloudStorageClient, path: string,
    group: MirrorItemPlan[], index: MirrorFolderIndex, scan: MirrorScan, preceding?: MirrorScan): Promise<void> {
    // Even a single untracked item can spend the remainder of a window
    // checking historical addresses on a server without PROPFIND.
    if (!(client instanceof WebDavClient)) {
      await CloudSyncService.assignMirrorFolders(client, path, group, index, scan, preceding)
      return
    }
    const members: Map<string, MirrorItemPlan> = new Map<string, MirrorItemPlan>()
    for (const candidate of group) {
      const pdf: MirrorFile = candidate.files[0]
      candidate.descriptorSuffix = await CloudSyncService.mirrorMetadataSuffix(candidate.files[1].text)
      const identity: string = JSON.stringify([pdf.remote, pdf.itemId.toString(), pdf.itemKey,
        pdf.attachmentId, pdf.revision.toString(), pdf.sha256, candidate.descriptorSuffix])
      members.set(identity, candidate)
    }
    if (members.size !== group.length) throw new Error('Duplicate mirror group member')
    const keys: string[] = Array.from(members.keys()).sort()
    const signature: string = JSON.stringify(keys)
    const prior: string[] | undefined = preceding?.assignments.get(signature)
    if (!prior) {
      // One very large group may itself need several windows on servers
      // without directory listings. Resume only this exact local group.
      scan.partialGroup = signature
      scan.partialChoices = preceding?.partialGroup === signature ?
        preceding.partialChoices : new Map<string, string>()
      await CloudSyncService.assignMirrorFolders(client, path, group, index, scan, preceding)
      scan.partialGroup = ''
      scan.partialChoices.clear()
    }
    const selected: string[] = []
    for (let i: number = 0; i < keys.length; i++) {
      const plan: MirrorItemPlan | undefined = members.get(keys[i])
      if (!plan) throw new Error('Missing mirror group member')
      plan.assignmentKey = signature
      if (prior && preceding?.restrictedMembers.has(keys[i])) plan.existingPairOnly = true
      if (plan.existingPairOnly) scan.restrictedMembers.add(keys[i])
      if (prior && !prior[i]) plan.folderConflict = true
      if (prior && prior[i]) {
        CloudSyncService.setMirrorFolder(plan, prior[i])
        plan.recheckFolder = true
        const key: string = CloudSyncService.dbRemotePath(plan.files[1].remote)
        const revision: MirrorRevision | undefined = preceding?.descriptors.get(key)
        if (revision) {
          plan.files[1].recovered = revision
          scan.descriptors.set(key, revision)
        }
      }
      plan.assignedFolders = selected
      plan.assignedIndex = i
      selected.push(plan.folderConflict ? '' : plan.segments[plan.segments.length - 1])
    }
    scan.assignments.set(signature, selected)
  }

  private static async assignMirrorFolders(client: CloudStorageClient, path: string,
    group: MirrorItemPlan[], index: MirrorFolderIndex, scan: MirrorScan,
    preceding?: MirrorScan): Promise<void> {
    let owner: CloudSyncObjectRecord | null =
      await DBHelper.queryZipReceipt(path) ?? await DBHelper.queryZipReceipt(path, true)
    let ownerId: number = owner?.itemId ?? CloudSyncService.unrecordedMirrorWrites.get(path)?.itemId ?? 0
    // A previous cleanup can have removed only metadata.json. Never
    // reassign its remaining PDF to a sibling while retirement is pending.
    if (!ownerId) {
      for (const candidate of group) {
        const key: string = CloudSyncService.dbRemotePath(candidate.files[0].remote)
        owner = await DBHelper.queryZipReceipt(key) ?? await DBHelper.queryZipReceipt(key, true)
        ownerId = owner?.itemId ?? CloudSyncService.unrecordedMirrorWrites.get(key)?.itemId ?? 0
        if (ownerId) break
      }
    }
    const sorted: MirrorItemPlan[] = group.slice().sort((a: MirrorItemPlan, b: MirrorItemPlan): number => {
      const left: string = a.files[0].itemKey + '/' + a.files[0].remote + '/' + a.files[0].attachmentId
      const right: string = b.files[0].itemKey + '/' + b.files[0].remote + '/' + b.files[0].attachmentId
      return left < right ? -1 : left > right ? 1 : 0
    })
    let original: MirrorItemPlan | undefined = ownerId ?
      sorted.find((p: MirrorItemPlan): boolean => p.files[0].itemId === ownerId &&
        p.files[0].attachmentId === owner?.attachmentId) ??
      sorted.find((p: MirrorItemPlan): boolean => p.files[0].itemId === ownerId) : sorted[0]
    // Once all survivors have scoped receipts, probing the retired base
    // again in each request window can starve the rest of a large library.
    // Each scoped file is still subject to the normal ownership checks.
    const suffixes: Map<MirrorItemPlan, string> = new Map<MirrorItemPlan, string>()
    let allScoped: boolean = !ownerId
    for (const plan of sorted) {
      if (ownerId && plan === original) continue
      const pdf: MirrorFile = plan.files[0]
      const repeated: boolean = sorted.some((p: MirrorItemPlan): boolean =>
        p !== plan && p.files[0].itemKey === pdf.itemKey)
      const key: string = repeated ? JSON.stringify([pdf.itemKey, pdf.attachmentId]) : pdf.itemKey
      const suffix: string = (await Sha256Compat.hashString(key)).substring(0, 16)
      suffixes.set(plan, suffix)
      if (!index.tracked.has(path.replace(/\/metadata\.json$/, '-' + suffix + '/metadata.json'))) allScoped = false
    }
    if (allScoped) original = undefined
    // A reinstall or a second device can lack receipts. Use only a
    // matching descriptor to recover a previous assignment. The normal
    // target checks still revalidate ownership before any write.
    let recoverSibling: boolean = !ownerId
    if (!ownerId && !allScoped && group.length > 1) {
      let revision: MirrorRevision | null = null
      let unavailable: boolean = false
      try {
        revision = await CloudSyncService.mirrorFolderDescriptor(client, group[0].files[1].remote, scan, preceding)
      } catch (error) {
        if (!(client instanceof WebDavClient) || (error as Error).message === CloudSyncService.MIRROR_PAUSED) {
          throw new Error((error as Error).message)
        }
        unavailable = true
      }
      if (revision || unavailable) {
        recoverSibling = false
        original = undefined
        if (revision) {
          for (const plan of sorted) {
            if (await CloudSyncService.matchesMirrorFolder(plan.files[1], revision)) {
              original = plan
              plan.files[1].neutralDigest = revision.portableDigest
              // A matching descriptor alone cannot elect a damaged PDF
              // over a complete, verified public copy.
              const pdf: MirrorFile = plan.files[0]
              if (client instanceof WebDavClient && pdf.itemKey.startsWith('meta2:') && plan.item.title?.trim()) {
                try {
                  const tag: string | null = await CloudSyncService.mirrorHead(client, pdf.remote)
                  const valid: boolean = await CloudSyncService.verifyMirrorDescriptor(client, plan.files[1].remote, revision)
                  if (tag === null || !valid) recoverSibling = true
                  else await CloudSyncService.verifyMirrorPdf(client, pdf, tag, scan, preceding)
                } catch (error) {
                  const message: string = (error as Error).message
                  if (message === CloudSyncService.MIRROR_PAUSED ||
                    message === CloudSyncService.MIRROR_DESCRIPTOR_CHANGED) throw new Error(message)
                  recoverSibling = true
                }
              }
              break
            }
          }
        }
        // A verified external owner keeps its base. No local group
        // member may be an alias or an edited copy of that owner.
        if (!original) {
          for (const plan of sorted) {
            if (client instanceof WebDavClient && !revision?.origin) {
              // An unrelated DOI or unreadable neutral descriptor gives
              // no authority to create or repair a sibling. Independent
              // complete pairs can still be verified without a write.
              plan.existingPairOnly = true
            } else if (!revision || !(client instanceof WebDavClient) ||
              !await CloudSyncService.foreignPublicMirror(plan, revision)) {
              throw new Error('Cloud mirror metadata changed')
            }
          }
        }
      } else if (client instanceof WebDavClient && sorted.some((plan: MirrorItemPlan): boolean =>
        plan.files[0].itemKey.startsWith('meta2:') && !!plan.item.title?.trim())) {
        // A missing descriptor can leave the PDF of a later-sorting
        // member. Prefer its exact filename over incidental key order.
        // Cache only misses for this exact group across request windows.
        const segments: string[] = sorted[0].segments
        const names: Set<string> | null = await CloudSyncService.mirrorCategoryNames(client,
          segments.slice(0, -1).join('/'), index)
        if (!names || names.has(segments[segments.length - 1])) {
          for (const plan of sorted) {
            const pdf: string = plan.files[0].remote
            const probe: string = 'missing:' + pdf
            if (scan.partialChoices.has(probe)) continue
            if (await CloudSyncService.mirrorHead(client, pdf) !== null) {
              original = plan
              break
            }
            scan.partialChoices.set(probe, '')
          }
        }
      }
    }
    for (const plan of sorted) {
      if (plan === original && !recoverSibling) {
        // Even a matching untracked descriptor can be missing its PDF.
        // Check for a complete sibling before publishing a second copy.
        if (client instanceof WebDavClient) plan.recheckFolder = true
        continue
      }
      let suffix: string = suffixes.get(plan) ?? ''
      if (!suffix) throw new Error('Missing mirror folder suffix')
      // All group members can have historical scoped addresses. Only
      // the original may select the base, regardless of sorting order.
      if (plan === original || (plan.files[0].itemKey.startsWith('meta2:') && plan.item.title?.trim())) {
        const repeated: boolean = sorted.some((other: MirrorItemPlan): boolean =>
          other !== plan && other.files[0].itemKey === plan.files[0].itemKey)
        const slot: string = (plan === original ? 'base:' : 'sibling:') + suffix
        const choice: string | undefined = group.length > 1 ? scan.partialChoices.get(slot) : undefined
        if (choice !== undefined) plan.recheckFolder = true
        try {
          suffix = choice ?? await CloudSyncService.mirrorSiblingSuffix(client, plan, suffix, index, repeated,
            plan === original, group, scan, preceding)
        } catch (error) {
          if (!plan.existingPairOnly || (error as Error).message === CloudSyncService.MIRROR_PAUSED) {
            throw new Error((error as Error).message)
          }
          plan.folderConflict = true
          continue
        }
        if (group.length > 1) scan.partialChoices.set(slot, suffix)
        if (!suffix) continue
      }
      CloudSyncService.setMirrorFolder(plan, plan.segments[plan.segments.length - 1] + '-' + suffix)
    }
  }

  /**
   * Hidden per-item metadata index; visible folders also contain metadata.json.
   *
   * Identity keys may contain DOI separators such as ':' and '/'. They must not
   * be used as WebDAV path segments: Jianguoyun rejects those PUT paths with
   * HTTP 400. SHA-256 keeps the address stable across devices while producing
   * a fixed-length, WebDAV-safe file name.
   */
  private static async metaPathFor(identityKey: string): Promise<string> {
    const hex: string = /^sha256:[a-f0-9]{64}$/.test(identityKey) ?
      identityKey.substring(7) : await Sha256Compat.hashString(identityKey)
    return CloudSyncService.OBJECTS_DIR + '/meta/' + hex + '.json'
  }

  private static async readItemMetadata(client: CloudStorageClient, item: LiteratureItem,
    itemKey: string): Promise<WebDavResponse | null> {
    if (CloudSyncService.requestBudgetExhausted(client)) return new WebDavResponse()
    const remote: string = CloudSyncService.remotePath(await CloudSyncService.metaPathFor(itemKey))
    const response: WebDavResponse | null = await client.getText(remote)
    const scope: string = client instanceof WebDavClient ? CloudSyncService.dbRemotePath(itemKey) : ''
    const resume: number = CloudSyncService.metadataCursor.get(scope) ?? 1
    if (response !== null && response.status !== 404) {
      if (!response.ok || !item.id || !itemKey.startsWith('meta2:') ||
        await CloudSyncService.matchesRestoredMetadata(response.bodyText, itemKey, item)) {
        if (response.ok && scope) CloudSyncService.metadataCursor.delete(scope)
        return response
      }
    }
    // Always check the canonical metadata even when resuming a large ZIP.
    if (client instanceof WebDavClient && CloudSyncService.zipRetry.size > 0 &&
      CloudSyncService.zipRetry.delete(CloudSyncService.dbRemotePath(itemKey))) return response
    const keys: string[] = await CloudSyncService.artifactKeys(item, itemKey)
    if (keys.length === 1) return response
    for (let i: number = resume < keys.length ? resume : 1; i < keys.length; i++) {
      // An interrupted search cannot be cached as an absent item.
      if (CloudSyncService.requestBudgetExhausted(client)) {
        if (scope) CloudSyncService.metadataCursor.set(scope, i)
        return new WebDavResponse()
      }
      const legacy: WebDavResponse | null = await client.getText(
        CloudSyncService.remotePath(await CloudSyncService.metaPathFor(keys[i])))
      if (legacy === null || legacy.status === 404) continue
      if (!legacy.ok) return legacy
      if (await CloudSyncService.matchesRestoredMetadata(legacy.bodyText, itemKey, item)) {
        if (scope) CloudSyncService.metadataCursor.delete(scope)
        return legacy
      }
    }
    if (scope) CloudSyncService.metadataCursor.delete(scope)
    return null
  }

  private static async matchesRestoredMetadata(json: string, key: string, item: LiteratureItem): Promise<boolean> {
    if ((key.startsWith('meta2:') || key.startsWith('doi2:')) && item.id) return LibraryTransferService.matchesPriorMetadata(json, key, item)
    return LibraryTransferService.matchesItemMetadata(json, key)
  }

  /**
   * Upload per-article artifacts (meta json + content-addressed PDF) for an
   * item, used by the continuation on-demand fetch on other devices. Uploads
   * are gated on the sync DB, NOT on local file existence: on the lazy cloud
   * mount a restored local placeholder looks identical to an uploaded copy,
   * and trusting it is what left fresh installs without on-demand PDFs.
   */
  /**
   * Upload the per-item META artifact only (a few KB). The PDF itself lives
   * ONCE in the visible mirror tree — the old objects/pdf content-addressed
   * copy was removed: uploading every PDF twice doubled storage and the
   * delete/recreate loop between the mirror cleanup and the backfill kept
   * duplicating cloud revisions.
   */
  static async uploadItemArtifacts(item: LiteratureItem,
    context: common.UIAbilityContext): Promise<void> {
    const client: CloudStorageClient = CloudSyncService.clientFromConfig()
    const primaryAttachment: Attachment | null = await DBHelper.queryPrimaryAttachment(item.id)
    if (primaryAttachment === null) return
    const itemJson: string = await LibraryTransferService.buildSingleItemArchiveJson(
      item.id, context, primaryAttachment.id)
    if (itemJson.length === 0) {
      return
    }
    const pdfPath: string = StorageService.resolveAttachmentPath(primaryAttachment, context)
    try {
      if (pdfPath.length === 0 || !(await fs.access(pdfPath))) {
        // Without a local PDF there is nothing new to publish; the mirror
        // rebuild owns the PDF's presence in the tree.
        return
      }
    } catch (_e) {
      return
    }
    const attachmentSha256: string = await StorageService.sha256File(pdfPath)
    await CloudSyncService.ensureRemoteFolder(context,
      CloudSyncService.OBJECTS_DIR + '/meta')
    const itemKey: string = await CloudSyncService.identityKeyFor(item)
    const metaRemote: string = await CloudSyncService.metaPathFor(itemKey)
    const metaFullRemote: string = CloudSyncService.dbRemotePath(metaRemote)
    const metaRecorded: boolean = await DBHelper.isCloudSyncObjectCurrent(
      metaFullRemote, attachmentSha256, 0)
    if (!metaRecorded) {
      const putMeta: WebDavResponse = await client.putText(
        CloudSyncService.remotePath(metaRemote), itemJson)
      if (!putMeta.ok) {
        hilog.warn(DOMAIN, TAG, `item metadata upload failed ${metaRemote}: ${putMeta.status}`)
        throw new Error(CloudSyncService.httpErrorMessage(putMeta))
      }
    }
    // Record the meta location so later backfills skip re-uploads. The PDF's
    // mirror path is recorded by the mirror rebuild / visible scan.
    await DBHelper.upsertCloudSyncObject(metaFullRemote, item.id, itemKey,
      primaryAttachment.id, '', metaFullRemote, attachmentSha256, 0, 'synced')
  }

  /**
   * Create the remote folder (and its intermediate levels) when missing, so
   * users never have to do it manually in the WebDAV client. Confirm
   * an existing folder after an ambiguous MKCOL 405 response.
   * subPath targets nested working dirs (deltas/, pdf/, meta/...).
   * Successful checks are cached for the process lifetime — per-item artifact
   * uploads would otherwise probe the server once per item.
   */
  private static ensuredFolders: Record<string, boolean> = {}
  // Continue the upward search for an existing shared root before
  // descending to create its missing children, across request windows.
  private static rootProbeDepth: Map<string, number> = new Map<string, number>()
  static async ensureRemoteFolder(context: common.UIAbilityContext,
    subPath: string = '', mirror: boolean = false): Promise<void> {
    const segments: Array<string> = subPath.length > 0 ? subPath.split('/') : []
    await CloudSyncService.ensureFolderPath(context,
      CloudSyncService.clientFromConfig(), segments, false, mirror)
  }

  static deviceName(): string {
    try {
      const name: string = deviceInfo.marketName
      return name.length > 0 ? name : deviceInfo.productModel
    } catch (_e) {
      return 'HarmonyOS device'
    }
  }

  private static safeFileSegment(value: string): string {
    const safe: string = value.replace(/[^0-9A-Za-z._-]/g, '')
    return safe.length > 0 ? safe : 'device'
  }

  /** Jianguo Cloud returns HTTP 409 when the account's download bandwidth
   * quota is exhausted; surface that instead of a bare status code. */
  private static downloadLimitedMessage(): string {
    const context: common.UIAbilityContext | undefined =
      AppStorage.get<common.UIAbilityContext>('abilityContext') ?? undefined
    if (context) {
      return I18nUtil.getString(context, $r('app.string.cloud_err_download_limited').id)
    }
    return 'HTTP 409 (download bandwidth limited)'
  }

  static httpErrorMessage(response: WebDavResponse): string {
    if (response.status === 503) {
      const context: common.UIAbilityContext | undefined =
        AppStorage.get<common.UIAbilityContext>('abilityContext') ?? undefined
      if (context) {
        return I18nUtil.getString(context, $r('app.string.cloud_err_rate_limited').id)
      }
    }
    if (response.status === 409) {
      // Jianguoyun's edge throttles a device fingerprint with empty 409s for
      // a burst window — every verb (even MKCOL) fails, so surface that
      // instead of a bare status code.
      const context: common.UIAbilityContext | undefined =
        AppStorage.get<common.UIAbilityContext>('abilityContext') ?? undefined
      if (context) {
        return I18nUtil.getString(context, $r('app.string.cloud_err_throttled').id)
      }
    }
    if (response.status === 401) {
      CloudSyncService.markConnected(false)
      const context: common.UIAbilityContext | undefined =
        AppStorage.get<common.UIAbilityContext>('abilityContext') ?? undefined
      if (context) {
        const messageKey: number = PreferencesUtil.getCloudProvider() === 'huawei' ?
          $r('app.string.cloud_err_unauthorized_huawei').id :
          $r('app.string.cloud_err_unauthorized').id
        return I18nUtil.getString(context, messageKey)
      }
    }
    return 'HTTP ' + response.status.toString() +
      (response.errorMessage.length > 0 ? ' ' + response.errorMessage : '')
  }

  static remoteFolderMissingMessage(): string {
    const context: common.UIAbilityContext | undefined =
      AppStorage.get<common.UIAbilityContext>('abilityContext') ?? undefined
    if (!context) {
      return 'HTTP 409'
    }
    return I18nUtil.getString(context, $r('app.string.cloud_err_folder_missing').id) +
      ' (' + PreferencesUtil.getCloudRemoteDir() + ')'
  }

  
  private static async ensureDirectory(path: string): Promise<void> {
    try {
      if (!(await fs.access(path))) {
        await fs.mkdir(path, true)
      }
    } catch (_e) {
      try {
        await fs.mkdir(path, true)
      } catch (_ignored) {
      }
    }
  }

  private static async readAllBytes(path: string): Promise<ArrayBuffer> {
    try {
      const stat: fs.Stat = await fs.stat(path)
      const buffer: ArrayBuffer = new ArrayBuffer(stat.size)
      const file: fs.File = await fs.open(path, fs.OpenMode.READ_ONLY)
      try {
        let offset: number = 0
        while (offset < stat.size) {
          const size: number = Math.min(stat.size - offset, 1024 * 1024)
          const block: ArrayBuffer = size === stat.size ? buffer : new ArrayBuffer(size)
          const read: number = await fs.read(file.fd, block)
          if (typeof read !== 'number') {
            // Some stream adapters fill the destination without returning a
            // count. Only a matching independent full digest proves completion.
            if (block !== buffer || await CloudSyncService.byteDigest(path) !==
              await CloudSyncService.bufferDigest(buffer)) throw new Error('Unverified archive read')
            break
          }
          if (!Number.isInteger(read) || read <= 0 || read > size) throw new Error('Incomplete archive read')
          if (block !== buffer) new Uint8Array(buffer, offset, read).set(new Uint8Array(block, 0, read))
          offset += read
        }
        const after: fs.Stat = await fs.stat(path)
        if (stat.size !== after.size || stat.ino !== after.ino || stat.ctime !== after.ctime ||
          stat.mtime !== after.mtime || stat.mtimeNs !== after.mtimeNs || stat.ctimeNs !== after.ctimeNs) {
          throw new Error('Archive changed during read')
        }
      } finally {
        try {
          await fs.close(file)
        } catch (_closeError) {
        }
      }
      return buffer
    } catch (e) {
      throw e as Error
    }
  }


  private static readonly PART_SIZE: number = 32 * 1024 * 1024


  private static async putLarge(client: CloudStorageClient,
    remoteFile: string, data: ArrayBuffer): Promise<WebDavResponse> {
    const out: WebDavResponse = new WebDavResponse()
    if (data.byteLength <= CloudSyncService.PART_SIZE) {
      const single: WebDavResponse = await client.putBuffer(remoteFile, data)
      out.ok = single.ok
      out.status = single.status
      return out
    }
    const partCount: number = Math.ceil(data.byteLength / CloudSyncService.PART_SIZE)
    for (let i: number = 0; i < partCount; i++) {
      const partFile: string = remoteFile + '.p' + i.toString()
      const probe: WebDavResponse | null = await client.head(partFile)
      if (probe !== null && probe.ok) continue
      const start: number = i * CloudSyncService.PART_SIZE
      const end: number = Math.min(data.byteLength, start + CloudSyncService.PART_SIZE)
      const part: WebDavResponse = await client.putBuffer(partFile, data.slice(start, end))
      if (!part.ok) {
        out.ok = false
        out.status = part.status
        out.errorMessage = `part ${i} upload failed: HTTP ${part.status}`
        hilog.warn(DOMAIN, TAG, out.errorMessage)
        return out
      }
    }
    const index: string = JSON.stringify({ parts: partCount, size: data.byteLength })
    const putIndex: WebDavResponse = await client.putText(remoteFile + '.idx', index)
    out.ok = putIndex.ok
    out.status = putIndex.status
    return out
  }


  private static async bufferDigest(body: ArrayBuffer): Promise<string> {
    const hasher: AsyncHasher = Sha256Compat.createHasher()
    const block: number = 512 * 1024
    let nextYield: number = Date.now() + 10
    for (let offset: number = 0; offset < body.byteLength; offset += block) {
      await hasher.update(new Uint8Array(body, offset, Math.min(block, body.byteLength - offset)))
      if (Date.now() >= nextYield) {
        await new Promise<void>((resolve: () => void) => setTimeout(resolve, 0))
        nextYield = Date.now() + 10
      }
    }
    return await hasher.digestHex()
  }

  private static pauseDownload(client: CloudStorageClient, transfer: WebDavResponse,
    reserve: number = 0): boolean {
    if (!(client instanceof WebDavClient) || !WebDavClient.budgetExhausted(reserve)) return false
    // Neither a negative lookup nor a reason to retry using Range.
    transfer.status = 0
    transfer.budgetPaused = true
    return true
  }

  private static async getLarge(client: CloudStorageClient,
    remoteFile: string, localPath: string, transfer: WebDavResponse, plainMissing: boolean = false,
    resumeKey: string = '', archiveRequests: number = 0, itemDownload: boolean = false): Promise<boolean> {
    // Current clients publish a single object. Old index files can remain
    // after migration, and must never override a nonempty canonical file.
    transfer.budgetPaused = false
    if (CloudSyncService.pauseDownload(client, transfer)) return false
    const response: WebDavResponse | null = plainMissing ? null : await client.getBuffer(remoteFile)
    const interrupted: boolean = response !== null && response.status === 200 && response.body.byteLength === 0
    const checkIndex: boolean = response === null || response.status === 404 || interrupted
    if (checkIndex && CloudSyncService.pauseDownload(client, transfer)) return false
    const idxResponse: WebDavResponse | null = checkIndex ? await client.getText(remoteFile + '.idx') : null
    if (client instanceof WebDavClient && (response?.status === 429 || idxResponse?.status === 429)) {
      transfer.status = 429
      transfer.budgetPaused = true
      return false
    }
    // Small item ZIPs can reuse an earlier complete digest sweep. Larger
    // transfers resume from a separately verified private cache file.
    if (client instanceof WebDavClient && CloudSyncService.splitDownloads.size > 0) {
      const key: string = CloudSyncService.dbRemotePath(remoteFile)
      const partial: SplitDownload | undefined = CloudSyncService.splitDownloads.get(key)
      // An unavailable index is not evidence that the remote version
      // changed. Preserve the verified prefix and retry the same cursor.
      if (partial && idxResponse && !idxResponse.ok && idxResponse.status !== 404) {
        throw new Error('HTTP ' + idxResponse.status.toString())
      }
      // A refused whole-object GET may yet succeed via Range. Retain the
      // partial until the replacement has actually been obtained.
      if (partial && checkIndex && (!idxResponse?.ok || partial.index !== idxResponse.bodyText ||
        partial.tag !== (idxResponse.headers['etag'] ?? ''))) {
        await CloudSyncService.discardSplitDownload(key)
        throw new Error('Cloud archive index changed during synchronization')
      }
    }
    const previous: WebDavResponse | undefined = CloudSyncService.pendingZipReads.get(resumeKey)
    if (resumeKey && checkIndex && (!idxResponse || idxResponse.ok || idxResponse.status === 404)) {
      CloudSyncService.pendingZipReads.delete(resumeKey)
    }
    if (idxResponse !== null && idxResponse.ok) {
      let partCount: number = 0
      let expectedSize: number = 0
      let received: number = 0
      try {
        const obj: Record<string, Object> =
          JSON.parse(idxResponse.bodyText) as Record<string, Object>
        partCount = Number(obj['parts'] ?? 0)
        expectedSize = Number(obj['size'] ?? 0)
      } catch (_parseError) {
        partCount = 0
      }
      if (Number.isSafeInteger(partCount) && partCount > 0 &&
        Number.isSafeInteger(expectedSize) && expectedSize >= 0) {
        // Even a resumed ZIP needs a listing, canonical HEAD, index,
        // at least one part and the final index check in a fresh window.
        if (resumeKey && client instanceof WebDavClient &&
          archiveRequests + (transfer.legacyOwner ? 7 : 5) > WebDavClient.REQUEST_BUDGET) {
          throw new Error(CloudSyncService.UNVERIFIED_SPLIT)
        }
        // A miss, a listing or a public ZIP can consume enough of every
        // window to prevent even a nominally small alias from starting.
        // Persist both scans for item downloads, including the first probe.
        if (client instanceof WebDavClient && (itemDownload || CloudSyncService.needsSplitWindows(partCount) ||
          (CloudSyncService.splitDownloads.size > 0 &&
            CloudSyncService.splitDownloads.has(CloudSyncService.dbRemotePath(remoteFile))) ||
          (resumeKey && partCount + archiveRequests + (transfer.legacyOwner ? 6 : 4) >= WebDavClient.REQUEST_BUDGET))) {
          if (interrupted && response) transfer.headers['etag'] = response.headers['etag'] ?? ''
          return await CloudSyncService.resumeSplitDownload(client, remoteFile, localPath, transfer,
            idxResponse, partCount, expectedSize, itemDownload)
        }
        const resume: boolean = !!previous && previous.legacyIndexText === idxResponse.bodyText &&
          previous.legacyIndexTag === (idxResponse.headers['etag'] ?? '') &&
          previous.legacyPartDigests.length === partCount
        if (CloudSyncService.pauseDownload(client, transfer, resumeKey ? partCount : partCount * 2)) {
          if (resume && previous) CloudSyncService.pendingZipReads.set(resumeKey, previous)
          return false
        }
        let file: fs.File | undefined = undefined
        transfer.legacyPartDigests = []
        try {
          file = await fs.open(localPath,
            fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC)
          for (let i: number = 0; i < partCount; i++) {
            if (CloudSyncService.pauseDownload(client, transfer)) return false
            const partResponse: WebDavResponse | null =
              await client.getBuffer(remoteFile + '.p' + i.toString())
            if (partResponse === null || partResponse.status !== 200 || partResponse.body.byteLength === 0) {
              transfer.status = partResponse === null || partResponse.ok || partResponse.status === 404 ?
                412 : partResponse.status
              if (resume && previous && (transfer.status === 503 || transfer.status === 409 || transfer.status === 429)) {
                CloudSyncService.pendingZipReads.set(resumeKey, previous)
              }
              hilog.warn(DOMAIN, TAG, `part ${i} download failed`)
              return false
            }
            const digest: string = await CloudSyncService.bufferDigest(partResponse.body)
            if (resume && previous && previous.legacyPartDigests[i] !== digest) {
              throw new Error('Cloud archive part changed during synchronization')
            }
            transfer.legacyPartDigests.push(digest)
            const written: number = await fs.write(file.fd, partResponse.body)
            if (written !== partResponse.body.byteLength) throw new Error('Incomplete split archive write')
            received += written
          }
        } catch (e) {
          throw e as Error
        } finally {
          if (file !== undefined) {
            try {
              await fs.close(file)
            } catch (_closeError) {
            }
          }
        }
        if (expectedSize > 0 && expectedSize !== received) throw new Error('Incomplete split archive')
        transfer.legacyIndexText = idxResponse.bodyText
        transfer.legacyIndexTag = idxResponse.headers['etag'] ?? ''
        // A zero-byte upload still owns its destination. Only the validator
        // obtained with those empty bytes may authorize its replacement.
        if (interrupted && response !== null) transfer.headers['etag'] = response.headers['etag'] ?? ''
        try {
          if (resume) {
            await CloudSyncService.checkSplitIndex(client, remoteFile, transfer)
          } else {
            if (resumeKey && CloudSyncService.pauseDownload(client, transfer, partCount)) {
              CloudSyncService.pendingZipReads.set(resumeKey, transfer)
              return false
            }
            if (!await CloudSyncService.verifyLegacyIndex(client, remoteFile, transfer)) return false
          }
        } catch (verificationError) {
          const reason: string = (verificationError as Error).message
          if (resumeKey && (reason === 'HTTP 409' || reason === 'HTTP 503' || reason === 'HTTP 429')) {
            CloudSyncService.pendingZipReads.set(resumeKey, transfer)
          }
          throw verificationError as Error
        }
        return true
      }
    }
    if (interrupted && idxResponse !== null && idxResponse.status !== 404) {
      throw new Error('Cannot verify split backup after interrupted upload')
    }
    if (response === null || !response.ok) {
      transfer.status = response === null ? 404 : response.status
      // A plain-object miss does not prove an absent split package. An
      // unreadable/malformed index must remain retryable (never cache a 404).
      if (transfer.status === 404 && idxResponse !== null && idxResponse.status !== 404) {
        transfer.status = idxResponse.ok ? 412 : idxResponse.status
      }
      if (transfer.status === 404) return false
      hilog.warn(DOMAIN, TAG, `getLarge ${remoteFile} failed: status=` +
        (response === null ? '404' : response.status.toString()) +
        (response !== null ? ' body=' + response.bodyText.substring(0, 200) : ''))
      return false
    }
    if (response.status !== 200) {
      transfer.status = response.status
      return false
    }
    let file: fs.File | undefined = undefined
    try {
      file = await fs.open(localPath, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC)
      if (response.body.byteLength > 0 && await fs.write(file.fd, response.body) !== response.body.byteLength) {
        throw new Error('Incomplete archive write')
      }
    } catch (writeError) {
      throw writeError as Error
    } finally {
      await CloudSyncService.closeArchiveOutput(file)
    }
    // Completing a GET is not sufficient. Retire the partial only after
    // all replacement bytes have been written and the file has closed.
    transfer.headers['etag'] = response.headers['etag'] ?? ''
    if (client instanceof WebDavClient && CloudSyncService.splitDownloads.size > 0) {
      await CloudSyncService.discardSplitDownload(CloudSyncService.dbRemotePath(remoteFile))
    }
    if (resumeKey) CloudSyncService.pendingZipReads.delete(resumeKey)
    return true
  }

  private static async closeArchiveOutput(file?: fs.File): Promise<void> {
    if (!file) return
    try {
      await fs.close(file)
    } catch (closeError) {
      throw new Error('Cannot close downloaded archive: ' + (closeError as Error).message)
    }
  }

  private static needsSplitWindows(count: number): boolean {
    // HEAD, index, both complete scans, final index and conditional PUT.
    return count * 2 + 4 > WebDavClient.REQUEST_BUDGET
  }

  private static async discardAliasDownloads(owner: string): Promise<void> {
    if (!owner) return
    for (const key of Array.from(CloudSyncService.splitDownloads.keys())) {
      if (CloudSyncService.splitDownloads.get(key)?.owner === owner) {
        await CloudSyncService.discardSplitDownload(key)
      }
    }
    CloudSyncService.pendingZipReads.forEach((source: WebDavResponse, key: string): void => {
      if (source.legacyOwner === owner) CloudSyncService.pendingZipReads.delete(key)
    })
  }

  private static async discardSplitDownload(key: string): Promise<void> {
    const partial: SplitDownload | undefined = CloudSyncService.splitDownloads.get(key)
    CloudSyncService.splitDownloads.delete(key)
    if (partial) {
      try {
        await fs.unlink(partial.path)
      } catch (_gone) {
        // The system can evict private cache files between sync rounds.
      }
    }
  }

  private static splitWindowPaused(client: WebDavClient, transfer: WebDavResponse,
    reads: number, reserve: number, limit: number = Math.floor(WebDavClient.REQUEST_BUDGET / 2)): boolean {
    // Leave room for smaller items. The outer sync rotates the starting
    // item when the rest of the library consumes the remaining requests.
    if (reads < limit) {
      return CloudSyncService.pauseDownload(client, transfer, reserve)
    }
    transfer.status = 0
    transfer.budgetPaused = true
    return true
  }

  private static async resumeSplitDownload(client: WebDavClient, remote: string, localPath: string,
    transfer: WebDavResponse, index: WebDavResponse, count: number, expectedSize: number,
    itemDownload: boolean): Promise<boolean> {
    const key: string = CloudSyncService.dbRemotePath(remote)
    let partial: SplitDownload | undefined = CloudSyncService.splitDownloads.get(key)
    if (!partial) {
      partial = new SplitDownload()
      partial.owner = transfer.legacyOwner
      // The per-sync download directories are removed in the caller's
      // finally block. Keep unfinished data in their cache parent.
      const parent: string = localPath.substring(0, localPath.lastIndexOf('/'))
        .replace(/\/citeora-(cloud-download|zipdl|pdf-open|pdf-sweep)$/, '')
      partial.path = (parent ? parent + '/' : '') + 'citeora-split-' + Sha256Compat.hashSmallStringSync(key) + '.part'
      partial.index = index.bodyText
      partial.tag = index.headers['etag'] ?? ''
      CloudSyncService.splitDownloads.set(key, partial)
    }
    transfer.legacyIndexText = partial.index
    transfer.legacyIndexTag = partial.tag
    // A public package must be checked on every retry. Share the remaining
    // window with its aliases even after a long metadata or mirror search.
    const available: number = WebDavClient.REQUEST_BUDGET -
      (itemDownload && !transfer.legacyOwner ? WebDavClient.windowUsage() : 0)
    const limit: number = Math.max(1, Math.floor(available / 2))
    let reads: number = 0
    let keep: boolean = false
    try {
      if (partial.received && (await fs.stat(partial.path)).size !== partial.received) {
        throw new Error('Incomplete cached split archive')
      }
      let file: fs.File | undefined = undefined
      try {
        while (partial.digests.length < count || partial.verified < count) {
          if (CloudSyncService.splitWindowPaused(client, transfer, reads, 1, limit)) {
            keep = true
            return false
          }
          const writing: boolean = partial.digests.length < count
          const i: number = writing ? partial.digests.length : partial.verified
          const part: WebDavResponse | null = await client.getBuffer(remote + '.p' + i.toString())
          reads++
          if (!part || part.status !== 200 || !part.body.byteLength) {
            keep = part?.status === 409 || part?.status === 503 || part?.status === 429
            throw new Error('HTTP ' + String(part?.status ?? 404))
          }
          const digest: string = await CloudSyncService.bufferDigest(part.body)
          if (writing) {
            if (!file) {
              file = await fs.open(partial.path, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE |
                (partial.received ? fs.OpenMode.APPEND : fs.OpenMode.TRUNC))
            }
            if (await fs.write(file.fd, part.body) !== part.body.byteLength) {
              throw new Error('Incomplete split archive write')
            }
            await partial.hasher.update(new Uint8Array(part.body))
            partial.received += part.body.byteLength
            partial.digests.push(digest)
            if (expectedSize > 0 && partial.received > expectedSize) throw new Error('Invalid split archive size')
          } else {
            if (partial.digests[i] !== digest) throw new Error('Cloud archive part changed during synchronization')
            partial.verified++
          }
        }
      } finally {
        if (file) {
          try {
            await fs.close(file)
          } catch (closeError) {
            keep = false
            throw new Error('Cannot close split archive: ' + (closeError as Error).message)
          }
        }
      }
      if (expectedSize > 0 && partial.received !== expectedSize) throw new Error('Incomplete split archive')
      await CloudSyncService.checkSplitIndex(client, remote, transfer)
      // No caller can import a partial or locally modified cache entry.
      const expected: string = await partial.hasher.digestHex()
      if (await CloudSyncService.byteDigest(partial.path) !== expected) {
        throw new Error('Cached split archive changed during synchronization')
      }
      await fs.rename(partial.path, localPath)
      transfer.legacyPartDigests = partial.digests
      CloudSyncService.splitDownloads.delete(key)
      return true
    } catch (failure) {
      if ((failure as Error).message === 'HTTP 429') {
        keep = true
        transfer.status = 429
        transfer.budgetPaused = true
        return false
      }
      if ((failure as Error).message === 'HTTP 503' || (failure as Error).message === 'HTTP 409') keep = true
      if (!keep) transfer.budgetPaused = false
      throw new Error((failure as Error).message)
    } finally {
      if (!keep) await CloudSyncService.discardSplitDownload(key)
    }
  }

  private static async verifySplitPublication(client: WebDavClient, remote: string,
    source: WebDavResponse, aliasProbes: number, archiveRequests: number): Promise<boolean> {
    const count: number = source.legacyPartDigests.length
    // At the minimum a final window must fit HEAD, both index probes,
    // the final part and PUT. One additional request is unavoidable
    // when other parts need either a listing or a byte check.
    if (archiveRequests + aliasProbes + (count > 1 ? 6 : 5) > WebDavClient.REQUEST_BUDGET) {
      throw new Error(CloudSyncService.UNVERIFIED_SPLIT)
    }
    if (CloudSyncService.pauseDownload(client, source, 1)) return false
    // Recheck the index every time the cursor crosses a request window.
    await CloudSyncService.checkSplitIndex(client, remote, source)
    let reads: number = 0
    while (source.legacyVerifiedParts < count * 2) {
      const cursor: number = source.legacyVerifiedParts
      const reverse: boolean = cursor >= count
      const i: number = reverse ? 2 * count - 1 - cursor : cursor
      const last: boolean = reverse ? i === 0 : i === count - 1
      // Keep the last reverse read, index validation and PUT together.
      if (CloudSyncService.splitWindowPaused(client, source, reads, last ? (reverse ? 2 : 1) : 0)) return false
      if (reverse && last &&
        !await CloudSyncService.recheckEarlierParts(client, remote, source, aliasProbes, archiveRequests)) return false
      const part: WebDavResponse | null = await client.getBuffer(remote + '.p' + i.toString())
      if (part && (part.status === 503 || part.status === 409)) throw new Error('HTTP ' + part.status.toString())
      if (!part || part.status !== 200 ||
        await CloudSyncService.bufferDigest(part.body) !== source.legacyPartDigests[i]) {
        throw new Error('Cloud archive part changed during synchronization')
      }
      if (reverse) source.legacyPartTags.push(part.headers['etag'] ?? '')
      if (last) await CloudSyncService.checkSplitIndex(client, remote, source)
      source.legacyVerifiedParts++
      reads++
    }
    return true
  }

  // The earlier reverse reads can be several windows old. A fresh directory
  // listing can validate every strong revision in one request. Missing or
  // weak tags never count as a positive match. Every missing revision must
  // be re-read here or bound to the PUT by a tagged WebDAV If condition.
  private static async recheckEarlierParts(client: WebDavClient, remote: string,
    source: WebDavResponse, aliasProbes: number, archiveRequests: number): Promise<boolean> {
    const count: number = source.legacyPartDigests.length
    const prefix: string = remote.substring(remote.lastIndexOf('/') + 1) + '.p'
    const tags: Map<string, string> = new Map<string, string>()
    // Reserve the final p0, index and conditional PUT as a unit.
    if (CloudSyncService.pauseDownload(client, source, 3)) return false
    const hasStrongTags: boolean = source.legacyPartTags.some((tag: string): boolean => WebDavClient.isStrongEtag(tag))
    if (hasStrongTags) {
      const listing: WebDavListResult = await client.listCollection(
        remote.substring(0, Math.max(0, remote.lastIndexOf('/'))))
      if (listing.status === 409 || listing.status === 503) throw new Error('HTTP ' + listing.status.toString())
      if (listing.ok) {
        for (const entry of listing.entries) {
          if (!entry.isCollection && entry.name.startsWith(prefix) && WebDavClient.isStrongEtag(entry.etag)) {
            tags.set(entry.name, entry.etag)
          }
        }
      }
    }
    source.legacyPublicationIf = ''
    const untagged: number[] = []
    const missing: number[] = []
    // Even reads from this same window can be stale by the time the
    // listing arrives. Honor every comparable revision in the listing.
    for (let i: number = 1; i < count; i++) {
      const expected: string = source.legacyPartTags[count - 1 - i] ?? ''
      const actual: string = tags.get(prefix + i.toString()) ?? ''
      // The last sweep itself can lose all its ETags. Re-read every
      // unlabelled part, including parts already seen in this window.
      if (!WebDavClient.isStrongEtag(expected)) {
        untagged.push(i)
      } else if (!actual) {
        missing.push(i)
      } else if (actual !== expected) {
        throw new Error('Cloud archive part changed between request windows')
      }
    }
    const needed: number = untagged.length + missing.length
    // Reaching p0 does not imply a fresh window. Keep a resumable
    // scan until HEAD, alias probes, index, listing (if used), remaining
    // GETs, p0, final index and PUT can actually fit in one window.
    const overhead: number = aliasProbes + (hasStrongTags ? 6 : 5)
    // Include a mandatory library GET (and any range reads) on servers
    // where next window's HEAD cannot validate an unchanged library.
    const capacity: number = WebDavClient.REQUEST_BUDGET - overhead - archiveRequests
    if (needed > capacity && untagged.length >= capacity && WebDavClient.budgetExhausted(needed + 2)) {
      throw new Error(CloudSyncService.UNVERIFIED_SPLIT)
    }
    if (needed <= capacity && CloudSyncService.pauseDownload(client, source, needed + 2)) {
      source.legacyPublicationReserve = needed + overhead - 1
      return false
    }
    const minimum: number = Math.min(needed, Math.floor(WebDavClient.REQUEST_BUDGET / 2),
      Math.max(0, capacity - 1))
    if (CloudSyncService.pauseDownload(client, source, minimum + 2)) return false
    const needsGuard: boolean = WebDavClient.budgetExhausted(needed + 2)
    if (needsGuard && WebDavClient.budgetExhausted(untagged.length + 3)) {
      if (untagged.length < capacity) {
        source.legacyPublicationReserve = untagged.length + overhead
        source.budgetPaused = true
        return false
      }
      throw new Error(CloudSyncService.UNVERIFIED_SPLIT)
    }
    let reread: number = missing.length
    if (needsGuard) {
      // Size the conditional request before spending any of the GETs.
      // Long URLs or tags can fit in a fresh window with more byte reads.
      while (reread > 0 && WebDavClient.budgetExhausted(untagged.length + reread + 3)) reread--
      const low: number = Math.floor(reread / 2)
      const high: number = missing.length - 1 - Math.ceil(reread / 2)
      const guards: Map<number, string> = new Map<number, string>()
      for (let n: number = low; n <= high; n++) {
        guards.set(missing[n], source.legacyPartTags[count - 1 - missing[n]])
      }
      const condition: string | null = await client.taggedPartCondition(remote, guards)
      if (condition === null && untagged.length + reread < capacity - 1) {
        // The rejected header needs more byte checks, but demanding an
        // entirely unused window would permanently block the ZIP queue.
        source.legacyPublicationReserve = untagged.length + reread + overhead + 1
        source.budgetPaused = true
        return false
      }
      if (!condition) throw new Error(CloudSyncService.UNVERIFIED_SPLIT)
      source.legacyPublicationIf = condition
    }
    for (const i of untagged) {
      await CloudSyncService.recheckPublicationPart(client, remote, source, i)
    }
    for (let n: number = 0; n < reread; n++) {
      const offset: number = Math.floor(n / 2)
      const i: number = missing[n % 2 === 0 ? missing.length - 1 - offset : offset]
      await CloudSyncService.recheckPublicationPart(client, remote, source, i)
    }
    return true
  }

  private static async recheckPublicationPart(client: WebDavClient, remote: string,
    source: WebDavResponse, i: number): Promise<void> {
    const part: WebDavResponse | null = await client.getBuffer(remote + '.p' + i.toString())
    if (part && (part.status === 503 || part.status === 409)) throw new Error('HTTP ' + part.status.toString())
    if (!part || part.status !== 200 ||
      await CloudSyncService.bufferDigest(part.body) !== source.legacyPartDigests[i]) {
      throw new Error('Cloud archive part changed between request windows')
    }
  }

  private static async checkSplitIndex(client: CloudStorageClient, remote: string,
    source: WebDavResponse): Promise<void> {
    const index: WebDavResponse | null = await client.getText(remote + '.idx')
    if (index && (index.status === 503 || index.status === 409 || index.status === 429)) {
      throw new Error('HTTP ' + index.status.toString())
    }
    if (!index || !index.ok || index.bodyText !== source.legacyIndexText ||
      (index.headers['etag'] ?? '') !== source.legacyIndexTag) {
      throw new Error('Cloud archive index changed during synchronization')
    }
  }

  private static async verifyLegacyIndex(client: CloudStorageClient, remote: string,
    source: WebDavResponse, publishing: boolean = false, merge?: SplitZipMerge,
    archiveRequests: number = 0): Promise<boolean> {
    // A legacy index encodes count and length only. Another writer can
    // replace a part without touching either attribute or the index ETag.
    // Revalidate the bytes before accepting the snapshot and before PUT.
    // Before migration, also sweep back from the last part to the first:
    // a writer may have replaced p0 while the forward pass was reading p1.
    // This detects overlap but cannot provide a provider-wide atomic snapshot.
    const count: number = source.legacyPartDigests.length
    if (publishing && client instanceof WebDavClient && (CloudSyncService.needsSplitWindows(count) ||
      source.legacyVerifiedParts > 0 ||
      (merge && count + archiveRequests + (merge.alias ? 4 : 2) >= WebDavClient.REQUEST_BUDGET))) {
      try {
        return await CloudSyncService.verifySplitPublication(client, remote, source, merge?.alias ? 2 : 0, archiveRequests)
      } catch (e) {
        const message: string = (e as Error).message
        if (message !== 'HTTP 503' && message !== 'HTTP 409' && message !== 'HTTP 429') throw e as Error
        source.budgetPaused = true
        return false
      }
    }
    if (publishing && !merge && CloudSyncService.pauseDownload(client, source, (count + 1) * 2)) return false
    for (let pass: number = merge?.forwardVerified ? 1 : 0; pass < (publishing ? 2 : 1); pass++) {
      // The final reverse scan, index check and conditional PUT must
      // fit together. An earlier complete forward scan can span windows.
      if (merge && CloudSyncService.pauseDownload(client, source, count + pass)) return false
      for (let n: number = 0; n < count; n++) {
        if (CloudSyncService.pauseDownload(client, source)) return false
        const i: number = pass === 0 ? n : count - 1 - n
        const part: WebDavResponse | null = await client.getBuffer(remote + '.p' + i.toString())
        if (part && (part.status === 503 || part.status === 409 || part.status === 429)) throw new Error('HTTP ' + part.status.toString())
        if (!part || part.status !== 200 ||
          await CloudSyncService.bufferDigest(part.body) !== source.legacyPartDigests[i]) {
          throw new Error('Cloud archive part changed during synchronization')
        }
      }
      if (CloudSyncService.pauseDownload(client, source)) return false
      await CloudSyncService.checkSplitIndex(client, remote, source)
      if (merge && pass === 0) merge.forwardVerified = true
    }
    return true
  }

  private static async downloadArchiveTo(client: CloudStorageClient, remoteFile: string,
    localPath: string, transfer: WebDavResponse = new WebDavResponse(), resumeKey: string = '',
    archiveRequests: number = 0, itemDownload: boolean = false): Promise<boolean> {
    // Large artefacts may be stored as numbered parts with an .idx index;
    // getLarge transparently handles both layouts.
    const ok: boolean = await CloudSyncService.getLarge(client, remoteFile, localPath, transfer, false, resumeKey,
      archiveRequests, itemDownload)
    if (ok) return true
    if (transfer.status === 404 || transfer.status === 429 || transfer.budgetPaused) return false
    // Whole-file GET was rejected (409 edge throttle): fall back to small
    // ranged reads stitched locally. Jianguoyun honours RFC 7233 ranges, and
    // 2 MB requests stay far below the size that attracts its 409s.
    if (client instanceof WebDavClient) {
      const ranged: boolean = await CloudSyncService.rangedDownloadTo(client, remoteFile, localPath, transfer)
      if (ranged) {
        await CloudSyncService.discardSplitDownload(CloudSyncService.dbRemotePath(remoteFile))
        if (resumeKey) CloudSyncService.pendingZipReads.delete(resumeKey)
      }
      return ranged
    }
    return false
  }

  /**
   * Pull the metadata archive with the WebDAV throttle fallback applied.
   *
   * The regular sync used to call getBuffer() directly: Jianguoyun's edge
   * answers whole-file GETs of ~1 MB+ with empty 409s, so the growing archive
   * could NEVER be pulled and every attempt landed in the 6-hour quota block.
   * downloadArchiveTo() already owns the ranged-stitch workaround — route the
   * archive through it and hand the caller the same WebDavResponse|null
   * contract getBuffer() had (null = 404 / truly absent, failure response =
   * throttle after the fallback also failed). A later HEAD could describe a
   * different archive, so only use the ETag of the download itself.
   */
  private static async pullArchiveWithFallback(client: CloudStorageClient,
    remoteFile: string, localPath: string): Promise<WebDavResponse | null> {
    const result: WebDavResponse = new WebDavResponse()
    const ok: boolean = await CloudSyncService.downloadArchiveTo(client, remoteFile, localPath, result)
    if (!ok) {
      if (result.status === 404) return null
      result.errorMessage = `archive pull failed after ranged fallback: HTTP ${result.status}`
      hilog.warn(DOMAIN, TAG, `pullArchiveWithFallback ${remoteFile}: HTTP ${result.status}`)
      return result
    }
    result.status = 200
    result.ok = true
    result.body = await CloudSyncService.readAllBytes(localPath)
    hilog.info(DOMAIN, TAG,
      `archive pull ok: ${remoteFile} (${result.body.byteLength.toString()} bytes)`)
    return result
  }

  // Jianguoyun's WAF answers whole-file GETs of even ~1 MB with empty 409s
  // while accepting the same bytes in small ranged slices, so chunks must
  // stay well below the threshold that attracts the block.
  private static readonly RANGE_CHUNK: number = 512 * 1024

  private static async rangedDownloadTo(client: WebDavClient,
    remoteFile: string, localPath: string, transfer: WebDavResponse): Promise<boolean> {
    if (CloudSyncService.pauseDownload(client, transfer)) return false
    const probe: WebDavResponse = await client.getBufferRange(remoteFile, 0, 0)
    if (probe.status !== 206) {
      hilog.warn(DOMAIN, TAG, `range probe ${remoteFile}: status=${probe.status.toString()}`)
      return false
    }
    const etag: string = probe.headers['etag'] ?? ''
    const contentRange: string = probe.headers['content-range'] ?? ''
    const total: number = Number(contentRange.substring(contentRange.lastIndexOf('/') + 1))
    if (!WebDavClient.isStrongEtag(etag) || !Number.isSafeInteger(total) || total <= 0 ||
      contentRange !== `bytes 0-0/${total}` || probe.body.byteLength !== 1) {
      transfer.status = 412
      return false
    }
    let file: fs.File | undefined = undefined
    try {
      file = await fs.open(localPath,
        fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC)
      let offset: number = 0
      while (offset < total) {
        if (CloudSyncService.pauseDownload(client, transfer)) {
          hilog.warn(DOMAIN, TAG, 'ranged download aborted: request budget')
          return false
        }
        const end: number = Math.min(offset + CloudSyncService.RANGE_CHUNK - 1, total - 1)
        let part: WebDavResponse = await client.getBufferRange(remoteFile, offset, end, 60000, etag)
        if (part.status !== 412 && part.status !== 404 && (!part.ok || part.body.byteLength === 0)) {
          // One transient retry (the WAF rejects bursts, a short pause and a
          // fresh request usually pass).
          await new Promise<void>((resolve: () => void) => setTimeout(resolve, 2000))
          if (CloudSyncService.pauseDownload(client, transfer)) return false
          part = await client.getBufferRange(remoteFile, offset, end, 60000, etag)
        }
        if (part.status !== 206 || part.headers['etag'] !== etag ||
          part.headers['content-range'] !== `bytes ${offset}-${end}/${total}` ||
          part.body.byteLength !== end - offset + 1) {
          transfer.status = part.ok || part.status === 404 ? 412 : part.status
          hilog.warn(DOMAIN, TAG,
            `ranged chunk ${offset.toString()}-${end.toString()} failed: ` +
            part.status.toString())
          return false
        }
        if (await fs.write(file.fd, part.body) !== part.body.byteLength) {
          throw new Error('Incomplete ranged archive write')
        }
        offset = end + 1
      }
    } catch (writeError) {
      throw writeError as Error
    } finally {
      await CloudSyncService.closeArchiveOutput(file)
    }
    transfer.headers['etag'] = etag
    hilog.info(DOMAIN, TAG,
      `ranged download ok: ${remoteFile} (${total.toString()} bytes)`)
    return true
  }

  private static async ensureVisibleCollectionPath(pathSegments: Array<string>): Promise<number> {
    if (pathSegments.length === 0) return 0
    let parentId: number = 0
    for (let i: number = 0; i < pathSegments.length; i++) {
      const name: string = pathSegments[i].trim()
      if (name.length === 0) continue
      const siblings: Array<Collection> = await DBHelper.queryCollectionsByParentId(parentId)
      let matchedId: number = 0
      for (let j: number = 0; j < siblings.length; j++) {
        if (siblings[j].name === name) {
          matchedId = siblings[j].id
          break
        }
      }
      if (matchedId <= 0) {
        // Append cloud-created collections at the end of the sibling group
        // (FR-005): take the current max sortOrder + 1 so a synced folder
        // never inserts mid-order by name. Matched existing collections are
        // left untouched.
        let nextSortOrder: number = 0
        if (siblings.length > 0) {
          for (let j: number = 0; j < siblings.length; j++) {
            if (siblings[j].sortOrder > nextSortOrder) {
              nextSortOrder = siblings[j].sortOrder
            }
          }
          nextSortOrder += 1
        }
        matchedId = await DBHelper.insertCollection(name, parentId, nextSortOrder)
      }
      parentId = matchedId
    }
    return parentId
  }

  private static async linkVisibleItemCategory(
    itemId: number,
    folderSegments: Array<string>
  ): Promise<boolean> {
    if (itemId <= 0 || folderSegments.length <= 1) return false
    const categorySegments: Array<string> = folderSegments.slice(0, folderSegments.length - 1)
    const collectionId: number = await CloudSyncService.ensureVisibleCollectionPath(categorySegments)
    if (collectionId <= 0 || await DBHelper.isArticleInCollection(itemId, collectionId)) return false
    await DBHelper.addArticleToCollection(itemId, collectionId)
    hilog.info(DOMAIN, TAG,
      `visible category linked: item=${itemId}, collection=${collectionId}, path=${categorySegments.join('/')}`)
    return true
  }


  private static async importVisibleItemFolder(
    context: common.UIAbilityContext,
    client: CloudStorageClient,
    folderSegments: Array<string>,
    entries: Array<WebDavEntry>,
    state: VisibleCloudImportState
  ): Promise<void> {
    let metadataName: string = ''
    let pdfName: string = ''
    for (let i: number = 0; i < entries.length; i++) {
      if (entries[i].isCollection) continue
      const lowerName: string = entries[i].name.toLowerCase()
      if (lowerName === 'metadata.json') metadataName = entries[i].name
      if (lowerName.endsWith('.pdf') && pdfName.length === 0) pdfName = entries[i].name
    }
    if (metadataName.length === 0) return
    // Metadata-only scan: the PDF stays in the mirror for on-demand fetch
    // when the user opens the item. Downloading every PDF here was the
    // dominant sync cost and tripped Jianguoyun's request throttling.
    const relativeFolder: string = folderSegments.join('/')
    const metadataResponse: WebDavResponse | null = await client.getText(
      CloudSyncService.remotePath(relativeFolder + '/' + metadataName))
    if (metadataResponse === null || !metadataResponse.ok ||
      metadataResponse.bodyText.length === 0) {
      state.failed++
      state.lastError = 'metadata download failed: ' + relativeFolder +
        ' HTTP ' + (metadataResponse === null ? '404' : metadataResponse.status.toString())
      hilog.warn(DOMAIN, TAG, state.lastError)
      return
    }
    const descriptor: SingleItemArchiveDescriptor | null =
      LibraryTransferService.describeSingleItemArchive(metadataResponse.bodyText)
    if (descriptor === null || descriptor.attachmentRelativePath.length === 0) {
      state.failed++
      state.lastError = 'metadata parse failed: ' + relativeFolder
      hilog.warn(DOMAIN, TAG, state.lastError)
      return
    }
    // The visible mirror publishes one descriptor per file. A supplement
    // must not create a primary receipt even if its hash and item are valid.
    if (descriptor.isPrimary === false) return
    const identityProbe: LiteratureItem = new LiteratureItem()
    identityProbe.doi = descriptor.doi
    identityProbe.link = descriptor.link
    identityProbe.title = descriptor.title
    const existingId: number = await DBHelper.findLiteratureItemIdByIdentity(identityProbe)
    if (existingId > 0) {
      const existing: LiteratureItem | null = await DBHelper.queryLiteratureItemById(existingId)
      if (existing !== null && existing.deletedAt === 0 &&
        existing.dateModified >= descriptor.dateModified) {
        // Already known and not older than the cloud copy — nothing to import.
        // Local attachments are NOT required: a cloud-only item (PDF not yet
        // fetched) is a valid, up-to-date state.
        const linked: boolean = await CloudSyncService.linkVisibleItemCategory(
          existingId, folderSegments)
        if (linked) state.changed = true
        await CloudSyncService.rememberCloudOnlyPdf(existingId, folderSegments,
          pdfName, descriptor.attachmentSha256)
        return
      }
    }
    const imported: LibraryTransferResult = await LibraryTransferService.importItemArchiveMetadataOnly(
      metadataResponse.bodyText, context)
    if (!imported.success) {
      state.failed++
      state.lastError = 'visible item import failed: ' + imported.message
      hilog.warn(DOMAIN, TAG, state.lastError)
      return
    }
    const localId: number = await DBHelper.findLiteratureItemIdByIdentity(identityProbe)
    let resolvedItem: LiteratureItem | null = null
    if (localId > 0) {
      resolvedItem = await DBHelper.queryLiteratureItemById(localId)
      if (resolvedItem !== null) {
        hilog.info(DOMAIN, TAG,
          `visible item resolved: id=${localId}, deletedAt=${resolvedItem.deletedAt}, ` +
          `localModified=${resolvedItem.dateModified}, remoteModified=${descriptor.dateModified}`)
      }
    }
    if (await CloudSyncService.linkVisibleItemCategory(localId, folderSegments)) {
      state.changed = true
    }
    await CloudSyncService.rememberCloudOnlyPdf(localId, folderSegments,
      pdfName, descriptor.attachmentSha256)
    // A visible metadata pair found during an explicit manual sync is an
    // intentional cloud restore. Clear a matching local trash state even when
    // its old tombstone is newer than the archived metadata timestamp.
    if (localId > 0 && resolvedItem !== null && resolvedItem.deletedAt > 0) {
      const restored: boolean = await TrashService.restore(localId, context)
      if (!restored) {
        state.failed++
        state.lastError = 'visible item restore failed: ' + descriptor.title
        hilog.warn(DOMAIN, TAG, state.lastError)
        return
      }
    }
    state.changed = true
    state.imported++
  }

  private static async scanVisibleFolder(
    context: common.UIAbilityContext,
    client: CloudStorageClient,
    folderSegments: Array<string>,
    depth: number,
    state: VisibleCloudImportState
  ): Promise<void> {
    if (depth > 12) return
    const relativeFolder: string = folderSegments.join('/')
    const listing: WebDavListResult = await client.listCollection(
      CloudSyncService.remotePath(relativeFolder))
    if (!listing.ok) {
      if (listing.status === 404) {
        // Lazy cloud mounts may not have materialized a folder stub yet;
        // a later sync sees it once the system download catches up.
        hilog.info(DOMAIN, TAG,
          `visible scan: folder absent, skipped: ${relativeFolder}`)
        return
      }
      throw new Error('WebDAV PROPFIND failed: HTTP ' + listing.status.toString() + ' ' +
        listing.errorMessage)
    }
    if (depth <= 1) {
      const names: string[] = []
      for (let i: number = 0; i < listing.entries.length && i < 6; i++) {
        names.push(listing.entries[i].name + (listing.entries[i].isCollection ? '/' : ''))
      }
      hilog.info(DOMAIN, TAG, `scan depth=${depth} folder='${relativeFolder}' ` +
        `entries=${listing.entries.length}: ${names.join(', ')}`)
    }
    // The system daemon materializes the cloud tree incrementally after a
    // reinstall; category folders may list empty until its next round. Nudge
    // it once and retry the listing so per-item discovery is not blocked.
    if (depth === 1 && listing.entries.length === 0 &&
      PreferencesUtil.getCloudProvider() === 'huawei') {
      await CloudSyncService.syncProviderTransport()
      await new Promise<void>((resolve: () => void) => setTimeout(resolve, 2500))
      const retried: WebDavListResult = await client.listCollection(
        CloudSyncService.remotePath(relativeFolder))
      if (retried.ok && retried.entries.length > 0) {
        hilog.info(DOMAIN, TAG,
          `visible scan: retry materialized ${relativeFolder}: ${retried.entries.length}`)
        listing.entries = retried.entries
      }
    }
    for (let i: number = 0; i < listing.entries.length; i++) {
      const listedEntry: WebDavEntry = listing.entries[i]
      if (listedEntry.isCollection || listedEntry.name.length === 0) continue
      const listedPath: string = relativeFolder.length > 0 ?
        relativeFolder + '/' + listedEntry.name : listedEntry.name
      state.seenFiles[CloudSyncService.dbRemotePath(listedPath)] = true
    }
    await CloudSyncService.importVisibleItemFolder(
      context, client, folderSegments, listing.entries, state)
    for (let i: number = 0; i < listing.entries.length; i++) {
      const entry: WebDavEntry = listing.entries[i]
      if (!entry.isCollection || entry.name === CloudSyncService.CONTROL_DIR ||
        entry.name.startsWith('.')) continue
      const childSegments: Array<string> = folderSegments.concat(entry.name)
      await CloudSyncService.scanVisibleFolder(context, client, childSegments, depth + 1, state)
    }
  }

  /**
   * Propagate a deliberate deletion of a complete visible cloud item to the
   * local trash. Only items previously recorded as synced are considered, and
   * at least one still-visible tracked file keeps the whole item active. This
   * prevents a transiently missing PDF or a category move from deleting data.
   */
  private static async applyVisibleCloudDeletions(
    context: common.UIAbilityContext,
    seenFiles: Record<string, boolean>
  ): Promise<number> {
    const records: Array<CloudSyncObjectRecord> = await DBHelper.queryCloudSyncObjects()
    const recordsByItem: Map<number, Array<CloudSyncObjectRecord>> =
      new Map<number, Array<CloudSyncObjectRecord>>()
    for (let i: number = 0; i < records.length; i++) {
      const record: CloudSyncObjectRecord = records[i]
      if (!CloudSyncService.isMirrorRecord(record.remotePath)) continue
      let itemRecords: Array<CloudSyncObjectRecord> | undefined = recordsByItem.get(record.itemId)
      if (itemRecords === undefined) {
        itemRecords = []
        recordsByItem.set(record.itemId, itemRecords)
      }
      itemRecords.push(record)
    }
    let movedCount: number = 0
    const itemIds: Array<number> = Array.from(recordsByItem.keys())
    // Safety valve: the daemon's tree view can lose whole naming generations
    // (conflict renames, partial materialization). When MOST tracked items
    // suddenly look cloud-deleted, that is a systemic view problem — not 200
    // simultaneous user deletions — so refuse the mass trash-move entirely.
    let missingLive: number = 0
    for (let i: number = 0; i < itemIds.length; i++) {
      const itemRecords: Array<CloudSyncObjectRecord> | undefined =
        recordsByItem.get(itemIds[i])
      if (itemRecords === undefined || itemRecords.length === 0) continue
      let hasVisibleFile: boolean = false
      for (let r: number = 0; r < itemRecords.length; r++) {
        if (seenFiles[itemRecords[r].remotePath] === true) {
          hasVisibleFile = true
          break
        }
      }
      if (hasVisibleFile) continue
      const item: LiteratureItem | null = await DBHelper.queryLiteratureItemById(itemIds[i])
      if (item !== null && item.deletedAt <= 0) missingLive++
    }
    if (recordsByItem.size >= 10 && missingLive * 2 > recordsByItem.size) {
      hilog.warn(DOMAIN, TAG,
        `visible cloud deletions refused: ${missingLive} of ${recordsByItem.size} ` +
        'tracked items missing from the tree view — likely a daemon ' +
        'materialization glitch, not real deletions')
      return 0
    }
    for (let i: number = 0; i < itemIds.length; i++) {
      const itemId: number = itemIds[i]
      const itemRecords: Array<CloudSyncObjectRecord> | undefined = recordsByItem.get(itemId)
      if (itemRecords === undefined || itemRecords.length === 0) continue
      let hasVisibleFile: boolean = false
      for (let r: number = 0; r < itemRecords.length; r++) {
        if (seenFiles[itemRecords[r].remotePath] === true) {
          hasVisibleFile = true
          break
        }
      }
      if (hasVisibleFile) continue
      const item: LiteratureItem | null = await DBHelper.queryLiteratureItemById(itemId)
      if (item === null) continue
      if (item.deletedAt <= 0) {
        const deletedAt: number = Date.now()
        const moved: boolean = await TrashService.moveToTrashFromCloud(
          itemId, deletedAt, context)
        if (!moved) {
          throw new Error('云端删除无法安全移入本地回收站：' + item.title)
        }
        movedCount++
        hilog.info(DOMAIN, TAG,
          `visible cloud deletion moved to trash: item=${itemId}, title=${item.title}`)
      }
      for (let r: number = 0; r < itemRecords.length; r++) {
        await DBHelper.deleteCloudSyncObjectByRemotePath(itemRecords[r].remotePath)
      }
    }
    return movedCount
  }

  /** Discover valid metadata.json + PDF pairs copied directly into the visible cloud tree. */
  private static async importVisibleCloudTree(
    context: common.UIAbilityContext,
    client: CloudStorageClient
  ): Promise<boolean> {
    const state: VisibleCloudImportState = new VisibleCloudImportState()
    await CloudSyncService.scanVisibleFolder(context, client, [], 0, state)
    if (state.failed === 0) {
      const removed: number = await CloudSyncService.applyVisibleCloudDeletions(
        context, state.seenFiles)
      if (removed > 0) state.changed = true
    }
    hilog.info(DOMAIN, TAG,
      `visible cloud scan: imported=${state.imported}, failed=${state.failed}, last=${state.lastError}`)
    return state.changed
  }


  private static async backfillItemArtifacts(
    context: common.UIAbilityContext,
    client: CloudStorageClient
  ): Promise<void> {
    const items: Array<LiteratureItem> = await DBHelper.queryAllLiteratureItems()
    let filled: number = 0
    for (let i: number = 0; i < items.length; i++) {
      if (items[i].deletedAt > 0) continue
      // Items without a local PDF have nothing to upload — probing their meta
      // would burn one request per item (thousands on big libraries) and
      // exhaust the request budget before the real uploads happen.
      const primary: Attachment | null =
        await DBHelper.queryPrimaryAttachment(items[i].id)
      if (primary === null) continue
      if (CloudSyncService.requestBudgetExhausted(client)) return
      const itemKey: string = await CloudSyncService.identityKeyFor(items[i])
      if (itemKey.length === 0) continue
      const metaFullRemote: string = CloudSyncService.dbRemotePath(
        await CloudSyncService.metaPathFor(itemKey))
      // Skip only when the meta artifact is recorded as uploaded; the PDF's
      // single canonical copy lives in the mirror tree (rebuild's job).
      const metaRecorded: string = await DBHelper.queryCloudSyncMetaPathByItem(
        items[i].id, PreferencesUtil.cloudTargetPrefix())
      if (metaRecorded === metaFullRemote) continue
      try {
        await CloudSyncService.uploadItemArtifacts(items[i], context)
        filled++
      } catch (uploadError) {
        hilog.warn(DOMAIN, TAG, `artifact upload ${items[i].id} failed: ` +
          (uploadError as Error).message)
      }
    }
    if (filled > 0) {
      hilog.info(DOMAIN, TAG, `artifact backfill uploaded ${filled.toString()} item(s)`)
    }
  }

  /**
   * Record where the mirror tree keeps this item's PDF so the on-demand open
   * can find it even before per-item artifacts exist. Requires no local file —
   * cloud-only items rely entirely on this mapping.
   */
  private static async rememberCloudOnlyPdf(
    itemId: number,
    folderSegments: Array<string>,
    pdfName: string,
    sha256: string
  ): Promise<void> {
    if (itemId <= 0 || folderSegments.length === 0 || pdfName.length === 0) return
    const item: LiteratureItem | null = await DBHelper.queryLiteratureItemById(itemId)
    if (item === null) return
    const pdfRemote: string = folderSegments.join('/') + '/' + pdfName
    const pdfDbPath: string = CloudSyncService.dbRemotePath(pdfRemote)
    await DBHelper.upsertCloudSyncObject(pdfDbPath, itemId,
      await CloudSyncService.identityKeyFor(item), '', '', pdfDbPath,
      sha256, item.dateModified, 'synced')
  }

  /**
   * The open-time guarantee of the metadata-only model: resolve a readable
   * PDF path for this item, repairing missing or empty files. Never replace
   * readable bytes that appeared while the download was being scheduled.
   * Returns '' when the cloud holds no readable copy for this item.
   */
  static async ensureItemPdfReady(item: LiteratureItem,
    context: common.UIAbilityContext): Promise<string> {
    // The on-demand path uses the same provider preferences, cache and
    // receipt namespace as full sync. Keep the target pinned through cleanup.
    if (CloudSyncService.syncInProgress) {
      CloudSyncService.lastPdfFetchThrottled = true
      return ''
    }
    CloudSyncService.syncInProgress = true
    try {
      return await CloudSyncService.pullItemPdf(item, context)
    } finally {
      CloudSyncService.syncInProgress = false
    }
  }

  /** A readable local primary is deliberately preserved. Only the item ZIP
   * for the reviewed citation and content can supply the requested version. */
  static async downloadPdfVersion(item: LiteratureItem, context: common.UIAbilityContext,
    digest: string): Promise<boolean> {
    if (CloudSyncService.syncInProgress || !PreferencesUtil.isCloudSyncConfigured() ||
      !/^[a-f0-9]{64}$/.test(digest)) return false
    CloudSyncService.syncInProgress = true
    const dir = context.cacheDir + '/citeora-pdf-open'
    const path = dir + '/version-' + Date.now() + '.zip'
    try {
      const itemKey = await CloudSyncService.identityKeyFor(item)
      if (!itemKey || (StorageService.isExternalStorage() && !StorageService.checkExternalStorageHealth())) return false
      await CloudSyncService.syncProviderTransport()
      const client = CloudSyncService.clientFromConfig()
      await CloudSyncService.ensureDirectory(dir)
      const result = await CloudSyncService.fetchItemZip(context, client, item, itemKey, path, new WebDavResponse(),
        undefined, '', digest)
      if (!result?.success) return false
      for (const row of await DBHelper.queryAttachmentsByItemId(item.id)) {
        const file = StorageService.resolveAttachmentPath(row, context, true)
        if (file && await StorageService.sha256File(file, true) === digest) {
          AppStorage.setOrCreate<number>('pdfStoreReadyVersion',
            (AppStorage.get<number>('pdfStoreReadyVersion') ?? 0) + 1)
          return true
        }
      }
      return false
    } finally {
      try {
        if (await fs.access(path)) await fs.unlink(path)
      } catch (_cleanup) {
        hilog.warn(DOMAIN, TAG, 'Unable to clear PDF version staging file')
      }
      CloudSyncService.syncInProgress = false
    }
  }

  private static async primaryPdfSize(path: string): Promise<number> {
    try {
      return (await fs.stat(path)).size
    } catch (e) {
      // An unreadable file is not proof of truncation. Never start a
      // replacement until we can inspect the primary again.
      hilog.warn(DOMAIN, TAG, 'Cannot verify primary PDF: ' + (e as Error).message)
      return -1
    }
  }

  private static async openZip(context: common.UIAbilityContext, client: CloudStorageClient,
    item: LiteratureItem, itemKey: string, workDir: string, expectedSha256: string, required: string = ''): Promise<string> {
    const zipLocal: string = workDir + '/open-' + Date.now().toString() + '.zip'
    try {
      const importResult: LibraryTransferResult | null = await CloudSyncService.fetchItemZip(
        context, client, item, itemKey, zipLocal, new WebDavResponse(), undefined, expectedSha256, required)
      if (importResult !== null) {
        if (importResult.success) {
          const refreshed: Array<Attachment> =
            await DBHelper.queryAttachmentsByItemId(item.id)
          for (let i: number = 0; i < refreshed.length; i++) {
            if (!refreshed[i].isPrimary) continue
            const resolved: string =
              StorageService.resolveAttachmentPath(refreshed[i], context)
            const actual: number = resolved.length > 0 ? await CloudSyncService.primaryPdfSize(resolved) : 0
            if (actual > 100 && (!(actual < refreshed[i].fileSize) || StorageService.hasPdfEnvelope(resolved))) {
              CloudSyncService.lastPdfFetchThrottled = false
              const pdfReady: number = AppStorage.get<number>('pdfStoreReadyVersion') ?? 0
              AppStorage.setOrCreate<number>('pdfStoreReadyVersion', pdfReady + 1)
              hilog.info(DOMAIN, TAG, 'ensureItemPdfReady outcome: ITEM ZIP pull ok')
              return resolved
            }
          }
        }
      }
    } finally {
      try {
        await fs.unlink(zipLocal)
      } catch (_cleanupError) {
      }
    }
    return ''
  }

  private static async pullItemPdf(item: LiteratureItem,
    context: common.UIAbilityContext): Promise<string> {
    const external: boolean = StorageService.isExternalStorage()
    if (external && !StorageService.checkExternalStorageHealth()) return ''
    if (!PreferencesUtil.isCloudSyncConfigured()) {
      // Not signed in: there is nothing to fetch, and the caller should fall
      // back to the article's web link instead of promising a cloud pull.
      return ''
    }
    CloudSyncService.lastPdfFetchThrottled = false
    const itemKey: string = await CloudSyncService.identityKeyFor(item)
    if (itemKey.length === 0) return ''
    await CloudSyncService.syncProviderTransport()
    const client: CloudStorageClient = CloudSyncService.clientFromConfig()
    const attachments: Array<Attachment> = await DBHelper.queryAttachmentsByItemId(item.id)
    let primary: Attachment | null = null
    let emptyPath: string = ''
    // A readable supplement cannot stand in for an empty primary: the
    // viewer opens the primary row, regardless of which path was returned.
    for (let i: number = 0; i < attachments.length; i++) {
      if (attachments[i].isPrimary) {
        primary = attachments[i]
        break
      }
    }
    if (primary !== null) {
      const resolved: string = StorageService.resolveAttachmentPath(primary, context)
      if (resolved) {
        const actual: number = await CloudSyncService.primaryPdfSize(resolved)
        if (actual < 0) return ''
        if (actual > 100 && (!(actual < primary.fileSize) || StorageService.hasPdfEnvelope(resolved))) return resolved
        emptyPath = resolved
      }
    }
    // External storage owns its own files. The sole exception here is
    // repair in place of an existing damaged primary, never a sandbox copy.
    if (external && (!emptyPath || !primary?.isPrimary)) return ''
    if (!attachments.length) {
      const original = await LibraryTransferService.pendingPreservedPdfDigest?.(item.id) ?? ''
      if (original) {
        CloudSyncService.lastPdfFetchThrottled = true
        return CloudSyncService.openZip(context, client, item, itemKey, context.cacheDir, '', original)
      }
    }
    // Ask the cloud what the current content is (a few hundred bytes).
    let expectedSha256: string = ''
    let cloudReachable: boolean = false
    const retryKey: string = CloudSyncService.zipRetry.size ? CloudSyncService.dbRemotePath(itemKey) : ''
    const retryDigest: string | undefined = CloudSyncService.zipRetry.get(retryKey)
    let metaResponse: WebDavResponse | null = await CloudSyncService.readItemMetadata(client, item, itemKey)
    if (retryKey) CloudSyncService.zipRetry.delete(retryKey)
    // A WebDAV 404 is definitive. Repeating every legacy metadata probe
    // would spend the same window twice before the first ZIP request.
    if ((!metaResponse || !metaResponse.ok) && (PreferencesUtil.getCloudProvider() === 'huawei' ||
      (metaResponse !== null && metaResponse.status !== 404 && metaResponse.status > 0))) {
      // The provider WAF (Jianguoyun) may still be throttling this client right
      // after a sync burst; one short retry before giving up on the cloud.
      await new Promise<void>((resolve: () => void) => setTimeout(resolve, 3000))
      metaResponse = await CloudSyncService.readItemMetadata(client, item, itemKey)
    }
    if ((metaResponse === null || !metaResponse.ok) &&
      PreferencesUtil.getCloudProvider() === 'huawei') {
      // Huawei lazy mounts: the file manifest itself may not have synced to
      // this device yet (errno 2 → ret 20 on download). Kick a manifest sync
      // and give the stub a bounded window to materialize before retrying.
      for (let kick: number = 0; kick < 2 && metaResponse !== null && !metaResponse.ok; kick++) {
        hilog.info(DOMAIN, TAG, `ensureItemPdfReady: manifest kick ${kick + 1}/2`)
        await CloudSyncService.syncProviderTransport()
        await new Promise<void>((resolve: () => void) => setTimeout(resolve, 8000))
        metaResponse = await CloudSyncService.readItemMetadata(client, item, itemKey)
      }
    }
    if (metaResponse !== null && metaResponse.ok && metaResponse.bodyText.length > 0) {
      cloudReachable = true
      const descriptor: SingleItemArchiveDescriptor | null =
        LibraryTransferService.describeSingleItemArchive(metaResponse.bodyText)
      if (descriptor !== null && descriptor.isPrimary !== false &&
        await CloudSyncService.matchesRestoredMetadata(metaResponse.bodyText, itemKey, item)) {
        expectedSha256 = descriptor.attachmentSha256
      }
    }
    hilog.info(DOMAIN, TAG, `ensureItemPdfReady: item=${item.id.toString()} ` +
      `metaStatus=${(metaResponse === null ? -1 : metaResponse.status).toString()} ` +
      `reachable=${cloudReachable ? '1' : '0'} ` +
      `expectedSha=${expectedSha256.length > 0 ? expectedSha256.substring(0, 12) : 'none'}`)
    if (!cloudReachable) {
      // Meta lookup failed even after the retry (throttling or offline):
      // flag it so the caller offers a retry instead of a silent web fallback.
      CloudSyncService.lastPdfFetchThrottled = true
    }
    // Download: the mirror tree holds the ONE canonical PDF copy. Order:
    // recorded mirror path → sha-based discovery → legacy objects copy.
    // Discovery is pinned to the item's own category path (it rode the
    // metadata archive) — nested collections are invisible to plain
    // root-level enumeration.
    const preferredCategory: string = StorageService.getPrimaryCollectionRelativePath(
      await DBHelper.queryCollectionIdsByArticleId(item.id),
      await DBHelper.queryAllCollections(),
      I18nUtil.getString(context, $r('app.string.cloud_mirror_unsorted').id))
    const workDir: string = context.cacheDir + '/citeora-pdf-open'
    await CloudSyncService.ensureDirectory(workDir)
    const tmpPath: string = workDir + '/open-' + Date.now().toString() + '.pdf'
    let downloaded: boolean = false
    const mirrorPdfRemote: string = CloudSyncService.stripDbRemotePath(
      await DBHelper.queryCloudSyncPdfPathByItem(item.id, PreferencesUtil.cloudTargetPrefix(), primary?.id ?? ''))
    if (mirrorPdfRemote && (metaResponse === null || metaResponse.status === 404)) {
      expectedSha256 = await DBHelper.queryMirrorDigest(item.id, itemKey,
        CloudSyncService.dbRemotePath(mirrorPdfRemote), primary?.id ?? '')
    }
    if (!/^[a-f0-9]{64}$/i.test(expectedSha256)) expectedSha256 = ''
    if (mirrorPdfRemote.length > 0 && expectedSha256.length > 0) {
      downloaded = await CloudSyncService.downloadArchiveTo(
        client, CloudSyncService.remotePath(mirrorPdfRemote), tmpPath)
    }
    let discovered: string = ''
    // A completed, unsuccessful mirror scan must leave the next request
    // window to the ZIP. A changed descriptor always starts a new search.
    if (!downloaded && expectedSha256.length > 0 && retryDigest !== expectedSha256) {
      const lookup: MirrorLookupState = { paused: false }
      discovered = await CloudSyncService.discoverMirrorPdf(
        client, expectedSha256, preferredCategory, lookup)
      if (lookup.paused) {
        CloudSyncService.lastPdfFetchThrottled = true
        try {
          await fs.unlink(tmpPath)
        } catch (_unused) {
        }
        return ''
      }
      if (discovered.length > 0) {
        downloaded = await CloudSyncService.downloadArchiveTo(client, CloudSyncService.remotePath(discovered), tmpPath)
        if (!downloaded) discovered = ''
      }
    }
    if (!downloaded && expectedSha256.length > 0) {
      // Legacy channel (pre single-copy scheme): objects/pdf copies may still
      // be materialized on devices from earlier uploads.
      downloaded = await CloudSyncService.downloadArchiveTo(
        client, CloudSyncService.remotePath(CloudSyncService.pdfPathFor(expectedSha256)), tmpPath)
    }
    if (downloaded) {
      // A path cached for an older mirror is not evidence of identity.
      // If the descriptor or digest is stale, fall through to the item ZIP.
      try {
        if (primary !== null) {
          // Never overwrite a readable copy or a replacement that appeared
          // while the request was in flight. A lost path uses the same
          // digest, size and ownership checks as a zero-byte placeholder.
          await LibraryTransferService.restoreVerifiedPdf(item, primary, tmpPath, expectedSha256.toLowerCase(),
            emptyPath, context)
        } else {
          const owner: LiteratureItem | null = await DBHelper.queryActiveLiteratureItemById(item.id)
          if (!owner || await CloudSyncService.identityKeyFor(owner) !== itemKey ||
            (await fs.stat(tmpPath)).size <= 100 || await StorageService.sha256File(tmpPath) !== expectedSha256.toLowerCase()) {
            throw new Error('Unverified mirror attachment')
          }
        }
        if (discovered) {
          try {
            const path: string = CloudSyncService.dbRemotePath(discovered)
            await DBHelper.upsertCloudSyncObject(path, item.id, itemKey,
              primary !== null ? primary.id : '', '', path, expectedSha256, item.dateModified, 'synced')
          } catch (cacheError) {
            hilog.warn(DOMAIN, TAG, 'Cannot remember verified mirror: ' + (cacheError as Error).message)
          }
        }
        CloudSyncService.lastPdfFetchThrottled = false
        if (primary !== null) return StorageService.resolveAttachmentPath(primary, context)
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'Mirror repair skipped: ' + (e as Error).message)
        downloaded = false
      } finally {
        if (primary !== null || !downloaded) {
          try {
            await fs.unlink(tmpPath)
          } catch (_cleanupError) {
          }
        }
      }
    }
    if (!downloaded) {
      // Item-zip channel — the canonical per-item PDF transport. One GET
      // fetches the single-item archive WITH its PDF. On WebDAV the meta/
      // mirror paths above usually have nothing to serve (meta artifacts are
      // no longer uploaded), so without this the on-demand open could never
      // pull between sync passes. The import is last-writer-wins per item;
      // the freshly written attachment row is re-resolved afterwards. Reached
      // only when there is no local file to protect, so a stale local copy is
      // never clobbered by an older zip.
      const resolved = await CloudSyncService.openZip(context, client, item, itemKey, workDir, expectedSha256)
      if (resolved) return resolved
    }
    if (!downloaded) {
      hilog.info(DOMAIN, TAG, `ensureItemPdfReady: sha download=fail, ` +
        `mirrorPath=${mirrorPdfRemote.length > 0 ? mirrorPdfRemote : 'none'}`)
      // The meta artifact exists and names a PDF, but its bytes could not be
      // downloaded (provider throttling): a retry later should succeed, so
      // tell the caller rather than pretending the cloud holds nothing.
      if (expectedSha256.length > 0 || cloudReachable) {
        CloudSyncService.lastPdfFetchThrottled = true
      }
      hilog.warn(DOMAIN, TAG, 'ensureItemPdfReady: no readable PDF in cloud, web fallback')
      try {
        if (await fs.access(tmpPath)) await fs.unlink(tmpPath)
      } catch (_cleanupError) {
      }
      return ''
    }
    // Only a verified cloud-only attachment reaches this point.
    const hexId: string = await StorageService.generateHexId()
    const created: Attachment | null = await StorageService.saveFileToHexStorage(
      hexId, tmpPath, 'original.pdf', item.id, context)
    try {
      await fs.unlink(tmpPath)
    } catch (_cleanupError) {
    }
    if (created === null) return ''
    created.isPrimary = true
    try {
      created.promotionDigest = expectedSha256.toLowerCase()
      await DBHelper.insertAttachment(created, true, undefined, item.doi ?? '', undefined, false,
        async (): Promise<boolean> => {
          const path = StorageService.resolveAttachmentPath(created, context, true)
          return !!path && await StorageService.sha256File(path, true) === created.promotionDigest
        }, undefined, undefined, created.promotionDigest)
    } catch (insertError) {
      if (await DBHelper.queryAttachmentById(created.id) === null) {
        await StorageService.deleteAttachmentFiles(created, context)
      }
      hilog.warn(DOMAIN, TAG,
        `cloud-only attachment insert failed: ${(insertError as Error).message}`)
      return ''
    }
    PreferencesUtil.addCloudPdfPulledTotal(1)
    return StorageService.resolveAttachmentPath(created, context)
  }

  /** Remembered mirror category of the last successful probe: items were
   * uploaded grouped by category, so probing it first usually hits. */
  private static lastGoodMirrorCategory: Record<string, string> = {}
  private static mirrorSearches: Map<string, MirrorSearch> = new Map<string, MirrorSearch>()

  /**
   * Queue cloud files for background content download (Core File Kit).
   * Placeholders listed in the local cloud view carry no bytes until the
   * daemon delivers them or an explicit download is requested; batching the
   * request (≤400 URIs per call) hands the whole backlog to the system queue
   * at once instead of stalling on each file's materialization window.
   * Only meaningful for the Huawei provider; other providers return 0.
   */
  static async queueCloudFileDownloads(context: common.UIAbilityContext,
    client: CloudStorageClient, relativePaths: Array<string>): Promise<number> {
    if (!(client instanceof HuaweiCloudClient)) return 0
    const seen: Record<string, boolean> = {}
    const pendingPaths: Array<string> = []
    for (let i: number = 0; i < relativePaths.length; i++) {
      const rel: string = relativePaths[i]
      if (rel.length === 0 || seen[rel] === true) continue
      seen[rel] = true
      pendingPaths.push(rel)
    }
    if (pendingPaths.length === 0) return 0
    const hwClient: HuaweiCloudClient = client as HuaweiCloudClient
    let queued: number = 0
    // The installed SDK's start() accepts one URI per call (the batch array
    // overload arrives with API 20); queuing sequentially still hands every
    // file to the system's background download queue.
    for (let i: number = 0; i < pendingPaths.length; i++) {
      const fileUriStr: string = fileUri.getUriFromPath(hwClient.pathFor(pendingPaths[i]))
      try {
        const cache: cloudSync.CloudFileCache = new cloudSync.CloudFileCache()
        // Guard every enqueue with a timeout: one hung start() used to
        // stall the whole batch download (and the sync lock) indefinitely.
        const queuedOk: boolean = await HuaweiCloudClient.withTimeout<boolean>(
          cache.start(fileUriStr).then((): boolean => true), 10000, false)
        if (!queuedOk) {
          hilog.warn(DOMAIN, TAG,
            `download queue timed out for ${pendingPaths[i]} (10s), skipping`)
          continue
        }
        queued++
      } catch (e) {
        hilog.warn(DOMAIN, TAG,
          `download queue failed for ${pendingPaths[i]}: ${(e as Error).message}`)
      }
    }
    if (queued > 0) {
      hilog.info(DOMAIN, TAG,
        `queued ${queued.toString()} cloud file(s) for background download`)
    }
    return queued
  }

  /** Cloud directory usage for the maintenance UI. */
  /** Recent cloud-usage walk result. Every stat on the lazy cloud mount is
   * an IPC round-trip to the daemon, so walking 292 files on the UI thread
   * froze the dialog; the walk now runs on async fs (worker threads) and is
   * cached for a short window. */
  private static cloudUsageCacheInfo: CloudUsageInfo | null = null
  private static cloudUsageCacheAt: number = 0
  private static cloudUsageRoot: string = ''

  static async getCloudUsage(context: common.UIAbilityContext): Promise<CloudUsageInfo> {
    if (PreferencesUtil.getCloudProvider() !== 'huawei' || !context.cloudFileDir) return new CloudUsageInfo()
    const root: string = context.cloudFileDir + '/Citeora'
    const now: number = Date.now()
    if (CloudSyncService.cloudUsageRoot === root && CloudSyncService.cloudUsageCacheInfo !== null &&
      now - CloudSyncService.cloudUsageCacheAt < 15000) {
      return CloudSyncService.cloudUsageCacheInfo
    }
    const info: CloudUsageInfo = new CloudUsageInfo()
    await CloudSyncService.walkCloudUsage(root, info)
    CloudSyncService.cloudUsageRoot = root
    CloudSyncService.cloudUsageCacheInfo = info
    CloudSyncService.cloudUsageCacheAt = Date.now()
    return info
  }

  /** The restore population is not the downloader's capped retry queue.
   * Count every live article and check the same primary file as the reader.
   * Resolve only a small batch at a time to yield between file probes. */
  static async getRestoreStatus(context: common.UIAbilityContext): Promise<RestoreStatusInfo> {
    const info: RestoreStatusInfo = new RestoreStatusInfo()
    info.pdfsPulled = PreferencesUtil.getCloudPdfPulledTotal()
    if (PreferencesUtil.getCloudProvider() === 'huawei') {
      const usage: CloudUsageInfo = await CloudSyncService.getCloudUsage(context)
      info.deliveredFiles = usage.deliveredFiles
      info.deliveredBytes = usage.totalBytes
      info.archiveReady = usage.archiveReady
      info.objectsPdfReady = usage.objectsPdfReady
      info.objectsMetaReady = usage.objectsMetaReady
      info.mirrorFilesReady = usage.mirrorFilesReady
    }
    let cursor: number = 0
    while (true) {
      const page: Map<number, Attachment | null> = await DBHelper.queryLocalPdfStatusPage(cursor)
      if (!page.size) break
      const checks: Promise<boolean>[] = []
      for (const id of page.keys()) {
        if (id <= cursor) throw new Error('Invalid attachment page')
        cursor = id
        info.localItems++
        const row: Attachment | null = page.get(id) ?? null
        if (!row) {
          info.itemsWithoutPdf++
          continue
        }
        checks.push(CloudSyncService.localPdfReady(row, context))
        if (checks.length === 8) {
          for (const ready of await Promise.all(checks)) {
            if (!ready) info.itemsWithoutPdf++
          }
          checks.length = 0
        }
      }
      for (const ready of await Promise.all(checks)) {
        if (!ready) info.itemsWithoutPdf++
      }
    }
    return info
  }

  private static async localPdfReady(row: Attachment, context: common.UIAbilityContext): Promise<boolean> {
    if (row.mimeType !== 'application/pdf' && !row.fileName.toLowerCase().endsWith('.pdf')) return false
    try {
      const path: string = StorageService.resolveAttachmentPath(row, context)
      if (!path) return false
      const stat: fs.Stat = await fs.stat(path)
      return stat.isFile() && stat.size > 0
    } catch (_missing) {
      return false
    }
  }

  /**
   * Wait (bounded) for the system daemon to finish an upload/sync round.
   * Returns the verdict: 'completed' (a round finished), 'failed' (the
   * daemon reported an explicit failure state), or 'timeout' (no completion
   * within the window — the round may still be running, or may never run).
   * Per the file-sync contract, a completed copy into cloudFileDir is NOT
   * "on the cloud" until FileSync reports COMPLETED — waiting here closes
   * the "wrote locally but never uploaded" gap.
   */
  static async waitForFileSyncRound(timeoutMs: number, owner: CloudTaskSnapshot | null = null): Promise<string> {
    try {
      const fileSync: cloudSync.FileSync = new cloudSync.FileSync()
      const verdict: string = await new Promise<string>((resolve: (v: string) => void) => {
        let settled: boolean = false
        let started = false
        let timer: number = -1
        const finish: (v: string) => void = (v: string): void => {
          if (!settled) {
            settled = true
            if (timer !== -1) clearTimeout(timer)
            try {
              fileSync.off('progress')
            } catch (_e) {
            }
            resolve(v)
          }
        }
        fileSync.on('progress', (pg: cloudSync.SyncProgress) => {
          // A terminal status replayed by on() predates this FileSync request.
          if (!started || settled) return
          if (pg.state === cloudSync.SyncState.COMPLETED) {
            finish('completed')
            return
          }
          if (pg.state === cloudSync.SyncState.UPLOAD_FAILED ||
            pg.state === cloudSync.SyncState.DOWNLOAD_FAILED ||
            pg.state === cloudSync.SyncState.STOPPED) {
            if (owner && owner === CloudSyncService.activeTask && owner.provider === 'huawei') {
              const issue: CloudSyncFailure = { state: pg.state, error: pg.error ?? -1, step: owner.step }
              if (owner.step === 'zipVerify') owner.packageFailure = issue
              else owner.fileSyncFailure = issue
            }
            hilog.warn(DOMAIN, TAG,
              `file sync failure: state=${pg.state.toString()} error=${pg.error}`)
            finish('failed')
          }
        })
        if (!settled) {
          timer = setTimeout((): void => finish('timeout'), timeoutMs)
          try {
            started = true
            fileSync.start().catch((_e: Error) => finish('failed'))
          } catch (_startError) {
            finish('failed')
          }
        }
      })
      return verdict
    } catch (_e) {
      return 'failed'
    }
  }

  static async waitForFileSyncCompleted(timeoutMs: number, owner: CloudTaskSnapshot | null = null): Promise<boolean> {
    return (await CloudSyncService.waitForFileSyncRound(timeoutMs, owner)) === 'completed'
  }

  private static async walkCloudUsage(dir: string, info: CloudUsageInfo,
    prefix: string = ''): Promise<void> {
    let names: Array<string> = []
    try {
      // Async fs APIs run on worker threads; the sync variants block the
      // caller (the UI thread) for one daemon round-trip PER FILE.
      names = await fs.listFile(dir)
    } catch (_e) {
      return
    }
    for (let i: number = 0; i < names.length; i++) {
      const child: string = dir + '/' + names[i]
      let isDir: boolean = false
      let size: number = 0
      try {
        const stat: fs.Stat = await fs.stat(child)
        isDir = stat.isDirectory()
        size = stat.size
      } catch (_e) {
        continue
      }
      const relative: string = prefix + names[i]
      if (isDir) {
        await CloudSyncService.walkCloudUsage(child, info, relative + '/')
      } else {
        info.fileCount++
        if (size <= 0) continue
        info.deliveredFiles++
        info.totalBytes += size
        if (relative === CloudSyncService.ARCHIVE_FILE) info.archiveReady = true
        if (relative.startsWith(CloudSyncService.OBJECTS_DIR + '/pdf/')) info.objectsPdfReady++
        if (relative.startsWith(CloudSyncService.OBJECTS_DIR + '/meta/')) info.objectsMetaReady++
        if (!relative.startsWith(CloudSyncService.CONTROL_DIR + '/') &&
          !relative.startsWith('attachments/')) info.mirrorFilesReady++
      }
    }
  }

  /**
   * Maintenance: empty the app cloud directory and forget every local
   * sync-tracking record, so the next sync publishes ONE clean copy of the
   * current library. This is the sanctioned way to clear the duplicate
   * copies the daemon accumulates after data wipes — it never touches the
   * local library itself.
   */
  static async resetCloudData(context: common.UIAbilityContext,
    onStage: (stage: string) => void): Promise<void> {
    if (CloudSyncService.syncInProgress) throw new Error(CloudSyncService.busyMessage(context))
    // Provider changes, logout, and background uploads all observe this lock.
    CloudSyncService.syncInProgress = true
    try {
      await CloudSyncService.resetTarget(PreferencesUtil.cloudTargetPrefix(), onStage)
    } finally {
      CloudSyncService.syncInProgress = false
    }
  }

  private static async resetTarget(target: string, onStage: (stage: string) => void): Promise<void> {
    CloudSyncService.clearTaskReport()
    const client: CloudStorageClient = CloudSyncService.clientFromConfig()
    if (client instanceof HuaweiCloudClient) {
      onStage('清空云端文件')
      await client.deleteAllContents((removed: number): void => {
        onStage(`已清理云端文件 ${removed} 个…`)
      })
      // Let the daemon PROCESS the deletions before anything re-uploads.
      // Uploading into not-yet-deleted space is what creates Citeora(1)/
      // library(1).citeora conflict copies.
      await CloudSyncService.syncProviderTransport()
      const propagated: boolean = await CloudSyncService.waitForFileSyncCompleted(60000)
      onStage(propagated ? '云端已清空，开始上传干净数据…' :
        '删除仍在后台传播，稍候开始上传…')
      if (!propagated) {
        await new Promise<void>((resolve: () => void) => setTimeout(resolve, 15000))
      }
    }
    onStage('清除同步记录')
    await DBHelper.deleteCloudSyncObjectsForTarget(target)
    if (target !== PreferencesUtil.cloudTargetPrefix()) {
      throw new Error('Cloud destination changed during reset')
    }
    CloudSyncService.zipDownloadCursor.forEach((_offset: number, key: string): void => {
      if (key.startsWith(target)) CloudSyncService.zipDownloadCursor.delete(key)
    })
    CloudSyncService.zipUploadCursor.forEach((_offset: number, key: string): void => {
      if (key.startsWith(target)) CloudSyncService.zipUploadCursor.delete(key)
    })
    CloudSyncService.pendingZipMerges.forEach((_merge: SplitZipMerge, key: string): void => {
      if (key.startsWith(target)) CloudSyncService.pendingZipMerges.delete(key)
    })
    CloudSyncService.pendingZipReads.forEach((_read: WebDavResponse, key: string): void => {
      if (key.startsWith(target)) CloudSyncService.pendingZipReads.delete(key)
    })
    for (const key of Array.from(CloudSyncService.splitDownloads.keys())) {
      if (key.startsWith(target)) await CloudSyncService.discardSplitDownload(key)
    }
    CloudSyncService.zipRetry.forEach((_digest: string, key: string): void => {
      if (key.startsWith(target)) CloudSyncService.zipRetry.delete(key)
    })
    CloudSyncService.pendingMigrations.delete(target)
    CloudSyncService.mirrorContinuation.delete(target)
    CloudSyncService.rootProbeDepth.delete(target)
    CloudSyncService.mirrorSearches.clear()
    CloudSyncService.mirrorRanges.delete(target)
    CloudSyncService.unrecordedMirrorWrites.forEach((_record: MirrorUploadRecord, key: string): void => {
      if (key.startsWith(target)) CloudSyncService.unrecordedMirrorWrites.delete(key)
    })
    PreferencesUtil.setCloudMirrorIndex('')
    PreferencesUtil.setCloudRemoteEtag('')
    PreferencesUtil.setCloudPushedSha('')
    PreferencesUtil.setCloudLastSuccess(0, '')
    PreferencesUtil.setCloudWeeklyBackupAt(0)
    PreferencesUtil.setCloudMirrorScanAt(0)
    // Allow daemon deletions to settle before the next automatic sync.
    const resumeAt: number = Date.now() + 5 * 60 * 1000
    PreferencesUtil.setCloudPullBlockedUntil(resumeAt)
    PreferencesUtil.setCloudPushBlockedUntil(resumeAt)
  }

  /**
   * Locate a visible-mirror PDF purely from its content hash:
   *   <category>/<sha16>[-<owner hash>]/<attachment file name>
   * The attachment file name is only recorded inside the folder's
   * metadata.json, so a probe of that fixed name identifies the folder.
   * Probe order: (1) the item's own primary category path — the receiving
   * device knows it from the metadata archive, even for deep paths; (2) the
   * cached last-good category and the enumerable root categories; (3) one
   * level deeper under each root category (fresh per search) for
   * items whose folder sits below a renamed or locale-dependent root.
   * Returns the remote PDF path ('' when not found).
   */
  private static async discoverMirrorPdf(client: CloudStorageClient,
    sha256: string, preferredCategoryPath: string = '', lookup?: MirrorLookupState): Promise<string> {
    if (sha256.length < 16) return ''
    const sha16: string = sha256.substring(0, 16).toLowerCase()
    const target: string = PreferencesUtil.cloudTargetPrefix()
    const key: string = JSON.stringify([target, preferredCategoryPath, sha256])
    const suspended: Map<string, MirrorSearch> = CloudSyncService.mirrorSearches
    const search: MirrorSearch = suspended.get(key) ?? new MirrorSearch()
    suspended.delete(key)
    const pause = (): string => {
      if (lookup) lookup.paused = true
      if (client instanceof WebDavClient) {
        if (suspended.size >= 16) suspended.delete(Array.from(suspended.keys())[0])
        suspended.set(key, search)
      }
      return ''
    }
    if (!search.pending.length && !search.fallback.length) {
      search.pending.push({ category: '', folder: '', depth: 0 })
      if (preferredCategoryPath) {
        search.pending.push({ category: preferredCategoryPath, folder: '', depth: preferredCategoryPath.includes('/') ? 2 : 1 })
        search.pending.push({ category: preferredCategoryPath, folder: sha16, depth: 0 })
      }
    }
    // A continuation is private to one provider, digest and preferred
    // path. Completed searches never retain a positive or negative listing.
    while (search.pending.length || search.fallback.length) {
      if (CloudSyncService.requestBudgetExhausted(client)) return pause()
      const stack: MirrorSearchStep[] = search.pending.length ? search.pending : search.fallback
      const step: MirrorSearchStep = stack[stack.length - 1]
      const category: string = step.category
      if (step.folder) {
        const path: string | null = await CloudSyncService.probeMirrorPdf(client, category, step.folder, sha256)
        if (path === null) return pause()
        if (path.length > 0 && CloudSyncService.requestBudgetExhausted(client)) return pause()
        if (path.length > 0) return path
        stack.pop()
        continue
      }
      const paths: string[] | null = await CloudSyncService.mirrorSubCategories(client, category)
      if (paths === null) return pause()
      stack.pop()
      if (!category) {
        const last: string = CloudSyncService.lastGoodMirrorCategory[target] ?? ''
        const roots: string[] = Array.from(new Set<string>((last ? [last] : []).concat(paths)))
          .filter((name: string): boolean => name !== preferredCategoryPath)
        for (let i: number = roots.length - 1; i >= 0; i--) {
          search.pending.push({ category: roots[i], folder: '', depth: roots[i].includes('/') ? 2 : 1 })
        }
        for (let i: number = roots.length - 1; i >= 0; i--) {
          search.pending.push({ category: roots[i], folder: sha16, depth: 0 })
        }
        continue
      }
      // Hash-shaped names are usually content folders, but they are
      // legal category names too. Examine them after ordinary categories.
      if (step.depth === 1) {
        for (let i: number = paths.length - 1; i >= 0; i--) {
          const child: string = paths[i]
          if (child === preferredCategoryPath) continue
          if (/\/[a-f0-9]{16}(-[a-f0-9]{16})?$/.test(child)) {
            search.fallback.push({ category: child, folder: '', depth: 2 })
            search.fallback.push({ category: child, folder: sha16, depth: 0 })
          } else {
            search.pending.push({ category: child, folder: '', depth: 2 })
            search.pending.push({ category: child, folder: sha16, depth: 0 })
          }
        }
      }
      for (let i: number = paths.length - 1; i >= 0; i--) {
        const folder: string = paths[i].substring(category.length + 1)
        if (folder.startsWith(sha16 + '-') && /^[a-f0-9]{16}$/.test(folder.substring(17))) {
          search.pending.push({ category: category, folder: folder, depth: 0 })
        }
      }
    }
    return ''
  }

  /** null stops discovery on throttling, while an empty path is a miss. */
  private static async probeMirrorPdf(client: CloudStorageClient,
    categoryPath: string, folder: string, sha256: string): Promise<string | null> {
    const metaPath: string = categoryPath + '/' + folder + '/metadata.json'
    const meta: WebDavResponse | null = await client.getText(
      CloudSyncService.remotePath(metaPath))
    if (meta?.budgetPaused || meta?.status === 429 || meta?.status === 503) return null
    if (meta === null || !meta.ok || meta.bodyText.length === 0) return ''
    const descriptor: SingleItemArchiveDescriptor | null =
      LibraryTransferService.describeSingleItemArchive(meta.bodyText)
    if (descriptor === null || descriptor.attachmentRelativePath.length === 0) return ''
    const digest: string = (descriptor.attachmentSha256 ?? '').toLowerCase()
    if ((folder.length > 16 || digest.length > 0) && digest !== sha256.toLowerCase()) return ''
    const slash: number = descriptor.attachmentRelativePath.lastIndexOf('/')
    const pdfName: string = slash >= 0 ?
      descriptor.attachmentRelativePath.substring(slash + 1) :
      descriptor.attachmentRelativePath
    if (pdfName.length === 0 || !pdfName.toLowerCase().endsWith('.pdf')) return ''
    CloudSyncService.lastGoodMirrorCategory[PreferencesUtil.cloudTargetPrefix()] = categoryPath
    return categoryPath + '/' + folder + '/' + pdfName
  }

  private static async mirrorSubCategories(client: CloudStorageClient,
    categoryPath: string): Promise<string[] | null> {
    if (CloudSyncService.requestBudgetExhausted(client)) return null
    const subs: Array<string> = []
    const listing: WebDavListResult = await client.listCollection(
      CloudSyncService.remotePath(categoryPath))
    if (listing.status === 429 || listing.status === 503 ||
      listing.backoffStatus === 429 || listing.backoffStatus === 503) return null
    if (!listing.ok) return subs
    for (let i: number = 0; i < listing.entries.length; i++) {
      const entry: WebDavEntry = listing.entries[i]
      if (!entry.isCollection || entry.name.startsWith('.') ||
        entry.name === CloudSyncService.CONTROL_DIR) continue
      subs.push(categoryPath ? categoryPath + '/' + entry.name : entry.name)
    }
    return subs
  }

  /**
   * Background catch-up for cloud-only PDFs: for every item that has no
   * local attachment, first try the mirror-tree path recorded by the visible
   * scan (independent of the meta artifacts), then fall back to the per-item
   * meta artifact lookup and sha-based discovery. Items that already hold a
   * local PDF are never touched, items whose cloud probe found nothing are
   * marked 'absent' for 24h so they are not re-probed on every sync, and any
   * provider throttle aborts the whole sweep (it resumes on a later sync).
   * Returns the number of PDFs pulled.
   */
  static async sweepMissingCloudPdfs(context: common.UIAbilityContext,
    client: CloudStorageClient, maxDownloads: number,
    onProgress: (stage: string) => void = (_s: string): void => {}, selected?: number[]): Promise<number> {
    if (!PreferencesUtil.isCloudSyncConfigured()) return 0
    const probeCutoff: number = Date.now() - 24 * 60 * 60 * 1000
    // Probe the whole missing-PDF population in one pass (cap 500): the
    // daemon delivers files in its own order, so restricting the window to
    // the newest items starves exactly the ones that are already ready.
    // The legacy mirror and item ZIP are independent channels. A missing
    // metadata file must not suppress an available ZIP on the same pass.
    const absentPrefix: string = CloudSyncService.dbRemotePath('absent|mirror|')
    const items: Array<LiteratureItem> = selected ? await CloudSyncService.activeCandidates(selected) :
      await DBHelper.queryLiteratureItemsWithoutPdf(500, probeCutoff, absentPrefix, CloudSyncService.itemIdentityKey, false)
    if (selected && !items.length) return 0
    hilog.info(DOMAIN, TAG, `pdf sweep: candidates=${items.length} max=${maxDownloads}`)
    let pulled: number = 0
    let probed: number = 0
    const workDir: string = context.cacheDir + '/citeora-pdf-sweep'
    await CloudSyncService.ensureDirectory(workDir)
    const collections: Array<Collection> = await DBHelper.queryAllCollections()
    const unsortedName: string = I18nUtil.getString(context,
      $r('app.string.cloud_mirror_unsorted').id)
    // Cloud files this sweep wanted but the local view has not materialized
    // yet; handed to the system batch downloader at the end of the pass.
    const queuedDownloads: Array<string> = []
    let checked: number = 0
    CloudSyncService.phase('pdfSweep', 0, items.length)
    for (let i: number = 0; i < items.length && pulled < maxDownloads; i++) {
      if (CloudSyncService.requestBudgetExhausted(client)) {
        hilog.info(DOMAIN, TAG, 'pdf sweep paused: request budget')
        break
      }
      const item: LiteratureItem = items[i]
      CloudSyncService.phase('pdfSweep', i, items.length, item.title)
      checked = i + 1
      const itemKey: string = await CloudSyncService.identityKeyFor(item)
      if (itemKey.length === 0) continue
      const tmpPath: string = workDir + '/sweep-' + Date.now().toString() + '.pdf'
      // Mirror-first: the recorded mirror path downloads WITHOUT the meta
      // probe below. Gating it on the meta artifact was a dead end — the
      // meta file may not be materialized on the lazy cloud mount (or was
      // never uploaded by older builds) while the mirror PDF itself is
      // listed and readable.
      let downloaded: boolean = false
      let expectedSha256: string = ''
      let rawName: string = ''
      let preferredCategory: string = ''
      const mirrorPdf: string = CloudSyncService.stripDbRemotePath(
        await DBHelper.queryCloudSyncPdfPathByItem(item.id, PreferencesUtil.cloudTargetPrefix()))
      let verifiedPath: string = ''
      if (mirrorPdf) {
        expectedSha256 = await DBHelper.queryMirrorDigest(item.id, itemKey, CloudSyncService.dbRemotePath(mirrorPdf))
      }
      if (mirrorPdf && /^[a-f0-9]{64}$/i.test(expectedSha256)) {
        downloaded = await CloudSyncService.downloadArchiveTo(client, CloudSyncService.remotePath(mirrorPdf), tmpPath)
        if (!downloaded && client instanceof HuaweiCloudClient) {
          // The daemon truncates long file names on delivery: the content is
          // in the sha16 folder under a shortened name. Take the .pdf that is
          // actually there and re-point this item's record at it.
          const folder: string = mirrorPdf.substring(0, mirrorPdf.lastIndexOf('/'))
          const alt: string = await client.findPdfInFolder(CloudSyncService.remotePath(folder))
          if (alt.length > 0) {
            downloaded = await CloudSyncService.downloadArchiveTo(client, alt, tmpPath)
            if (downloaded) {
              verifiedPath = alt.substring(CloudSyncService.remotePath('').length)
            }
          }
        }
        if (!downloaded) {
          queuedDownloads.push(CloudSyncService.remotePath(mirrorPdf))
        }
      }
      if (!downloaded) {
        let metaResponse: WebDavResponse | null = null
        try {
          metaResponse = await CloudSyncService.readItemMetadata(client, item, itemKey)
        } catch (metaError) {
          hilog.warn(DOMAIN, TAG, `pdf sweep meta failed: ${(metaError as Error).message}`)
          break
        }
        probed++
        onProgress(`正在核对云端文献 (${probed}/${items.length})…`)
        if (metaResponse === null) {
          // No cloud artifact for this item — skip re-probing for 24h. The
          // marker exists for WebDAV request budgets; on the Huawei provider a
          // null read is usually daemon flakiness, and the local probe is free,
          // so never blacklist an item there.
          if (PreferencesUtil.getCloudProvider() !== 'huawei') {
            const key: string = absentPrefix + item.id.toString()
            await DBHelper.upsertCloudSyncObject(key, item.id, itemKey, '', '', key, '', 0, 'absent')
          }
          continue
        }
        if (!metaResponse.ok) {
          // One unreadable meta artifact must not abort the whole sweep: on the
          // lazy cloud mount single files flake while the rest read fine. Skip
          // this item; a genuine 409 quota block still backs off globally.
          hilog.warn(DOMAIN, TAG,
            `pdf sweep skipped: meta HTTP ${metaResponse.status} for item ${item.id}`)
          if (metaResponse.status === 409) {
            const until: number = Date.now() + 10 * 60 * 1000
            PreferencesUtil.setCloudPullBlockedUntil(until)
            PreferencesUtil.setCloudPushBlockedUntil(until)
            break
          }
          continue
        }
        const descriptor: SingleItemArchiveDescriptor | null =
          LibraryTransferService.describeSingleItemArchive(metaResponse.bodyText)
        if (!descriptor || descriptor.isPrimary === false || !await CloudSyncService.matchesRestoredMetadata(metaResponse.bodyText, itemKey, item) ||
          !/^[a-f0-9]{64}$/i.test(descriptor.attachmentSha256)) continue
        expectedSha256 = descriptor.attachmentSha256
        rawName = descriptor.title.length > 0 ? descriptor.title : ''
        const collectionIds: Array<number> =
          await DBHelper.queryCollectionIdsByArticleId(item.id)
        preferredCategory = StorageService.getPrimaryCollectionRelativePath(
          collectionIds, collections, unsortedName)
        const lookup: MirrorLookupState = { paused: false }
        const discoveredPath: string = await CloudSyncService.discoverMirrorPdf(
          client, expectedSha256, preferredCategory, lookup)
        if (lookup.paused) break
        if (discoveredPath.length > 0) {
          downloaded = await CloudSyncService.downloadArchiveTo(client, CloudSyncService.remotePath(discoveredPath), tmpPath)
          if (!downloaded && client instanceof HuaweiCloudClient) {
            const folder: string = discoveredPath.substring(0, discoveredPath.lastIndexOf('/'))
            const alt: string = await client.findPdfInFolder(CloudSyncService.remotePath(folder))
            if (alt.length > 0) {
              downloaded = await CloudSyncService.downloadArchiveTo(client, alt, tmpPath)
            }
          }
          if (!downloaded) {
            queuedDownloads.push(CloudSyncService.remotePath(discoveredPath))
          }
          if (downloaded) verifiedPath = discoveredPath
        }
        if (!downloaded) {
          // Legacy channel (pre single-copy scheme): already-materialized
          // objects copies from earlier uploads. Huawei lazy mount: most
          // copies materialize locally over successive daemon rounds and
          // on-demand downloads cannot be forced (the file service rejects
          // the request), so a cheap local existence check skips items whose
          // copy has not been delivered yet instead of stalling on each.
          const legacyPath: string = CloudSyncService.remotePath(CloudSyncService.pdfPathFor(expectedSha256))
          if (client instanceof HuaweiCloudClient) {
            if (!(await client.isMaterialized(legacyPath))) {
              // Listed in the cloud view but content not delivered yet (the
              // 0-byte placeholder passes existence checks) — queue it for
              // the batch downloader instead of dropping it.
              queuedDownloads.push(legacyPath)
              continue
            }
          }
          downloaded = await CloudSyncService.downloadArchiveTo(
            client, legacyPath, tmpPath)
        }
      }
      if (!downloaded) {
        // This item's PDF is absent from the cloud (or not yet materialized);
        // other items are independent, so keep sweeping. The reason fields
        // make the failing gate obvious in the device log.
        hilog.warn(DOMAIN, TAG, `pdf sweep download failed for item ${item.id} ` +
          `(mirrorPath=${mirrorPdf.length > 0 ? 'recorded' : 'none'}, ` +
          `metaSha=${expectedSha256.length > 0 ? 'present' : 'missing'}, ` +
          `category=${preferredCategory.length > 0 ? preferredCategory : 'unknown'})`)
        continue
      }
      // Background downloads follow the same verification rules as opening a
      // cloud-only item. A stale path alone cannot establish file identity.
      try {
        if ((await fs.stat(tmpPath)).size <= 100 || await StorageService.sha256File(tmpPath) !== expectedSha256.toLowerCase()) {
          throw new Error('Unverified mirror attachment')
        }
        const owner: LiteratureItem | null = await DBHelper.queryActiveLiteratureItemById(item.id)
        if (!owner || await CloudSyncService.identityKeyFor(owner) !== itemKey) throw new Error('Mirror owner changed')
      } catch (verificationError) {
        hilog.warn(DOMAIN, TAG, 'Skipping mirror: ' + (verificationError as Error).message)
        try {
          await fs.unlink(tmpPath)
        } catch (_cleanupError) {
        }
        continue
      }
      // Place the bytes as this item's first local attachment.
      const hexId: string = await StorageService.generateHexId()
      const baseName: string = rawName.length > 0 ? rawName :
        (item.title.length > 0 ? item.title : 'original')
      const fileName: string =
        baseName.replace(/[\\\/:*?"<>|]/g, '_').trim().substring(0, 120) + '.pdf'
      const created: Attachment | null = await StorageService.saveFileToHexStorage(
        hexId, tmpPath, fileName, item.id, context)
      try {
        await fs.unlink(tmpPath)
      } catch (_cleanupError) {
      }
      if (created === null) continue
      created.isPrimary = true
      try {
        created.promotionDigest = expectedSha256.toLowerCase()
        await DBHelper.insertAttachment(created, true, undefined, item.doi ?? '', undefined, false,
          async (): Promise<boolean> => {
            const path = StorageService.resolveAttachmentPath(created, context, true)
            return !!path && await StorageService.sha256File(path, true) === created.promotionDigest
          }, undefined, undefined, created.promotionDigest)
      } catch (insertError) {
        if (await DBHelper.queryAttachmentById(created.id) === null) {
          await StorageService.deleteAttachmentFiles(created, context)
        }
        hilog.warn(DOMAIN, TAG,
          `pdf sweep attach failed: ${(insertError as Error).message}`)
        continue
      }
      if (verifiedPath) {
        try {
          const path: string = CloudSyncService.dbRemotePath(verifiedPath)
          await DBHelper.upsertCloudSyncObject(path, item.id, itemKey, '', '', path,
            expectedSha256, item.dateModified, 'synced')
        } catch (cacheError) {
          hilog.warn(DOMAIN, TAG, 'Cannot remember verified mirror: ' + (cacheError as Error).message)
        }
      }
      pulled++
      CloudSyncService.notifyPulledPdfs(1)
    }
    CloudSyncService.phase('pdfSweep', checked, items.length)
    if (probed > 0 || pulled > 0) {
      hilog.info(DOMAIN, TAG,
        `pdf sweep: probed=${probed} pulled=${pulled} queued=${queuedDownloads.length} (max=${maxDownloads})`)
    }
    // Actively hand the not-yet-materialized PDFs to the system batch
    // downloader instead of waiting for the daemon's own schedule — idle
    // sweeps are what made the pull progress look stalled. Capped at 40
    // entries per pass (FileSync has limited concurrency; the shared
    // request budget guards above stay in charge) and Huawei-only, exactly
    // like the item-zip channel's tail call.
    if (queuedDownloads.length > 0 && client instanceof HuaweiCloudClient) {
      const batch: Array<string> = queuedDownloads.slice(0, 40)
      const requested: number = await CloudSyncService.queueCloudFileDownloads(
        context, client, batch)
      hilog.info(DOMAIN, TAG,
        `pdf sweep batch download requested: ${requested.toString()} of ` +
        `${batch.length.toString()} (pass total ${queuedDownloads.length.toString()})`)
    }
    return pulled
  }

  /** The app-open shortcut must not strand an earlier attachment transfer.
   * Reading position is not a sync trigger. It travels with the next catalog. */
  static async hasAutoCloudWork(scope: string): Promise<boolean> {
    if (CloudSyncService.pendingPublication?.target === scope || !PreferencesUtil.getCloudPushedSha()) return true
    if ((PreferencesUtil.getPendingCloudCatalog?.(scope) ?? 0) !== 0) return true
    const work = await DBHelper.cloudAutoWork(scope)
    if (work.hasChanges || work.uploadIds.length || work.identityIds.length ||
      work.downloadIds.length || work.remoteIds.length) return true
    return !!await DBHelper.archiveHint('cloudAuto.v1.' + scope)
  }

  private static async autoPlan(scope: string, catalog: boolean): Promise<AutoSyncPlan> {
    const work = await DBHelper.cloudAutoWork(scope)
    const plan = new AutoSyncPlan(scope, work, catalog || CloudSyncService.pendingPublication?.target === scope)
    plan.saved = await DBHelper.archiveHint('cloudAuto.v1.' + scope)
    if (plan.saved) {
      let state: AutoSyncHints
      try {
        state = JSON.parse(plan.saved) as AutoSyncHints
        if (!state || !Array.isArray(state.legacy) || !Array.isArray(state.retry)) throw new Error('Invalid queue')
      } catch (_damaged) {
        // The journal, committed PDF versions and receipts are authoritative.
        // Re-read the remote catalog before replacing any damaged cursor.
        plan.rebuildHints = true
        plan.catalog = true
        return plan
      }
      for (const id of state.legacy) if (Number.isSafeInteger(id) && id > 0) plan.legacy.add(id)
      for (const id of state.retry) if (Number.isSafeInteger(id) && id > 0) plan.dirty.add(id)
      if (Number.isSafeInteger(state.cursor) && state.cursor > 0) plan.cursor = state.cursor
      if (state.unchecked && Number.isSafeInteger(state.unchecked) && state.unchecked > 0) {
        plan.unchecked = state.unchecked
      }
    }
    return plan
  }

  private static async saveAutoPlan(plan: AutoSyncPlan): Promise<void> {
    if (plan.scope !== PreferencesUtil.cloudTargetPrefix()) throw new Error('Cloud target changed')
    const hints: AutoSyncHints = {
      legacy: Array.from(plan.legacy), retry: Array.from(plan.dirty), cursor: plan.cursor, unchecked: plan.unchecked
    }
    const text = hints.legacy.length || hints.retry.length || hints.cursor ? JSON.stringify(hints) : ''
    if (text === plan.saved) return
    await DBHelper.saveCloudAutoHints(plan.scope, text)
    plan.saved = text
  }

  /** Retire only the upload hints proven by this complete manual pass. A
   * different queue, a delayed download or a later edit keeps its own work. */
  private static async retireManualRetries(scope: string, batch: ManualUploadRetries): Promise<void> {
    if (!batch.confirmed.size || scope !== PreferencesUtil.cloudTargetPrefix() ||
      CloudSyncService.activeTask?.files.length || CloudSyncService.activeTask?.downloadRequests) return
    try {
      const hints = JSON.parse(batch.saved) as AutoSyncHints
      if (!hints || !Array.isArray(hints.retry) || !Array.isArray(hints.legacy)) return
      const remaining = hints.retry.filter((id: number): boolean => !batch.confirmed.has(id))
      if (remaining.length === hints.retry.length) return
      if (await DBHelper.archiveHint('cloudAuto.v1.' + scope) !== batch.saved ||
        scope !== PreferencesUtil.cloudTargetPrefix()) return
      hints.retry = remaining
      const text = remaining.length || hints.legacy.length || hints.cursor || hints.unchecked ? JSON.stringify(hints) : ''
      await DBHelper.saveCloudAutoHints(scope, text)
    } catch (_unavailable) {
      // Keeping the original hints costs another check but loses no transfer.
      hilog.warn(DOMAIN, TAG, 'Could not retire prior automatic upload hints')
    }
  }

  /** A merge assigns local IDs. Never use the sender's row numbers, or
   * treat a successful match of unchanged metadata as an attachment change. */
  private static async afterAutoMerge(plan: AutoSyncPlan, result: LibraryTransferResult): Promise<void> {
    const updated = await DBHelper.cloudAutoWork(plan.scope)
    plan.downloads = new Set<number>(updated.downloadIds)
    plan.olderCopies = new Set<number>(updated.remoteIds)
    for (const id of result.cloudPdfIds ?? []) {
      if (!plan.downloads.has(id) && !plan.olderCopies.has(id)) plan.legacy.add(id)
    }
    await CloudSyncService.saveAutoPlan(plan)
  }

  // An edit to a publication can change its cloud address. Compare the key
  // against the scoped receipt before opening any file or touching a ZIP.
  private static async selectAutoUploads(plan: AutoSyncPlan, snapshot: LibraryTransferResult): Promise<number[]> {
    for (const id of plan.identity) {
      if (plan.dirty.has(id)) continue
      const item = await DBHelper.queryActiveLiteratureItemById(id)
      if (!item || item.deletedAt) continue
      const key = await CloudSyncService.identityKeyFor(item)
      const proof = snapshot.cloudOriginals?.get(id)
      const path = proof ? await CloudSyncService.preservedName(key, proof.split(':')[0], proof) :
        await CloudSyncService.itemZipName(key)
      const receipt = path ? await DBHelper.queryZipReceipt(plan.scope + path) : null
      if (!receipt || receipt.itemId !== id || receipt.itemKey !== key) plan.dirty.add(id)
    }
    // Do not overwrite an incoming revision with an older local attachment.
    const selected: number[] = []
    for (const id of plan.dirty) {
      if (!plan.olderCopies.has(id) && !plan.downloads.has(id)) selected.push(id)
    }
    return selected
  }

  private static async pullAutoPdfs(plan: AutoSyncPlan, context: common.UIAbilityContext,
    client: CloudStorageClient, result: CloudSyncResult): Promise<void> {
    if (plan.scope !== PreferencesUtil.cloudTargetPrefix()) throw new Error('Cloud target changed')
    // A legacy manifest can name a PDF without a version. Only these items
    // need mirror discovery. Modern versions must match the promised digest.
    if (plan.legacy.size) {
      const candidates = Array.from(plan.legacy).filter((id: number): boolean =>
        !plan.downloads.has(id) && !plan.olderCopies.has(id))
      plan.legacy = new Set<number>(await DBHelper.filterLegacyCloudDownloads(candidates))
    }
    const all = Array.from(new Set<number>(Array.from(plan.downloads).concat(
      Array.from(plan.olderCopies), Array.from(plan.legacy))))
    if (!all.length) {
      plan.cursor = 0
      plan.unchecked = 0
      plan.pending = false
      return
    }
    const start = Math.max(0, all.indexOf(plan.cursor))
    const remaining = Math.min(all.length, plan.unchecked || all.length)
    const batch = all.slice(start).concat(all.slice(0, start)).slice(0, Math.min(10, remaining))
    plan.cursor = all.length > batch.length ? all[(start + batch.length) % all.length] : 0
    plan.pending = true
    await CloudSyncService.saveAutoPlan(plan)
    const received = new Set<number>()
    try {
      const legacy = batch.filter((id: number): boolean => plan.legacy.has(id))
      if (legacy.length && client instanceof HuaweiCloudClient && !CloudSyncService.requestBudgetExhausted(client)) {
        const count = await CloudSyncService.sweepMissingCloudPdfs(context, client, legacy.length,
          (_text: string): void => {}, legacy)
        if (count > 0) {
          result.changed = true
          for (const id of legacy) if ((await DBHelper.queryAttachmentsByItemId(id)).length) received.add(id)
        }
      }
      const wanted = batch.filter((id: number): boolean => !received.has(id))
      if (plan.scope !== PreferencesUtil.cloudTargetPrefix()) throw new Error('Cloud target changed')
      if (wanted.length && !CloudSyncService.requestBudgetExhausted(client)) {
        const pulled = await CloudSyncService.downloadItemZips(context, client, wanted.length, undefined,
          0, wanted, received)
        if (pulled > 0) result.changed = true
      }
    } finally {
      // The file may have arrived while a newer version was being delivered.
      // Only the committed version queue can retire a promised digest.
      if (received.size > 0) {
        const remaining = await DBHelper.cloudAutoWork(plan.scope)
        const outstanding = new Set<number>(remaining.downloadIds.concat(remaining.remoteIds))
        for (const id of outstanding) received.delete(id)
      }
      for (const id of received) {
        plan.legacy.delete(id)
        plan.olderCopies.delete(id)
        plan.downloads.delete(id)
      }
      plan.pending = received.size < all.length
      // A missing first page must not starve later files. Visit one complete
      // cycle, then back off if nothing arrived instead of spinning forever.
      plan.unchecked = received.size ? 0 : remaining - batch.length
      result.scanningOnly = !received.size && plan.unchecked > 0
      plan.progressed = (received.size > 0 || plan.unchecked > 0) && !CloudSyncService.requestBudgetExhausted(client)
      if (!plan.pending) plan.cursor = 0
      await CloudSyncService.saveAutoPlan(plan)
    }
  }

  private static awaitingPdfsText(plan: AutoSyncPlan): string {
    const count = plan.legacy.size + plan.downloads.size + plan.olderCopies.size
    return CloudSyncService.feedbackInChinese() ? '还有 ' + count + ' 篇文献等待接收 PDF，已保留下载任务。' :
      count + ' references are awaiting PDFs. Downloads will resume.'
  }

  private static async exportCatalog(path: string, context: common.UIAbilityContext,
    plan?: AutoSyncPlan): Promise<LibraryTransferResult> {
    // The cloud catalog is a replacement snapshot. Filtering its rows would
    // lose unchanged references, annotations and deletion records on a new device.
    return plan ? LibraryTransferService.exportAutoLibraryFile(path, context, CloudSyncService.exportProgress, plan.dirty) :
      LibraryTransferService.exportLibraryFile(path, context, 0, false, true, CloudSyncService.exportProgress)
  }

  // A preserved ZIP is bound to the entire set of files. Never publish
  // a different pointer over the remote offer on an already occupied row.
  private static verifyOriginalOffers(offers: Map<number, string> | undefined,
    snapshot: LibraryTransferResult): void {
    if (!offers?.size) return
    for (const id of offers.keys()) {
      if (snapshot.cloudPendingOriginals?.has(id) || snapshot.cloudOriginals?.get(id) === offers.get(id)) continue
      throw new Error(CloudSyncService.feedbackInChinese() ?
        '云端原件与本机已有附件不一致。已保留两端文件并暂停提交，请先核对原件。' :
        'A cloud original differs from the local attachments. Both copies were kept. Review the original before syncing.')
    }
  }

  private static async confirmedMergeTime(scope: string, digest: string): Promise<number> {
    if (!/^[0-9a-f]{64}$/.test(digest) || !DBHelper.archiveHint) return 0
    try {
      const parts: string[] = (await DBHelper.archiveHint('cloudMerged.v1.' + scope)).split(':')
      const time = Number(parts[2])
      const count = Number(parts[3])
      if (parts.length !== 4 || parts[0] !== digest || !/^[0-9a-f]{64}$/.test(parts[1]) ||
        parts[1] !== PreferencesUtil.getCloudPushedSha() || !Number.isSafeInteger(time) || time <= 0 ||
        Date.now() < time || Date.now() - time >= 6 * 60 * 60 * 1000 ||
        !Number.isSafeInteger(count) || count <= 0 || await DBHelper.queryLocalArticleCount() < count) return 0
      return time
    } catch (_noReceipt) {
      return 0
    }
  }

  // Always verify the Huawei archive bytes. Only a completed publication
  // in this same database can avoid replaying its unchanged merge.
  // Export still includes all local edits and the ZIP queue runs independently.
  static async uploadArchive(context: common.UIAbilityContext,
    onStage: (stage: ResourceStr) => void,
    verifyMirror: boolean = true,
    longWait: boolean = false, choices: OrganizationDecision[] = [],
    catalogDirty: boolean = false): Promise<CloudSyncResult> {
    const result: CloudSyncResult = new CloudSyncResult()
    // A foreground review owns the visible task snapshot. Leave its exact
    // choices intact until confirmed, minimized or the account is switched.
    if (!verifyMirror) {
      try {
        const review = AppStorage.get<CloudTaskSnapshot>('cloudTaskSnapshot')
        if (AppStorage.get<boolean>('cloudTaskOpen') && review?.ended &&
          (review.canCheck || review.conflicts?.length || review.files?.length) &&
          review.target === PreferencesUtil.cloudTargetPrefix()) {
          result.deferred = true
          result.message = CloudSyncService.busyMessage(context)
          return result
        }
      } catch (_headless) {
        // No visible overlay in a background ability.
      }
    }
    if (CloudSyncService.syncInProgress) {
      result.message = CloudSyncService.busyMessage(context)
      return result
    }
    CloudSyncService.syncInProgress = true
    const syncStartedAt: number = Date.now()
    try {
      const migrationScope: string = PreferencesUtil.cloudTargetPrefix()
      const catalogRevision = PreferencesUtil.getPendingCloudCatalog?.(migrationScope) ?? 0
      let plan: AutoSyncPlan | undefined = undefined
      if (!verifyMirror && typeof DBHelper.cloudAutoWork === 'function') {
        try {
          plan = await CloudSyncService.autoPlan(migrationScope, catalogDirty || catalogRevision !== 0)
        } catch (_unavailable) {
          if (migrationScope !== PreferencesUtil.cloudTargetPrefix()) throw new Error('Cloud target changed')
          CloudSyncService.beginTask('auto', [], undefined, true)
          result.deferred = true
          result.message = CloudSyncService.feedbackInChinese() ?
            '暂时无法读取待同步任务，已保留本机和云端数据，稍后重试。' :
            'Pending tasks could not be read. No data was changed. Sync will retry later.'
          return result
        }
      }
      // A manual pass also acknowledges events. A wall-clock cutoff alone
      // would consume later writes after clock rollback or in the same millisecond.
      let throughId = plan?.throughId
      let manualRetries: ManualUploadRetries | undefined = undefined
      if (verifyMirror && typeof DBHelper.cloudEventBoundary === 'function') {
        throughId = await DBHelper.cloudEventBoundary()
        if (migrationScope !== PreferencesUtil.cloudTargetPrefix()) throw new Error('Cloud target changed')
        try {
          const saved = await DBHelper.archiveHint('cloudAuto.v1.' + migrationScope)
          if (saved) manualRetries = { saved: saved, confirmed: new Set<number>() }
        } catch (_unavailable) {
          // Unlike the event boundary, this optional optimization may safely wait.
          hilog.warn(DOMAIN, TAG, 'Keeping prior automatic upload hints')
        }
      }
      if (migrationScope !== PreferencesUtil.cloudTargetPrefix()) throw new Error('Cloud target changed')
      CloudSyncService.beginTask(verifyMirror ? 'manual' : 'auto', [], plan)
      const huawei: boolean = PreferencesUtil.getCloudProvider() === 'huawei'
      let initialRound: boolean = true
      let initialFailure: CloudSyncFailure | null = null
      if (huawei) {
        // FileSync.start() kicks the daemon into a reconciliation pass.
        // Wait for the daemon to finish pulling remote cloud files (including
        // the Citeora/ directory) before we write anything locally — otherwise
        // our local writes race the daemon and create Citeora(1)/ or
        // library(n).citeora conflict copies.
        const settled: boolean = await CloudSyncService.waitForFileSyncCompleted(30000, CloudSyncService.activeTask)
        initialRound = settled
        if (!settled) initialFailure = CloudSyncService.activeTask?.fileSyncFailure ?? null
        if (migrationScope !== PreferencesUtil.cloudTargetPrefix()) throw new Error('Cloud target changed')
        if (settled) {
          CloudSyncService.clearSelfHeal()
          CloudSyncService.huaweiSwitchBlocked = false
          CloudSyncService.huaweiSessionPending = false
        } else {
          // Preserve the switch/session recovery ladder on actual failure.
          await CloudSyncService.syncProviderTransport()
          // Give the daemon a bit more time even if the round hasn't
          // fully completed — the key directories are usually ready by now.
          await new Promise<void>((resolve: () => void) => setTimeout(resolve, 5000))
        }
        hilog.info(DOMAIN, TAG,
          `daemon settled: ${settled ? 'COMPLETED' : 'still running (5s grace given)'}`)
        // Retire verified duplicate internal files only after a completed round.
        if (migrationScope !== PreferencesUtil.cloudTargetPrefix()) throw new Error('Cloud target changed')
        const client0: CloudStorageClient = CloudSyncService.clientFromConfig()
        if (settled && !plan && client0 instanceof HuaweiCloudClient) {
          const cleaned: number = await (client0 as HuaweiCloudClient).removeConflictCopies()
          if (cleaned > 0) {
            hilog.info(DOMAIN, TAG,
              `removed ${cleaned.toString()} conflict copy/copies`)
            // Let the daemon process the deletions before we enter the
            // pause-write-resume cycle. One short wait is sufficient — the
            // pause below will block new sync rounds during writes anyway.
            await new Promise<void>((resolve: () => void) => setTimeout(resolve, 3000))
          }
        }
      }
      if (!verifyMirror && Date.now() < PreferencesUtil.getCloudPushBlockedUntil()) {
        result.deferred = true
        result.message = CloudSyncService.downloadLimitedMessage()
        hilog.info(DOMAIN, TAG, 'upload skipped: push quota block active')
        return result
      }
      if (migrationScope !== PreferencesUtil.cloudTargetPrefix()) throw new Error('Cloud target changed')
      const client: CloudStorageClient = CloudSyncService.clientFromConfig()
      const pending: WebDavResponse | undefined = CloudSyncService.pendingMigrations.get(migrationScope)
      const partial: boolean = client instanceof WebDavClient && CloudSyncService.splitDownloads.has(
        CloudSyncService.dbRemotePath(CloudSyncService.remotePath(CloudSyncService.ARCHIVE_FILE)))
      // Avoid repeatedly spending the tail of the same exhausted window
      // on directory probes and HEAD before any part can be resumed.
      if (client instanceof WebDavClient && (partial || pending) &&
        WebDavClient.budgetExhausted(!pending || CloudSyncService.needsSplitWindows(pending.legacyPartDigests.length) ?
          Math.max(6, pending?.legacyPublicationReserve ?? 0) : 1 + (pending.legacyPartDigests.length + 1) * 2)) {
        result.deferred = true
        result.message = 'WebDAV 请求额度暂时不足，下个请求窗口将继续验证分片备份'
        return result
      }
      await CloudSyncService.ensureRemoteFolder(context)
      await CloudSyncService.ensureRemoteFolder(context, CloudSyncService.CONTROL_DIR)

      // PULL: fetch the canonical archive and merge it locally. A cheap HEAD
      // compares the remote ETag against the one stored at the last pull —
      // when no other device pushed anything, the whole download+merge is
      // skipped (the archive is a full snapshot, so skipping unchanged pulls
      // saves the largest recurring cost of a sync).
      CloudSyncService.phase('pull')
      onStage($r('app.string.cloud_stage_pull'))
      let etag: string = ''
      const storedEtag: string = PreferencesUtil.getCloudRemoteEtag()
      let remoteContentSha: string = ''
      let originalOffers: Map<number, string> | undefined = undefined
      let archiveDigest: string = ''
      let mergedAt: number = 0
      let skipPull: boolean = false
      const pullDir: string = context.cacheDir + '/citeora-cloud-download'
      await CloudSyncService.ensureDirectory(pullDir)
      const pullLocal: string = pullDir + '/library.citeora'
      const beforeHead: number = client instanceof WebDavClient ? WebDavClient.windowUsage() : 0
      const headProbe: WebDavResponse | null = await client.head(
        CloudSyncService.remotePath(CloudSyncService.ARCHIVE_FILE))
      // Directory probing may have consumed the last requests after the
      // initial budget check. Preserve a pending migration until HEAD ran.
      if (headProbe?.budgetPaused) throw new Error(CloudSyncService.MIRROR_PAUSED)
      if (headProbe !== null && headProbe.ok) {
        const remoteEtag: string = headProbe.headers['etag'] ?? ''
        // Huawei validators are local file attributes, not a remote content
        // revision. Re-read even an equal tag before merging or replacing it.
        if (!huawei && !plan?.rebuildHints && choices.length === 0 &&
          remoteEtag.length > 0 && remoteEtag === storedEtag && !!PreferencesUtil.getCloudPushedSha() &&
          (!(client instanceof WebDavClient) || WebDavClient.isStrongEtag(remoteEtag))) {
          skipPull = true
          etag = remoteEtag
          hilog.info(DOMAIN, TAG, 'pull skipped: remote archive unchanged (etag match)')
          // Bound the WebDAV validator shortcut to six hours.
          if (Date.now() - PreferencesUtil.getCloudLastForcedPullAt() > 6 * 60 * 60 * 1000) {
            skipPull = false
            etag = ''
            hilog.info(DOMAIN, TAG,
              'forced pull: etag short-circuit upper bound (6h) reached')
          }
        }
      }
      if (pending && headProbe !== null && !headProbe.ok && headProbe.status !== 404) {
        throw new Error('Could not recheck cloud archive before migration')
      }
      const resume: boolean = choices.length === 0 && pending !== undefined && client instanceof WebDavClient &&
        (pending.headers['etag'] ? headProbe?.ok === true && headProbe.headers['etag'] === pending.headers['etag'] :
          headProbe === null || headProbe.status === 404)
      CloudSyncService.pendingMigrations.delete(migrationScope)
      let pull: WebDavResponse | null = null
      if (resume && pending) {
        skipPull = false
        etag = pending.headers['etag'] ?? ''
        pull = pending
      }
      // An ETag match above already proves the remote archive exists.
      let remoteArchiveFound: boolean = skipPull
      if (!skipPull && !resume) {
        // On the Huawei lazy mount the archive is delivered by the system
        // daemon on its own schedule, so a single failed GET cannot prove the
        // cloud is empty — the receiving device must keep re-reading within
        // this sync while the daemon catches up. WebDAV's 404 is definitive.
        const huaweiProvider: boolean = PreferencesUtil.getCloudProvider() === 'huawei'
        const switchBlocked: boolean = CloudSyncService.isHuaweiSyncSwitchBlocked()
        // HEAD returned null: the archive file does not exist in the FUSE
        // view at all.  Two possibilities:
        //   (a) The cloud truly has no archive (fresh install / after reset).
        //   (b) The daemon hasn't pulled the remote directory yet.
        // Case (b) only applies when this device has synced before — if
        // cloudLastSuccessAt is 0, the cloud is genuinely empty.
        // For manual syncs on Huawei, wait a few rounds for the daemon to
        // deliver; for auto syncs or empty-cloud cases, one round is enough.
        const previouslySynced: boolean = PreferencesUtil.getCloudLastSuccessAt() > 0
        let waitRounds: number = 1
        if (huaweiProvider && longWait && !switchBlocked && previouslySynced) {
          // Manual sync on a device that has synced before — the archive
          // may be materializing.  3 rounds × 15s = 45s max; with the 15s
          // CACHE_WAIT_MS inside each round the manual worst path stays
          // within the 90s convergence budget.
          waitRounds = 3
        }
        if (switchBlocked) {
          onStage($r('app.string.cloud_switch_off_stage'))
        }
        if (waitRounds > 1) {
          onStage('正在检查云端归档…')
        }
        for (let waitRound: number = 0; waitRound < waitRounds; waitRound++) {
          if (waitRound > 0) {
            onStage(`正在等待华为云空间下发数据 (${waitRound}/${waitRounds - 1})…`)
            await new Promise<void>((resolve: () => void) => setTimeout(resolve, 15000))
          }
          // WebDAV: a failed whole-file GET falls back to the ranged stitcher
          // inside pullArchiveWithFallback before the 409 quota block applies.
          pull = await CloudSyncService.pullArchiveWithFallback(
            client, CloudSyncService.remotePath(CloudSyncService.ARCHIVE_FILE), pullLocal)
          if (pull !== null && pull.ok) break
          // On Huawei, a 500/status-error from the FUSE mount means the
          // file placeholder exists but content hasn't arrived yet — keep
          // waiting.  A definitive null (stat failed) on a device that has
          // never synced means the cloud is empty — stop waiting.
          if (pull !== null && pull.status >= 500 && huaweiProvider) {
            hilog.info(DOMAIN, TAG,
              `pull round ${waitRound.toString()}: FUSE placeholder (status=${pull.status}), retrying`)
            continue
          }
          if (!previouslySynced && (pull === null || pull.status === 404)) {
            hilog.info(DOMAIN, TAG,
              'pull skipped: cloud has no archive and device never synced before')
            break
          }
        }
      }
      // Only a validator shared by HEAD and the actual downloaded bytes
      // lets the next window skip the archive GET.
      const observedTag: string = headProbe?.headers['etag'] ?? ''
      const archiveRequests: number = client instanceof WebDavClient && pull?.ok && !pull.legacyIndexText &&
        (!WebDavClient.isStrongEtag(observedTag) || observedTag !== pull.headers['etag']) ?
        Math.max(2, WebDavClient.windowUsage() - beforeHead) : 1
      if (pull?.budgetPaused && !pull.ok) {
        result.deferred = true
        result.message = 'WebDAV 请求额度暂时不足，下个请求窗口将继续下载分片备份'
        return result
      }
      remoteArchiveFound = skipPull ||
        (pull !== null && pull.ok && pull.body.byteLength > 0)
      let deferred: boolean = false
      if (huawei && !remoteArchiveFound &&
        (!initialRound || !!pull || !!headProbe || PreferencesUtil.getCloudLastSuccessAt() > 0)) {
        // This device has synced from this cloud before, yet the archive is
        // unreadable now — the daemon has not delivered the cloud's current
        // archive (or a reset/re-upload is still propagating). Pushing our
        // local snapshot now would overwrite cloud data and create
        // library(n).citeora conflict copies. Defer the whole push; the
        // daemon keeps delivering and a later pass picks everything up.
        hilog.info(DOMAIN, TAG,
          'push deferred: remote archive not delivered yet (avoid conflict copies)')
        onStage($r('app.string.cloud_no_backup_stage'))
        result.deferred = true
        result.message = '云端数据尚未同步到本机，已暂停上传以避免冲突副本，稍后自动重试'
        deferred = true
      }
      if (deferred) {
        if (plan) {
          try {
            await CloudSyncService.pullAutoPdfs(plan, context, client, result)
          } catch (_unavailable) {
            hilog.warn(DOMAIN, TAG, 'Awaiting the requested PDF versions')
          }
          if (initialFailure && CloudSyncService.activeTask) CloudSyncService.activeTask.fileSyncFailure = initialFailure
          return result
        }
        // Defer path: the PUSH phase and the empty-push guard below are
        // skipped entirely, but the restoration channels keep running — a
        // wedged push must never block PDF restoration, and their batch
        // download requests actively nudge the daemon to deliver (which is
        // what finally un-wedges the archive itself). Bookkeeping calls
        // (markSyncSucceeded / completeCloudSyncEventsCreatedBefore) stay
        // off this path: a defer is not a success.
        try {
          if (PreferencesUtil.isCloudSyncConfigured() && !CloudSyncService.requestBudgetExhausted(client)) {
            const sweptDeferred: number = await CloudSyncService.sweepMissingCloudPdfs(
              context, client, verifyMirror ? 500 : 10, onStage)
            if (sweptDeferred > 0) {
              result.changed = true
            }
          }
        } catch (sweepError) {
          hilog.warn(DOMAIN, TAG, 'pdf sweep failed: ' + (sweepError as Error).message)
        }
        if (!CloudSyncService.requestBudgetExhausted(client)) {
          try {
            const pulledDeferredZips: number = await CloudSyncService.downloadItemZips(
              context, client, verifyMirror ? 500 : 10,
              (done: number, total: number, title: string): void => {
                onStage(`正在下载文献 PDF ${done}/${total}：` +
                  title.substring(0, Math.min(30, title.length)))
              })
            if (pulledDeferredZips > 0) {
              result.changed = true
            }
          } catch (zipDownloadError) {
            hilog.warn(DOMAIN, TAG,
              'item zip download failed: ' + (zipDownloadError as Error).message)
          }
        }
        // Only use the initial stop to explain a missing archive. A later
        // merge, publication or integrity error must keep its own reason.
        if (initialFailure && CloudSyncService.activeTask && !CloudSyncService.activeTask.fileSyncFailure) {
          CloudSyncService.activeTask.fileSyncFailure = initialFailure
        }
        hilog.info(DOMAIN, TAG, 'sync: deferred (archive not delivered yet)')
        return result
      }
      if (choices.length > 0 && (!pull || !pull.ok || !pull.body.byteLength)) {
        result.message = PreferencesUtil.isAppLanguageZh() ? '无法重新读取待确认的云端版本，已暂停上传' :
          'The reviewed archive is unavailable. Upload paused.'
        return result
      }
      if (!skipPull && pull === null) {
        // A missing archive can also mean the entire configured tree
        // disappeared since the last sync. Revalidate cached ancestors
        // before a create-only upload instead of treating 409 as a quota.
        if (headProbe === null && client instanceof WebDavClient && CloudSyncService.remoteDirName()) {
          await CloudSyncService.ensureFolderPath(context, client, [CloudSyncService.CONTROL_DIR], true)
        }
        // No archive on the cloud at all — say so instead of leaving a
        // "pulling" stage on screen.
        onStage($r('app.string.cloud_no_backup_stage'))
        hilog.info(DOMAIN, TAG, 'pull: no remote archive (cloud has no backup yet)')
      }
      if (resume) {
        remoteArchiveFound = true
      } else if (pull !== null && pull.ok && pull.body.byteLength > 0) {
        if (migrationScope !== PreferencesUtil.cloudTargetPrefix()) throw new Error('Cloud target changed')
        etag = pull.headers['etag'] ?? ''
        if (huawei) archiveDigest = await CloudSyncService.bufferDigest(pull.body)
        if (huawei && !plan?.rebuildHints && initialRound && etag && !pull.legacyIndexText && !choices.length) {
          mergedAt = await CloudSyncService.confirmedMergeTime(migrationScope, archiveDigest)
        }
        if (mergedAt) {
          remoteContentSha = PreferencesUtil.getCloudPushedSha()
          hilog.info(DOMAIN, TAG, 'incremental: confirmed archive digest unchanged')
        } else {
          const imported: LibraryTransferResult =
            await CloudSyncService.mergeCloudArchive(pullLocal, context, true, choices, plan)
          if (plan && (imported.success || imported.organizationConflicts?.length)) {
            await CloudSyncService.afterAutoMerge(plan, imported)
          }
          if (imported.organizationConflicts?.length) {
            result.message = imported.message
            return result
          }
          if (!imported.success) throw new Error('cloud merge failed: ' + imported.message)
          originalOffers = imported.cloudOriginalOffers
          remoteContentSha = imported.contentSha
          result.changed = imported.imported > 0 || imported.merged > 0 || imported.organizationChanges > 0
        }
        if (!plan || !mergedAt) await DBHelper.promoteAllReadSnapshots()
        // A failed import must leave both the old validator and the forced
        // pull deadline intact. Commit the ETag with the content hash only
        // after verifying identical content or completing the conditional PUT.
      } else if (pull !== null && pull.ok) {
        // A 0-byte archive is an interrupted upload, not a valid empty
        // library: ignore it and let the mirror scan rebuild the state.
        etag = pull.headers['etag'] ?? ''
        hilog.warn(DOMAIN, TAG, 'pull skipped: remote archive is 0 bytes')
      } else if (pull !== null && pull.status === 409) {
        result.rateLimited = true
        PreferencesUtil.setCloudPullBlockedUntil(Date.now() + 60 * 60 * 1000)
        PreferencesUtil.setCloudPushBlockedUntil(Date.now() + 60 * 60 * 1000)
        result.success = false
        result.message = CloudSyncService.downloadLimitedMessage()
        hilog.warn(DOMAIN, TAG, 'transfer blocked by 409; deferred 1h')
        return result
      } else if (pull !== null && !pull.ok) {
        result.rateLimited = pull.status === 503
        if (pull.status === 401) CloudSyncService.markConnected(false)
        if (PreferencesUtil.getCloudProvider() === 'huawei' && pull.status >= 500) {
          // Lazy cloud mount: the archive has not materialized on this device
          // yet. Defer the pull — the empty-library guard below keeps the
          // push from ever overwriting an unseen remote state.
          hilog.warn(DOMAIN, TAG,
            'pull deferred: archive not materialized (' + pull.errorMessage + ')')
        } else {
          throw new Error('cloud library GET ' + pull.status.toString() +
            (pull.bodyText.length > 0 ? ' ' + pull.bodyText.substring(0, 120) : ''))
        }
      }

      const sameCatalog = skipPull || mergedAt > 0
      if (plan && sameCatalog && PreferencesUtil.getCloudPushedSha() &&
        !plan.catalog && !plan.dirty.size && !plan.identity.length) {
        // No local catalog writes and no upload candidates. Resume outstanding
        // downloads without exporting the library or verifying other packages.
        await CloudSyncService.pullAutoPdfs(plan, context, client, result)
        await CloudSyncService.saveAutoPlan(plan)
        result.deferred = plan.pending
        result.moreDownloads = plan.progressed && plan.pending
        result.success = !plan.pending
        if (result.success && result.changed) await CloudSyncService.completeSync(migrationScope, syncStartedAt, 0)
        if (plan.pending) result.message = CloudSyncService.awaitingPdfsText(plan)
        else if (!result.changed) result.message = I18nUtil.getString(context, $r('app.string.cloud_up_to_date').id)
        return result
      }

      // PDF catch-up, right after the archive pull: pulls any cloud PDFs the
      // local items are missing and queues the not-yet-delivered ones for
      // background download. A wedged push must never block PDF restoration.
      // WebDAV: the per-PDF sweep probes meta artifacts that new uploads no
      // longer create and burns several requests per item — on that provider
      // it is manual-sync-only; auto syncs rely on the item-zip channel.
      try {
        if (!plan && !pull?.legacyIndexText && PreferencesUtil.isCloudSyncConfigured() && !CloudSyncService.requestBudgetExhausted(client) &&
          (PreferencesUtil.getCloudProvider() === 'huawei' || verifyMirror)) {
          const sweptEarly: number = await CloudSyncService.sweepMissingCloudPdfs(
            context, client, verifyMirror ? 500 : 10, onStage)
          if (sweptEarly > 0) {
            result.changed = true
          }
        }
      } catch (sweepError) {
        hilog.warn(DOMAIN, TAG, 'pdf sweep failed: ' + (sweepError as Error).message)
      }

      // PUSH: publish the full metadata archive behind If-Match.
      // Fresh-install safety first: a device that has never pushed and holds
      // no live items must not publish an empty archive over a cloud backup
      // that the lazy cloud mount simply has not materialized yet. A user who
      // deleted everything is NOT caught here — that path always has a
      // non-empty pushedSha from earlier syncs.
      if (PreferencesUtil.getCloudProvider() === 'huawei' &&
        PreferencesUtil.getCloudPushedSha().length === 0) {
        const allItems: Array<LiteratureItem> = await DBHelper.queryAllLiteratureItems()
        let liveCount: number = 0
        for (let i: number = 0; i < allItems.length; i++) {
          if (allItems[i].deletedAt === 0) {
            liveCount++
          }
        }
        hilog.info(DOMAIN, TAG, `empty-push guard: total=${allItems.length} live=${liveCount}`)
        if (liveCount === 0) {
          await CloudSyncService.syncProviderTransport()
          result.deferred = true
          // Rigorous wording: only claim "the cloud is syncing down" when the
          // remote archive actually exists (lazy materialization); when the
          // cloud has no archive at all, say exactly that.
          result.message = I18nUtil.getString(context, (remoteArchiveFound ?
            $r('app.string.cloud_huawei_restore_pending') :
            $r('app.string.cloud_guard_no_remote')).id)
          hilog.info(DOMAIN, TAG,
            `push skipped: empty fresh library (remoteArchiveFound=${remoteArchiveFound ? '1' : '0'})`)
          return result
        }
      }
      CloudSyncService.phase('export', 0, -1, '', 'catalog')
      onStage($r('app.string.cloud_ui_export'))
      const workDir: string = context.cacheDir + '/citeora-cloud-upload'
      await CloudSyncService.ensureDirectory(workDir)
      const localArchive: string = workDir + '/library.citeora'
      const exported: LibraryTransferResult = await CloudSyncService.exportCatalog(localArchive, context, plan)
      if (!exported.success) {
        result.message = exported.message
        return result
      }
      let localSha: string = exported.contentSha
      let snapshot: LibraryTransferResult = exported
      CloudSyncService.verifyOriginalOffers(originalOffers, snapshot)
      CloudSyncService.publication(snapshot, 'prepared')
      if (huawei && pull?.ok && !archiveDigest) archiveDigest = await CloudSyncService.bufferDigest(pull.body)
      let currentEtag: string = etag
      // Match the logical JSONL content against the same remote revision.
      // ZIP timestamps change on every export. Even when the metadata PUT is
      // unnecessary, keep processing pending attachment uploads and downloads.
      // A WebDAV PUT need not return a validator. In that case the next GET
      // proves equality from its own bytes instead of triggering another PUT.
      let unchanged: boolean = !pull?.legacyIndexText && localSha.length > 0 &&
        localSha === (skipPull ? PreferencesUtil.getCloudPushedSha() : remoteContentSha)
      // Equal content still needs migration. Never use an index validator
      // for the canonical path. If absent, publish with create-only semantics.
      let legacy: WebDavResponse | null = pull?.legacyIndexText ? pull : null
      let createOnly: boolean = !skipPull && (pull === null || (legacy !== null && !currentEtag))
      let pushed: boolean = false
      for (let attempt: number = 0; !unchanged && attempt < 3 && !pushed; attempt++) {
        if (client instanceof WebDavClient && !createOnly && !WebDavClient.isStrongEtag(currentEtag)) {
          throw new Error('WebDAV 未提供有效的强 ETag，已暂停上传以防覆盖云端修改')
        }
        if (!createOnly && !currentEtag) throw new Error('Missing cloud archive revision')
        const data: ArrayBuffer = await CloudSyncService.readAllBytes(localArchive)
        if (legacy !== null) {
          if (!await CloudSyncService.verifyLegacyIndex(client,
            CloudSyncService.remotePath(CloudSyncService.ARCHIVE_FILE), legacy, true)) {
            // A subsequent sync re-exports the then-current DB and completes
            // both scans against these digests before its conditional PUT.
            legacy.body = new ArrayBuffer(0)
            CloudSyncService.pendingMigrations.set(migrationScope, legacy)
            result.deferred = true
            result.message = 'WebDAV 请求额度暂时不足，下个请求窗口将继续验证分片备份'
            return result
          }
        }
        CloudSyncService.phase('push')
        if (migrationScope !== PreferencesUtil.cloudTargetPrefix()) throw new Error('Cloud target changed')
        const put: WebDavResponse = await CloudSyncService.putGuarded(
          client, CloudSyncService.ARCHIVE_FILE, data, currentEtag, legacy?.legacyPublicationIf ?? '',
          huawei ? archiveDigest : undefined)
        if (put.budgetPaused) throw new Error(CloudSyncService.MIRROR_PAUSED)
        if (put.ok) {
          if (huawei) archiveDigest = await CloudSyncService.bufferDigest(data)
          pushed = true
          currentEtag = put.headers['etag'] ?? ''
          break
        }
        if (put.status === 409) {
          PreferencesUtil.setCloudPushBlockedUntil(Date.now() + 60 * 60 * 1000)
          result.message = CloudSyncService.downloadLimitedMessage()
          hilog.warn(DOMAIN, TAG, 'archive PUT 409 body=' + put.bodyText.substring(0, 160))
          return result
        }
        if (put.status === 401) CloudSyncService.markConnected(false)
        if (put.status === 412) {
          if (legacy?.legacyPublicationIf) throw new Error('WebDAV 分片或正式备份已变化，已停止发布，请重新同步')
          CloudSyncService.phase('pull')
          onStage($r('app.string.cloud_stage_pull'))
          const again: WebDavResponse | null = await CloudSyncService.pullArchiveWithFallback(
            client, CloudSyncService.remotePath(CloudSyncService.ARCHIVE_FILE), pullLocal)
          if (again?.budgetPaused && !again.ok) throw new Error(CloudSyncService.MIRROR_PAUSED)
          if (again === null || !again.ok) {
            if (again?.status === 401) CloudSyncService.markConnected(false)
            throw new Error('conflict re-pull failed')
          }
          if (migrationScope !== PreferencesUtil.cloudTargetPrefix()) throw new Error('Cloud target changed')
          currentEtag = again.headers['etag'] ?? ''
          if (huawei) archiveDigest = await CloudSyncService.bufferDigest(again.body)
          legacy = again.legacyIndexText ? again : null
          createOnly = legacy !== null && !currentEtag
          const reImported: LibraryTransferResult =
            await CloudSyncService.mergeCloudArchive(pullLocal, context, true, choices, plan)
          if (plan && (reImported.success || reImported.organizationConflicts?.length)) {
            await CloudSyncService.afterAutoMerge(plan, reImported)
          }
          if (reImported.organizationConflicts?.length) {
            result.message = reImported.message
            return result
          }
          if (!reImported.success) {
            throw new Error('conflict merge failed: ' + reImported.message)
          }
          // The old HEAD shortcut no longer describes our local state. Even
          // when this merge converged without another PUT, commit its validator.
          skipPull = false
          if (reImported.imported > 0 || reImported.merged > 0 || reImported.organizationChanges > 0) result.changed = true
          await DBHelper.promoteAllReadSnapshots()
          CloudSyncService.phase('export', 0, -1, '', 'catalog')
          const reExported: LibraryTransferResult = await CloudSyncService.exportCatalog(localArchive, context, plan)
          if (!reExported.success) {
            result.message = reExported.message
            return result
          }
          localSha = reExported.contentSha
          snapshot = reExported
          CloudSyncService.verifyOriginalOffers(reImported.cloudOriginalOffers, snapshot)
          CloudSyncService.publication(snapshot, 'prepared')
          unchanged = legacy === null && localSha.length > 0 && localSha === reImported.contentSha
          remoteArchiveFound = true
          continue
        }
        result.rateLimited = put.status === 409 || put.status === 503
        throw new Error(CloudSyncService.httpErrorMessage(put))
      }
      if (!pushed && !unchanged) {
        result.message = I18nUtil.getString(context, $r('app.string.cloud_action_failed').id)
        return result
      }
      if (pushed) result.changed = true
      // WebDAV has already acknowledged this exact snapshot. Huawei only
      // staged it locally. Never advance its annotation queue or watermark
      // until a daemon round confirms these same bytes.
      if (huawei) {
        CloudSyncService.publication(snapshot, 'waiting')
      } else {
        await CloudSyncService.commitPublication(snapshot, currentEtag, syncStartedAt, pushed || !skipPull,
          migrationScope, !skipPull, catalogRevision)
        result.catalogPublished = true
      }
      let attachmentFailure: string = ''
      const confirmedIds = new Set<number>()
      if (plan) {
        try {
          await CloudSyncService.pullAutoPdfs(plan, context, client, result)
        } catch (pullError) {
          attachmentFailure = (pullError as Error).message || CloudSyncService.awaitingPdfsText(plan)
        }
      }
      // Reconcile remote ZIP revisions even when the primary PDF exists.
      // WebDAV normally needs one listing for unchanged attachments. Without
      // a complete listing, probe individual revisions within the request budget.
      // Check the upload queue even on a depleted budget: only an empty or
      // already-synced queue can acknowledge all pending events in that case.
      try {
        const selected = plan ? await CloudSyncService.selectAutoUploads(plan, snapshot) : undefined
        if (plan) await CloudSyncService.saveAutoPlan(plan)
        if (!selected || selected.length > 0) {
          try {
            const uploadedZips: number = await CloudSyncService.uploadItemZips(context, client, archiveRequests, 0,
              snapshot, selected, plan ? confirmedIds : manualRetries?.confirmed)
            if (uploadedZips > 0) result.changed = true
            // A successful batch can also have retired removed files.
            if (plan && selected) for (const id of selected) plan.dirty.delete(id)
          } finally {
            if (plan) {
              for (const id of confirmedIds) plan.dirty.delete(id)
              await CloudSyncService.saveAutoPlan(plan)
            }
          }
        }
      } catch (zipUploadError) {
        attachmentFailure = (zipUploadError as Error).message ||
          I18nUtil.getString(context, $r('app.string.cloud_zip_upload_pending').id)
        hilog.warn(DOMAIN, TAG, 'item zip upload failed: ' + attachmentFailure)
      }
      if (!plan && !CloudSyncService.requestBudgetExhausted(client)) {
        try {
          const pulledZips: number = await CloudSyncService.downloadItemZips(
            context, client, verifyMirror ? 500 : 10,
            (done: number, total: number, title: string): void => {
              onStage(`正在下载文献 PDF ${done}/${total}：` +
                title.substring(0, Math.min(30, title.length)))
            })
          if (pulledZips > 0) {
            result.changed = true
          }
        } catch (zipDownloadError) {
          hilog.warn(DOMAIN, TAG,
            'item zip download failed: ' + (zipDownloadError as Error).message)
          if (!attachmentFailure) attachmentFailure = (zipDownloadError as Error).message ||
            I18nUtil.getString(context, $r('app.string.cloud_zip_upload_pending').id)
        }
      }

      // The main archive explicitly promised these originals. A budget
      // pause or a short download window cannot count as a complete restore.
      if (!plan && snapshot.cloudPendingOriginals?.size) {
        for (const id of snapshot.cloudPendingOriginals.keys()) {
          if (!await LibraryTransferService.pendingPreservedPdfDigest(id)) continue
          if (!CloudSyncService.activeTask?.files.some((row: CloudFileIssue): boolean =>
            row.itemId === id && row.download)) {
            CloudSyncService.fileIssue(id, snapshot.cloudPendingOriginals.get(id) ?? '', 0, 0, true, true)
          }
          if (!attachmentFailure) attachmentFailure = I18nUtil.getString(context, $r('app.string.cloud_zip_upload_pending').id)
        }
      }
      CloudSyncService.phase('verify')
      // The ZIP round handles its own batch. A second start before the
      // progress listener is attached can miss a quick completion.
      if (migrationScope !== PreferencesUtil.cloudTargetPrefix()) throw new Error('Cloud target changed')
      if (huawei && (pushed || !mergedAt)) await CloudSyncService.clearCloudConflictFlags(context)
      // A copy into cloudFileDir is not "on the cloud" until the daemon
      // reports the round COMPLETED. Wait a bounded window so small deltas
      // are truly uploaded before we claim success; large backlogs keep
      // going in the background.
      if (huawei) {
        const verdict = await CloudSyncService.waitForFileSyncRound(verifyMirror ? 90000 : 30000, CloudSyncService.activeTask)
        if (verdict !== 'completed' || !await CloudSyncService.confirmArchive(client, currentEtag, archiveDigest)) {
          if (verdict !== 'completed' && migrationScope === PreferencesUtil.cloudTargetPrefix() &&
            CloudSyncService.activeTask) {
            CloudSyncService.pendingPublication = { target: migrationScope, started: syncStartedAt, snapshot: snapshot,
              throughId: throughId, catalogRevision: catalogRevision, manualRetries: manualRetries,
              tag: currentEtag, digest: archiveDigest,
              attachmentsComplete: !attachmentFailure && !plan?.pending }
            CloudSyncService.activeTask.canCheck = true
          }
          result.deferred = verdict === 'timeout'
          result.message = verdict !== 'completed' ? CloudSyncService.confirmationUnavailable(result.deferred) :
            (PreferencesUtil.isAppLanguageZh() ? '无法核验云端归档的版本或内容。已保留待同步记录，请点「重新同步」。' :
              'The archive version or contents could not be verified. Pending changes were kept. Select “Sync again”.')
          if (!result.deferred) CloudSyncService.publication(snapshot, 'unconfirmed')
          if (attachmentFailure) result.message += ' ' + attachmentFailure
          return result
        }
        await CloudSyncService.commitPublication(snapshot, currentEtag, syncStartedAt, true, migrationScope,
          true, catalogRevision)
        result.catalogPublished = true
      }
      if (plan && confirmedIds.size && (attachmentFailure || plan.pending) &&
        migrationScope === PreferencesUtil.cloudTargetPrefix()) {
        await DBHelper.completePublishedAttachments(Array.from(confirmedIds), syncStartedAt, plan.throughId)
      }
      if (attachmentFailure.length > 0) {
        result.message = attachmentFailure
        return result
      }
      if (plan?.pending) {
        result.deferred = true
        result.moreDownloads = plan.progressed
        result.message = CloudSyncService.awaitingPdfsText(plan)
        if (plan.dirty.size > 0) return result
      }
      if (result.deferred && plan) {
        // The catalog has a valid receipt. Leave the complete-sync timestamp
        // untouched until the receiving side also has its promised PDFs.
        if (migrationScope !== PreferencesUtil.cloudTargetPrefix()) throw new Error('Cloud target changed')
        await DBHelper.completeCloudSyncEventsCreatedBefore(syncStartedAt, plan.throughId)
      } else await CloudSyncService.completeSync(migrationScope, syncStartedAt, throughId, manualRetries)
      if (huawei && migrationScope === PreferencesUtil.cloudTargetPrefix() && snapshot.cloudItemCount > 0 &&
        /^[a-f0-9]{64}$/.test(archiveDigest) && /^[a-f0-9]{64}$/.test(snapshot.contentSha)) {
        // Do not slide the forced-merge deadline on incremental passes.
        try {
          await DBHelper.rememberCloudMerge(migrationScope, [archiveDigest, snapshot.contentSha,
            String(mergedAt || syncStartedAt), String(snapshot.cloudItemCount)].join(':'))
        } catch (_unavailable) {
          hilog.warn(DOMAIN, TAG, 'Next sync will recheck the full catalog')
        }
      }
      if (result.deferred) return result
      result.success = true
      if (unchanged && !result.changed) {
        result.message = I18nUtil.getString(context, $r('app.string.cloud_up_to_date').id)
      }
      if (!remoteArchiveFound) {
        // First upload into an empty cloud: state it plainly instead of a
        // generic "sync done".
        result.message = I18nUtil.getString(context,
          $r('app.string.cloud_first_upload_done').id)
      }
      hilog.info(DOMAIN, TAG, 'sync: OK (single-file)')
    } catch (e) {
      result.message = (e as Error).message
      if (result.message === CloudSyncService.MIRROR_PAUSED) {
        result.deferred = true
        return result
      }
      hilog.error(DOMAIN, TAG, 'uploadArchive failed: ' + (e as Error).message)
    } finally {
      // The next pass reuses these paths. Hold the lock until all removals
      // finish so this pass cannot remove files belonging to its successor.
      try {
        await CloudSyncService.removeTreeSafe(context.cacheDir + '/citeora-zipdl')
        await CloudSyncService.removeTreeSafe(context.cacheDir + '/citeora-pdf-sweep')
        await CloudSyncService.removeTreeSafe(context.cacheDir + '/citeora-cloud-download')
        await CloudSyncService.removeTreeSafe(context.cacheDir + '/citeora-cloud-upload')
        await CloudSyncService.removeItemZipStagingDirs(context)
      } finally {
        CloudSyncService.finishTask(result)
        CloudSyncService.syncInProgress = false
      }
    }
    return result
  }

  /** Download-and-merge the canonical archive without publishing. */
  static async restoreFromCloudArchive(context: common.UIAbilityContext,
    choices: OrganizationDecision[] = []): Promise<boolean> {
    const client: CloudStorageClient = CloudSyncService.clientFromConfig()
    const pullDir: string = context.cacheDir + '/citeora-cloud-download'
    await CloudSyncService.ensureDirectory(pullDir)
    const pullLocal: string = pullDir + '/library.citeora'
    const transfer: WebDavResponse = new WebDavResponse()
    const ok: boolean = await CloudSyncService.downloadArchiveTo(
      client, CloudSyncService.remotePath(CloudSyncService.ARCHIVE_FILE), pullLocal, transfer)
    // The caller already probed this archive. A failed transfer is not a
    // successful import with zero changes, including when it vanished since HEAD.
    if (!ok) throw new Error(CloudSyncService.httpErrorMessage(transfer))
    const imported: LibraryTransferResult =
      await CloudSyncService.mergeCloudArchive(pullLocal, context, false, choices)
    if (!imported.success) {
      throw new Error(imported.message)
    }
    await DBHelper.promoteAllReadSnapshots()
    return imported.imported > 0 || imported.merged > 0 || imported.organizationChanges > 0
  }

  /** HEAD the canonical archive to learn whether the cloud copy moved. */
  static async hasRemoteLibraryChanged(): Promise<boolean> {
    try {
      const client: CloudStorageClient = CloudSyncService.clientFromConfig()
      const head: WebDavResponse | null = await client.head(
        CloudSyncService.remotePath(CloudSyncService.ARCHIVE_FILE))
      if (head === null) {
        const index: WebDavResponse | null = await client.head(
          CloudSyncService.remotePath(CloudSyncService.ARCHIVE_FILE) + '.idx')
        return index !== null && index.ok
      }
      if (!head.ok) return false
      const etag: string = head.headers['etag'] ?? ''
      const stored: string = PreferencesUtil.getCloudRemoteEtag()
      return etag.length > 0 && stored.length > 0 && etag !== stored
    } catch (_e) {
      return false
    }
  }

  /** Reachability + archive-existence probe used by the connect button. */
  static async probeCloudLibrary(): Promise<CloudSyncResult> {
    const result: CloudSyncResult = new CloudSyncResult()
    try {
      const client: CloudStorageClient = CloudSyncService.clientFromConfig()
      const path: string = CloudSyncService.remotePath(CloudSyncService.ARCHIVE_FILE)
      let head: WebDavResponse | null = await client.head(path)
      if (head === null) head = await client.head(path + '.idx')
      if (head === null) {
        result.success = true
        result.cloudHasArchive = false
        return result
      }
      if (!head.ok) {
        result.success = false
        result.message = CloudSyncService.httpErrorMessage(head)
        return result
      }
      result.success = true
      result.cloudHasArchive = true
    } catch (e) {
      result.success = false
      result.message = (e as Error).message
    }
    return result
  }

  // GET can be forbidden for directories even when DAV collection
  // access is granted. Do not try to create a permission-denied ancestor.
  private static checkMirrorListing(listing: WebDavListResult): void {
    if (listing.status === 429 || listing.status === 503 || listing.backoffStatus === 429 ||
      listing.backoffStatus === 503) throw new Error(CloudSyncService.MIRROR_PAUSED)
  }

  private static async probeFolder(client: CloudStorageClient, path: string, mirror: boolean = false): Promise<number> {
    const response: WebDavResponse | null = await client.getText(path + '/')
    if (mirror && client instanceof WebDavClient) CloudSyncService.checkMirrorBackoff(response)
    if (response?.ok) return 200
    if (client instanceof WebDavClient && (response?.status === 403 || response?.status === 405)) {
      const listing: WebDavListResult = await client.listCollection(path, true)
      if (mirror) CloudSyncService.checkMirrorListing(listing)
      if (listing.ok) return 200
      if (listing.status === 404 || listing.targetStatus === 404) return 404
      if (listing.status >= 200 && listing.status < 300) {
        throw new Error('WebDAV directory could not be verified: ' + path)
      }
    }
    return response?.status ?? 404
  }

  private static async ensureFolderPath(context: common.UIAbilityContext,
    client: CloudStorageClient, segments: Array<string>, refresh: boolean = false,
    reservePair: boolean = false): Promise<boolean> {
    // The WebDAV server URL already identifies the mounted collection.
    // Create every component below it, including the configured root
    // when the first-run connection check passes an empty subpath.
    const root: string = CloudSyncService.remoteDirName()
    const dav: boolean = client instanceof WebDavClient
    const prefix: string = dav ? PreferencesUtil.cloudTargetPrefix() : ''
    let roots: string[] = dav && root ? root.split('/').filter((s: string): boolean => !!s) : []
    const rootDepth: number = roots.length
    let cumulative: string = dav ? '' : root
    let skippedParent: boolean = false
    const probed: Map<string, number> = new Map<string, number>()
    // A share may grant access only below an unreadable ancestor. Probe
    // the configured directory first, then create only missing levels.
    if (roots.length > 1) {
      const start: number = refresh ? roots.length : CloudSyncService.rootProbeDepth.get(prefix) ?? roots.length
      CloudSyncService.rootProbeDepth.delete(prefix)
      for (let depth: number = Math.min(start, roots.length); depth > 1; depth--) {
        const path: string = roots.slice(0, depth).join('/')
        const cached: boolean = !refresh && CloudSyncService.ensuredFolders[prefix + path] === true
        if (!cached && WebDavClient.budgetExhausted(2)) {
          CloudSyncService.rootProbeDepth.set(prefix, depth)
          throw new Error(CloudSyncService.MIRROR_PAUSED)
        }
        const status: number = cached ? 200 : await CloudSyncService.probeFolder(client, path, reservePair)
        if (status === 200) {
          skippedParent = cached
          CloudSyncService.ensuredFolders[prefix + path] = true
          cumulative = path
          roots = roots.slice(depth)
          break
        }
        probed.set(path, status)
        if (depth === roots.length && status === 403) {
          // A write-only share can still allow MKCOL on the configured
          // target. Never escalate that attempt to the parent directories.
          cumulative = roots.slice(0, -1).join('/')
          roots = roots.slice(-1)
          break
        }
      }
    }
    const chain: string[] = roots.concat(segments)
    let restored: boolean = false
    for (let i: number = 0; i < chain.length; i++) {
      const segment: string = i < roots.length ? chain[i] : chain[i].trim()
      if (segment.length === 0) {
        continue
      }
      cumulative = cumulative.length > 0 ? cumulative + '/' + segment : segment
      const key: string = prefix + cumulative
      if (!refresh && CloudSyncService.ensuredFolders[key] === true) {
        skippedParent = true
        continue
      }
      // Deep trees can themselves span a window. Keep successful directory
      // probes in the cache, but leave room for both files before starting.
      if (dav && WebDavClient.budgetExhausted(reservePair ? 11 : 3)) {
        if (i < roots.length) CloudSyncService.rootProbeDepth.set(prefix, rootDepth - roots.length + i + 1)
        throw new Error(CloudSyncService.MIRROR_PAUSED)
      }
      const status: number = probed.get(cumulative) ?? await CloudSyncService.probeFolder(client, cumulative, reservePair)
      if (status === 200) {
        CloudSyncService.ensuredFolders[key] = true
        continue
      }
      if (dav && status === 403 && i + 1 < roots.length) continue
      const created: WebDavResponse = await client.makeCollection(cumulative)
      if (dav && reservePair) CloudSyncService.checkMirrorBackoff(created)
      if (dav && created.status === 405) {
        // MKCOL also returns 405 for existing files and unsupported
        // methods. Only cache a directory confirmed after the conflict.
        if (WebDavClient.budgetExhausted()) throw new Error(CloudSyncService.MIRROR_PAUSED)
        const verified: WebDavListResult = await (client as WebDavClient).listCollection(cumulative, true)
        if (reservePair) CloudSyncService.checkMirrorListing(verified)
        if (!verified.ok) {
          throw new Error('WebDAV directory could not be verified: ' + cumulative)
        }
      }
      if (!created.ok && created.status !== 405) {
        if (i + 1 < roots.length && created.status === 403) continue
        // A new child can encounter a missing cached ancestor before
        // there is any PUT to invalidate the cache. Probe from the top
        // once and leave the cache empty if this window cannot fit it.
        if (skippedParent && client instanceof WebDavClient && (created.status === 409 || created.status === 404)) {
          CloudSyncService.ensuredFolders = {}
          if (!WebDavClient.budgetExhausted(chain.length * 3 + 8)) {
            return await CloudSyncService.ensureFolderPath(context, client, segments, true, reservePair)
          }
        }
        throw new Error((created.status === 409 ?
          CloudSyncService.httpErrorMessage(created) :
          I18nUtil.getString(context,
            $r('app.string.cloud_err_folder_missing').id) +
          ` (${cumulative}) HTTP ${created.status}`) +
          (created.errorMessage.length > 0 ? ' ' + created.errorMessage : ''))
      }
      if (created.ok) restored = true
      CloudSyncService.ensuredFolders[key] = true
    }
    return restored
  }

  private static async putMirrorDav(context: common.UIAbilityContext, client: WebDavClient,
    plan: MirrorItemPlan, file: MirrorFile, bytes: ArrayBuffer, etag: string, companionTag: string): Promise<WebDavResponse> {
    const wire: string = CloudSyncService.remotePath(file.remote)
    const companion: string = CloudSyncService.remotePath(plan.files[file.isMetadata ? 0 : 1].remote)
    const condition: string = file.isMetadata || companionTag ? client.taggedFileCondition(companion, companionTag) : ''
    for (let attempt: number = 0; ; attempt++) {
      const response: WebDavResponse = file.isMetadata ?
        await client.putTextIfMatch(wire, file.text, etag, condition) :
        await client.putBufferIfMatch(wire, bytes, etag, condition)
      if (response.status !== 409 && response.status !== 404) return response
      // The server may have lost a whole collection after a previous
      // successful MKCOL. Never retry a plain conflict without evidence.
      CloudSyncService.ensuredFolders = {}
      const depth: number = plan.segments.length + CloudSyncService.remoteDirName().split('/').length
      if (attempt > 0 || file.isMetadata || WebDavClient.budgetExhausted(depth * 3 + 5) ||
        !await CloudSyncService.ensureFolderPath(context, client, plan.segments, true, true)) return response
    }
  }

  private static async mirrorMetadataSuffix(text: string): Promise<string> {
    // The export timestamp is regenerated on every pass. Only ignore
    // that field in the header, never annotations or other item data.
    const end: number = text.indexOf('\n')
    const stable: string = end < 0 ? text :
      text.substring(0, end).replace(/"exportedAt":\d+/, '"exportedAt":0') + text.substring(end)
    return ':' + await Sha256Compat.hashString(stable)
  }

  // Keep the exact remote hash first and normalized local hash last,
  // as in older receipts. Only verified DAV metadata has the middle
  // fields. Persist a neutral baseline independently of local edits.
  private static mirrorNeutralDigest(receipt: string): string {
    const parts: string[] = receipt.split(':')
    return parts.length === 4 && parts[1] === 'dav2' ? parts[2] : ''
  }

  private static verifiedMirrorReceipt(receipt: string): boolean {
    return /^[a-f0-9]{64}:dav2:(?:[a-f0-9]{64})?:[a-f0-9]{64}$/.test(receipt)
  }

  // Local database IDs and attachment storage handles differ across
  // devices. Ignore just those fields on an otherwise identical one-item
  // export. Keep the origin, citation, PDF digest, notes and annotations
  // in the comparison. Never treat a citation alone as ownership proof.
  private static portableMirrorDescriptor(text: string, revision?: MirrorRevision): string {
    const lines: string[] = text.trim().split('\n')
    if (lines.length !== 3 || lines[1].length > CloudSyncService.MIRROR_JSONL_MAX_CHARS) return ''
    try {
      const header: MirrorArchiveRecord = JSON.parse(lines[0]) as MirrorArchiveRecord
      const end: MirrorArchiveRecord = JSON.parse(lines[2]) as MirrorArchiveRecord
      if (header.recordType !== 'header' || header.kind !== 'citeora-library' || header.schemaVersion !== 2 ||
        end.recordType !== 'end' || end.itemCount !== 1 || end.attachmentCount !== 1) return ''
      const record: MirrorArchiveRecord = JSON.parse(lines[1]) as MirrorArchiveRecord
      const item: MirrorArchiveItem = record.item
      if (record.recordType !== 'item' || (!item.item.doi?.trim() && (!record.origin || !item.item.title?.trim())) ||
        item.attachments.length !== 1 || item.sourceId !== item.item.id ||
        !Number.isSafeInteger(item.sourceId) || item.sourceId <= 0) return ''
      const entry: MirrorArchiveAttachment = item.attachments[0]
      const row: Attachment = entry.attachment
      if (row.itemId !== item.sourceId || !row.id || !/^[a-f0-9]{64}$/.test(entry.sha256)) return ''
      const prefix: string = 'files/' + LibraryTransferService.safeSegment(row.id, 'attachment') + '/'
      const fileName: string = LibraryTransferService.safeSegment(row.fileName, 'original.pdf')
      if (entry.relativePath !== prefix + fileName) return ''
      // Tags and notes have their own device-local rows. Keep names,
      // content, timestamps and all other fields in the comparison.
      if (item.tags) {
        for (const tag of item.tags) {
          if (!Number.isSafeInteger(tag.id) || tag.id <= 0 || !tag.name?.trim()) return ''
          tag.id = 0
        }
      }
      if (item.notes) {
        const normalized: Note[] = []
        for (const note of item.notes) {
          if (typeof note === 'string') continue
          if (!Number.isSafeInteger(note.id) || note.id <= 0 || note.articleId !== item.sourceId ||
            note.type !== 'item' || typeof note.content !== 'string') return ''
          note.id = 0
          note.articleId = 0
          normalized.push(note)
        }
        // The database orders only by modified time. Equal-time rows
        // can arrive in a different order after a peer imports them.
        if (normalized.length === item.notes.length && normalized.length > 1) {
          normalized.sort((a: Note, b: Note): number => {
            if (a.dateModified !== b.dateModified) return b.dateModified - a.dateModified
            if (a.dateAdded !== b.dateAdded) return b.dateAdded - a.dateAdded
            return a.content < b.content ? -1 : a.content > b.content ? 1 : 0
          })
          item.notes = normalized
        }
      }
      item.item.id = 0
      item.sourceId = 0
      // The exact mirror directory already identifies the primary
      // collection. Secondary memberships cannot be proven from its path.
      if (Array.isArray(item.collectionIds) && item.collectionIds.length === 1) {
        if (!Number.isSafeInteger(item.collectionIds[0]) || item.collectionIds[0] <= 0) return ''
        item.collectionIds = [0]
      }
      row.itemId = 0
      row.id = ''
      row.relativePath = ''
      entry.relativePath = fileName
      if (revision && !item.item.doi?.trim()) {
        revision.origin = record.origin
        revision.pdfDigest = entry.sha256
      }
      if (record.origin && DBHelper.validItemOrigin(record.origin)) record.origin = record.origin.toLowerCase()
      lines[0] = lines[0].replace(/"exportedAt":\d+/, '"exportedAt":0')
      lines[1] = JSON.stringify(record)
      return lines.join('\n')
    } catch (_invalidDescriptor) {
      return ''
    }
  }

  private static async portableDigest(text: string, revision?: MirrorRevision): Promise<string> {
    const descriptor: string = CloudSyncService.portableMirrorDescriptor(text, revision)
    return descriptor ? await Sha256Compat.hashString(descriptor) : ''
  }

  private static sameMirrorDescriptor(remote: string, local: string): boolean {
    const expected: string = CloudSyncService.portableMirrorDescriptor(local)
    return expected.length > 0 && CloudSyncService.portableMirrorDescriptor(remote) === expected
  }

  // A PDF with unchanged history only needs the DB generation
  // confirmation. It does not invalidate a previously verified pair or
  // require another daemon round when nothing was written.
  private static mirrorRevisionChanged(pins: Map<Attachment, string>, sizes: Map<Attachment, number>): boolean {
    if (sizes.size > 0) return true
    for (const row of Array.from(pins.keys())) {
      const history: string[] = (pins.get(row) ?? '').split('\n')
      if (history.length !== 3 || !history[0] || history[0] !== history[1] ||
        (row.promotionDigest && row.promotionDigest !== history[0])) return true
    }
    return false
  }

  // Some servers omit the validator on PUT but supply it on GET. A fresh
  // tag alone may identify a concurrent delivery, so compare the bytes too.
  private static async readMirrorRevision(client: WebDavClient, wire: string,
    expected: string = '', size: number = 0, metadataRange: boolean = false,
    hashMetadata: boolean = metadataRange, descriptorLength: number = 0): Promise<MirrorRevision> {
    const scope: string = PreferencesUtil.cloudTargetPrefix()
    let range: MirrorRange | undefined = CloudSyncService.mirrorRanges.get(scope)
    // A descriptor may finish several windows after its PDF. The caller
    // has just read the current PDF tag. Reuse its exact digest only for
    // that same strong revision, without consuming the descriptor cursor.
    if (range && range.checkedPdf === wire && range.checkedTag === expected && WebDavClient.isStrongEtag(expected)) {
      return { etag: expected, digest: range.checkedDigest }
    }
    if (range?.wire !== wire) range = undefined
    if (range) CloudSyncService.mirrorRanges.delete(scope)
    if (!range || range.etag !== expected || (hashMetadata && !range.metadataHasher)) {
      const read: WebDavResponse | null = metadataRange ? null : await client.getBuffer(wire)
      CloudSyncService.checkMirrorBackoff(read)
      if (read?.status === 200) {
        const tag: string = read.headers['etag'] ?? ''
        if (!WebDavClient.isStrongEtag(tag) || (expected && tag !== expected)) {
          throw new Error('Unverified WebDAV mirror revision')
        }
        return { etag: tag, digest: await CloudSyncService.bufferDigest(read.body) }
      }
      if (!metadataRange && read?.status !== 409) throw new Error('WebDAV mirror read failed')
      let tag: string = expected
      if (!tag) {
        const head: WebDavResponse | null = await client.head(wire)
        CloudSyncService.checkMirrorBackoff(head)
        if (head?.ok) tag = head.headers['etag'] ?? ''
      }
      if (!WebDavClient.isStrongEtag(tag)) throw new Error('Unverified WebDAV mirror revision')
      range = new MirrorRange()
      if (hashMetadata) range.metadataHasher = Sha256Compat.createHasher()
      range.wire = wire
      range.etag = tag
      range.total = size
    }
    // Keep room for the second member of the pair and its receipt.
    while (!range.total || range.offset < range.total) {
      if (WebDavClient.budgetExhausted(6)) {
        CloudSyncService.mirrorRanges.set(scope, range)
        throw new Error(CloudSyncService.MIRROR_PAUSED)
      }
      const end: number = range.total ? Math.min(range.total - 1,
        range.offset + CloudSyncService.RANGE_CHUNK - 1) : 0
      const part: WebDavResponse = await client.getBufferRange(wire, range.offset, end, 60000, range.etag)
      if (part.budgetPaused || part.status === 429 || part.status === 503) {
        CloudSyncService.mirrorRanges.set(scope, range)
        CloudSyncService.checkMirrorBackoff(part)
      }
      const contentRange: string = part.headers['content-range'] ?? ''
      if (!range.total) range.total = Number(contentRange.substring(contentRange.lastIndexOf('/') + 1))
      if (!Number.isSafeInteger(range.total) || range.total <= 0 || part.status !== 206 ||
        part.headers['etag'] !== range.etag || part.body.byteLength !== end - range.offset + 1 ||
        contentRange !== `bytes ${range.offset}-${end}/${range.total}`) {
        throw new Error('Invalid WebDAV mirror range')
      }
      const bytes: Uint8Array = new Uint8Array(part.body)
      await range.hasher.update(bytes)
      if (range.metadataHasher) {
        // UTF-8 needs at most three bytes per UTF-16 code unit. Leave
        // room for differing local file handles and numeric row IDs.
        const limit: number = Math.max(1024 * 1024, descriptorLength * 3 + 32768)
        // Whole reads accept leading JSON whitespace. The range probe
        // sees only the first byte, which need not be the opening brace.
        if (range.offset === 0 && range.total <= limit &&
          (bytes[0] === 123 || bytes[0] === 32 || bytes[0] === 9 || bytes[0] === 10 || bytes[0] === 13 ||
            bytes[0] === 0xef)) {
          range.descriptorBytes = new Uint8Array(range.total)
        }
        range.descriptorBytes?.set(bytes, range.offset)
        // The regenerated JSONL header differs only at exportedAt. Keep
        // its bytes across slices without decoding partial UTF-8 characters.
        let start: number = 0
        if (!range.metadataBody && !range.longHeader) {
          while (start < bytes.length && bytes[start] !== 10) {
            if (range.metadataHeader.length >= 4096) {
              // Never grow the streaming header without a bound. For a
              // retained JSONL descriptor use the whole-read comparator.
              if (!range.descriptorBytes) throw new Error('Invalid mirror metadata header')
              range.longHeader = true
              break
            }
            range.metadataHeader += String.fromCharCode(bytes[start++])
          }
          if (!range.longHeader && (start < bytes.length || end + 1 === range.total)) {
            const header: string = start === bytes.length ? range.metadataHeader :
              range.metadataHeader.replace(/"exportedAt":\d+/, '"exportedAt":0')
            const raw: Uint8Array = new Uint8Array(header.length)
            for (let i: number = 0; i < header.length; i++) raw[i] = header.charCodeAt(i)
            if (raw.length) await range.metadataHasher.update(raw)
            range.metadataBody = true
          }
        }
        if (!range.longHeader && start < bytes.length) await range.metadataHasher.update(bytes.subarray(start))
      }
      range.offset = end + 1
    }
    const revision: MirrorRevision = { etag: range.etag, digest: await range.hasher.digestHex() }
    if (range.metadataHasher && !range.longHeader) revision.suffix = ':' + await range.metadataHasher.digestHex()
    if (range.descriptorBytes) {
      const decoder: util.TextDecoder = new util.TextDecoder('utf-8')
      const descriptor: string = decoder.decodeToString(range.descriptorBytes)
      if (range.longHeader) revision.suffix = await CloudSyncService.mirrorMetadataSuffix(descriptor)
      revision.portableDigest = await CloudSyncService.portableDigest(descriptor, revision)
    }
    return revision
  }

  private static checkMirrorBackoff(response: WebDavResponse | null): void {
    if (response?.budgetPaused || response?.status === 429 || response?.status === 503) {
      const pause: Error = new Error(CloudSyncService.MIRROR_PAUSED)
      if (!response?.budgetPaused) pause.name = CloudSyncService.MIRROR_SERVER_BACKOFF
      throw pause
    }
  }

  private static async mirrorHead(client: CloudStorageClient, remote: string): Promise<string | null> {
    if (CloudSyncService.requestBudgetExhausted(client)) throw new Error(CloudSyncService.MIRROR_PAUSED)
    const head: WebDavResponse | null = await client.head(CloudSyncService.remotePath(remote))
    if (head === null || head.status === 404) return null
    if (client instanceof WebDavClient) CloudSyncService.checkMirrorBackoff(head)
    if (!head.ok) throw new Error('HTTP ' + head.status.toString())
    return head.headers['etag'] ?? ''
  }

  private static async prepareMirrorTarget(client: CloudStorageClient, file: MirrorFile,
    huawei: boolean): Promise<MirrorTarget> {
    const target: MirrorTarget = new MirrorTarget()
    const path: string = CloudSyncService.dbRemotePath(file.remote)
    const saved: CloudSyncObjectRecord | null =
      await DBHelper.queryZipReceipt(path) ?? await DBHelper.queryZipReceipt(path, true)
    const previous: string = saved?.sha256.split(':')[0] ?? ''
    const suffix: string = file.isMetadata ? await CloudSyncService.mirrorMetadataSuffix(file.text) : ''
    const baseline: string = file.neutralDigest ?? CloudSyncService.mirrorNeutralDigest(saved?.sha256 ?? '')
    const stamp: string = !huawei && file.isMetadata ? ':dav2:' + baseline + suffix : suffix
    const desired: string = file.isMetadata ? await Sha256Compat.hashString(file.text) : file.sha256
    file.sha256 = desired + stamp
    const recorded: string = file.isMetadata ? previous + stamp : desired
    const pending: MirrorUploadRecord | undefined = CloudSyncService.unrecordedMirrorWrites.get(path)
    // A cached receipt alone cannot establish that the PDF still exists
    // beside the descriptor, even when only annotations have changed.
    const head: string | null = await CloudSyncService.mirrorHead(client, file.remote)
    if (head === null) {
      CloudSyncService.unrecordedMirrorWrites.delete(path)
      return target
    }
    if (!head || (!huawei && !WebDavClient.isStrongEtag(head)) || (saved && saved.itemId !== file.itemId)) {
      throw new Error('Unverified cloud mirror owner')
    }
    target.etag = head
    if (huawei) target.predecessor = await CloudSyncService.mountedDigest(client, file.remote)
    const wire: string = CloudSyncService.remotePath(file.remote)
    if (pending && (pending.etag === head || (!huawei && !pending.etag)) && pending.itemId === file.itemId &&
      pending.itemKey === file.itemKey && pending.attachmentId === file.attachmentId) {
      if (!huawei) {
        target.predecessor = (await CloudSyncService.readMirrorRevision(client as WebDavClient, wire, head)).digest
      }
      if (pending.sha256.split(':')[0] !== target.predecessor) throw new Error('Cloud mirror file changed')
      // The local item can have advanced again while the DB was unavailable.
      // Only a byte-for-byte match authorizes replacing our prior write.
      if (pending.sha256 === (file.isMetadata ? target.predecessor + stamp : desired)) {
        target.staged = true
        file.sha256 = pending.sha256
      }
      return target
    }
    // A folder is shared by equal PDF bytes, not necessarily by equal
    // literature identities. Never treat a freshly observed digest as
    // permission to replace an unknown file.
    let owned: boolean = !!saved && !!previous &&
      (huawei ? previous === target.predecessor : saved.etag === head)
    if (owned && saved && file.isMetadata && !huawei && !CloudSyncService.verifiedMirrorReceipt(saved.sha256)) {
      // Older versions could associate another folder's metadata hash
      // with this path's ETag. Revalidate once before trusting that tag
      // for an unchanged receipt or for a conditional replacement.
      const read: MirrorRevision = file.recovered?.path === path && file.recovered.etag === head ?
        file.recovered : await CloudSyncService.readMirrorRevision(client as WebDavClient, wire, head)
      if (read.digest !== previous) throw new Error('Cloud mirror metadata changed')
      target.predecessor = read.digest
    }
    if (!owned && !huawei && saved && previous && !WebDavClient.isStrongEtag(saved.etag)) {
      // A stale receipt and a regenerated header can require both the
      // exact and normalized hash. Complete them in the same range pass.
      const read: MirrorRevision = await CloudSyncService.readMirrorRevision(
        client as WebDavClient, wire, head, 0, false, file.isMetadata, file.text.length)
      target.predecessor = read.digest
      owned = target.predecessor === previous
      if (!owned && file.isMetadata && read.suffix) {
        if (read.suffix !== suffix && (!read.portableDigest ||
          read.portableDigest !== await CloudSyncService.portableDigest(file.text))) {
          throw new Error('Cloud mirror metadata changed')
        }
        target.staged = true
        file.sha256 = read.digest + stamp
        return target
      }
      if (owned && (saved.sha256 === recorded || (file.isMetadata && saved.sha256.endsWith(suffix)))) {
        target.staged = true
        file.sha256 = recorded
      }
    }
    if (owned && saved) {
      if (saved.etag === head) {
        if (!huawei && file.isMetadata && saved.sha256 !== recorded && saved.sha256.endsWith(suffix)) {
          // A verified legacy receipt or changed baseline only needs a
          // local update. Do not rewrite the remote export timestamp.
          target.staged = true
          file.sha256 = recorded
          return target
        }
        target.current = await DBHelper.isCloudSyncObjectCurrent(path, recorded, file.revision)
        target.staged = huawei && !target.current &&
          await DBHelper.isCloudSyncObjectCurrent(path, recorded, file.revision, 'staged')
        // A newly disambiguated citation can acquire a different address
        // without changing its PDF or revision. Reconfirm the pair and
        // rebind its receipt without uploading identical bytes again.
        if (target.current && ((saved.itemKey !== undefined && saved.itemKey !== file.itemKey) ||
          (saved.attachmentId !== undefined && saved.attachmentId !== file.attachmentId))) {
          target.current = false
          target.staged = true
        }
        if (target.current || target.staged) file.sha256 = recorded
      }
      return target
    }
    // A crash or failed DB write can leave a completed upload without a
    // matching receipt. Rejoin it only after comparing the actual content,
    // and still obtain the Huawei daemon's confirmation before committing.
    if (file.isMetadata && target.predecessor !== desired) {
      if (!huawei && file.recovered?.path === path && file.recovered.etag === head && (file.recovered.suffix === suffix ||
        (file.recovered.portableDigest && file.recovered.portableDigest === await CloudSyncService.portableDigest(file.text)))) {
        file.sha256 = file.recovered.digest + stamp
        target.staged = true
        return target
      }
      const read: WebDavResponse | null = await client.getText(wire)
      if (!huawei) CloudSyncService.checkMirrorBackoff(read)
      if (!huawei && read?.status === 409) {
        const revision: MirrorRevision = await CloudSyncService.readMirrorRevision(
          client as WebDavClient, wire, head, 0, true, true, file.text.length)
        if (revision.suffix !== suffix && (!revision.portableDigest ||
          revision.portableDigest !== await CloudSyncService.portableDigest(file.text))) {
          throw new Error('Cloud mirror metadata changed')
        }
        file.sha256 = revision.digest + stamp
        target.staged = true
        return target
      }
      if (!read?.ok || (!huawei && read.headers['etag'] !== head) ||
        (await CloudSyncService.mirrorMetadataSuffix(read.bodyText) !== suffix &&
          !CloudSyncService.sameMirrorDescriptor(read.bodyText, file.text))) {
        throw new Error('Cloud mirror metadata changed')
      }
      const exact: string = await Sha256Compat.hashString(read.bodyText)
      if (huawei && exact !== target.predecessor) throw new Error('Cloud mirror file changed')
      file.sha256 = exact + stamp
    } else if (!file.isMetadata) {
      if (!huawei && !target.predecessor) {
        target.predecessor = file.recovered?.path === path && file.recovered.etag === head ? file.recovered.digest :
          (await CloudSyncService.readMirrorRevision(client as WebDavClient, wire, head)).digest
      }
      if (target.predecessor !== desired) throw new Error('Cloud mirror file changed')
    }
    target.staged = true
    return target
  }

  // Read the PDF under a condition on its descriptor. If the descriptor
  // tag cannot be represented in DAV If, read it again after the PDF.
  private static async checkMirrorPair(client: WebDavClient, plan: MirrorItemPlan,
    firstTag: string, secondTag: string, published: number = -1): Promise<void> {
    // On PUT, check the unchanged companion first under the new revision,
    // then the written member in case this server ignores DAV If on HEAD.
    const first: string = plan.files[published === 0 ? 1 : 0].remote
    const second: string = plan.files[published === 0 ? 0 : 1].remote
    const condition: string = client.companionReadCondition(CloudSyncService.remotePath(second), secondTag)
    const checked: WebDavResponse | null = await client.head(CloudSyncService.remotePath(first), condition)
    CloudSyncService.checkMirrorBackoff(checked)
    if (!checked?.ok || checked.headers['etag'] !== firstTag) {
      await DBHelper.markCloudSyncObjectPending(CloudSyncService.dbRemotePath(checked?.status === 412 ? second : first))
      throw new Error('Cloud mirror pair changed during verification')
    }
    if (!condition || published >= 0) {
      const reverse: string = client.companionReadCondition(CloudSyncService.remotePath(first), firstTag)
      const last: WebDavResponse | null = await client.head(CloudSyncService.remotePath(second), reverse)
      CloudSyncService.checkMirrorBackoff(last)
      if (!last?.ok || last.headers['etag'] !== secondTag) {
        await DBHelper.markCloudSyncObjectPending(CloudSyncService.dbRemotePath(last?.status === 412 ? first : second))
        throw new Error('Cloud mirror pair changed during verification')
      }
    }
  }

  private static async checkRecordedPair(client: WebDavClient, plan: MirrorItemPlan,
    listing?: WebDavListResult): Promise<string> {
    const tags: string[] = []
    for (const file of plan.files) {
      const key: string = CloudSyncService.dbRemotePath(file.remote)
      const row: CloudSyncObjectRecord | null = await DBHelper.queryZipReceipt(key)
      if (!row || row.itemId !== file.itemId || !WebDavClient.isStrongEtag(row.etag) ||
        (file.isMetadata ? !row.sha256.endsWith(await CloudSyncService.mirrorMetadataSuffix(file.text)) :
          row.sha256 !== file.sha256)) throw new Error('Cloud mirror receipt changed')
      tags.push(row.etag)
    }
    // A final read-only refresh can check both strong revisions in one
    // Depth: 1 listing. Never use a listing as a DELETE precondition.
    // Missing, ambiguous or stale properties require direct HEAD checks.
    if (listing?.ok) {
      let matched: number = 0
      for (let i: number = 0; i < plan.files.length; i++) {
        const path: string = plan.files[i].remote
        const name: string = path.substring(path.lastIndexOf('/') + 1)
        const members: WebDavEntry[] = listing.entries.filter((entry: WebDavEntry): boolean => entry.name === name)
        if (members.length === 1 && !members[0].isCollection && members[0].etag === tags[i]) matched++
      }
      if (matched === plan.files.length) return ''
    }
    const meta: string = plan.files[1].remote
    // Some servers ignore If even on a successful HEAD. Observe the
    // actual metadata revision as well as the conditional PDF response.
    if (await CloudSyncService.mirrorHead(client, meta) !== tags[1]) {
      await DBHelper.markCloudSyncObjectPending(CloudSyncService.dbRemotePath(meta))
      throw new Error('Cloud mirror descriptor changed')
    }
    await CloudSyncService.checkMirrorPair(client, plan, tags[0], tags[1])
    // Consecutive HEADs suffice for read-only checks. Deleting the old
    // copy requires both replacement revisions in the same DAV If header.
    const pdfGuard: string = client.companionReadCondition(CloudSyncService.remotePath(plan.files[0].remote), tags[0])
    const metaGuard: string = client.companionReadCondition(CloudSyncService.remotePath(meta), tags[1])
    return pdfGuard && metaGuard ? pdfGuard + ' ' + metaGuard : ''
  }

  private static async retireMirrorFile(client: CloudStorageClient, remote: string,
    replacements: Map<string, MirrorItemPlan>, blockedDescriptor: boolean): Promise<string> {
    const path: string = CloudSyncService.dbRemotePath(remote)
    const saved: CloudSyncObjectRecord | null =
      await DBHelper.queryZipReceipt(path) ?? await DBHelper.queryZipReceipt(path, true)
    const pending: MirrorUploadRecord | undefined = CloudSyncService.unrecordedMirrorWrites.get(path)
    if (pending && saved && saved.itemId !== pending.itemId) return 'conflict'
    // Older builds stored no metadata digest and a compatibility index
    // alone carries no ownership proof. Retire that obsolete tracking only.
    const digest: string = (pending?.sha256 ?? saved?.sha256 ?? '').split(':')[0]
    const expected: string = pending?.etag ?? saved?.etag ?? ''
    const recoverTag: boolean = client instanceof WebDavClient && !WebDavClient.isStrongEtag(expected) && !!digest
    if (!recoverTag && (!expected || (client instanceof WebDavClient ?
      !WebDavClient.isStrongEtag(expected) : !digest))) return pending ? 'conflict' : 'untracked'
    const tag: string | null = await CloudSyncService.mirrorHead(client, remote)
    if (tag === null) return 'absent'
    // A previous upload or a compatibility index names a path, not the
    // current owner. Preserve unverified and independently replaced files.
    if (!tag || (!recoverTag && expected !== tag)) return 'conflict'
    const wire: string = CloudSyncService.remotePath(remote)
    let response: WebDavResponse
    if (client instanceof WebDavClient) {
      // The first operation after upgrading can be retirement. An old
      // ETag alone cannot authorize deleting either half of a pair if
      // the descriptor receipt was taken from its sibling.
      const metadata: boolean = remote.endsWith('/metadata.json')
      if (metadata && blockedDescriptor && /[\[\]]/.test(tag)) return 'conflict'
      let oldDescriptor: string = ''
      let oldTag: string = ''
      let bracketGuard: string = ''
      if (pending || recoverTag || (metadata && !CloudSyncService.verifiedMirrorReceipt(saved?.sha256 ?? ''))) {
        if (!WebDavClient.isStrongEtag(tag) ||
          (await CloudSyncService.readMirrorRevision(client, wire, tag)).digest !== digest) return 'conflict'
      }
      if (!metadata) {
        const remoteMeta: string = remote.substring(0, remote.lastIndexOf('/') + 1) + 'metadata.json'
        // A crash between PUT and the receipt write can leave a real
        // descriptor without a database row. Only a remote miss proves
        // that there is no companion to protect.
        const current: string | null = await CloudSyncService.mirrorHead(client, remoteMeta)
        if (current !== null) {
          const key: string = CloudSyncService.dbRemotePath(remoteMeta)
          const companion: CloudSyncObjectRecord | null =
            await DBHelper.queryZipReceipt(key) ?? await DBHelper.queryZipReceipt(key, true)
          const upload: MirrorUploadRecord | undefined = CloudSyncService.unrecordedMirrorWrites.get(key)
          const owner: number = pending?.itemId ?? saved?.itemId ?? 0
          if (!owner || (!upload && !companion) || (upload && upload.itemId !== owner) ||
            (companion && companion.itemId !== owner)) return 'conflict'
          const receipt: string = upload?.sha256 ?? companion?.sha256 ?? ''
          const expectedMeta: string = upload?.etag ?? companion?.etag ?? ''
          const strong: boolean = WebDavClient.isStrongEtag(expectedMeta)
          if (!WebDavClient.isStrongEtag(current) || (strong && expectedMeta !== current)) return 'conflict'
          if (upload || !strong || !CloudSyncService.verifiedMirrorReceipt(receipt)) {
            if (WebDavClient.budgetExhausted()) throw new Error(CloudSyncService.MIRROR_PAUSED)
            const revision: MirrorRevision = await CloudSyncService.readMirrorRevision(client,
              CloudSyncService.remotePath(remoteMeta), current)
            if (revision.digest !== receipt.split(':')[0]) return 'conflict'
          }
          oldDescriptor = remoteMeta
          oldTag = current
          if (/[\[\]]/.test(current)) {
            // Removing metadata first leaves no atomic guard against a
            // peer recreating it between the last HEAD and PDF DELETE.
            // Refuse ambiguous or ignored If syntax without mutating either file.
            if (WebDavClient.budgetExhausted(2)) throw new Error(CloudSyncService.MIRROR_PAUSED)
            const descriptor: string = CloudSyncService.remotePath(remoteMeta)
            bracketGuard = client.retirementCondition(descriptor, current)
            const negative: WebDavResponse | null = await client.head(wire,
              client.retirementCondition(descriptor, current, true))
            CloudSyncService.checkMirrorBackoff(negative)
            if (negative?.status !== 412) return 'conflict'
            const positive: WebDavResponse | null = await client.head(wire, bracketGuard)
            CloudSyncService.checkMirrorBackoff(positive)
            if (!positive?.ok || positive.headers['etag'] !== tag) return 'conflict'
          }
        }
      }
      // Revalidate the exact replacement just before deleting either old
      // file. The scan or even the old file's digest can span windows.
      const owner: number = pending?.itemId ?? saved?.itemId ?? 0
      const attachment: string = pending?.attachmentId ?? saved?.attachmentId ?? ''
      const segments: string[] = remote.split('/')
      const folder: string = segments[segments.length - 2]
      // Re-importing the same bytes can assign a different local attachment
      // ID. That must not turn a move into an unconditional deletion.
      const byId: MirrorItemPlan | undefined = attachment ? replacements.get(owner + ':' + attachment) : undefined
      const local: MirrorItemPlan | undefined = byId ?? replacements.get(owner + ':digest:' + digest) ??
        replacements.get(owner + ':folder:' + folder)
      // Re-import can replace the article ID as well. Bind the old PDF by
      // full digest and its descriptor by the shared digest folder. A
      // collision must not silently choose another article's replacement.
      const baseFolder: string = folder.replace(/-[a-f0-9]{16}$/, '')
      const global: string = remote.endsWith('/metadata.json') || !digest ? 'folder:' + baseFolder : 'digest:' + digest
      const identity: string = pending?.itemKey ?? saved?.itemKey ?? ''
      const exact: string = JSON.stringify([identity, global])
      const sameOwner: MirrorItemPlan | undefined = local ?? replacements.get(exact)
      const shared: boolean = replacements.has('ambiguous:' + global)
      if (!local && replacements.has('ambiguous:' + exact)) return 'conflict'
      // Multiple surviving articles can share a PDF. If the receipt's
      // distinct owner has left the library this is a retirement, not an
      // ambiguous move. Still require a verified surviving copy on DELETE.
      if (!sameOwner && shared && (!identity || replacements.has('identity:' + identity))) return 'conflict'
      const next: MirrorItemPlan | undefined = sameOwner ?? replacements.get(global) ?? replacements.get(owner + ':')
      if (!attachment && !next && replacements.has(owner + ':multiple')) return 'conflict'
      if (WebDavClient.budgetExhausted(next ? 3 : 0)) throw new Error(CloudSyncService.MIRROR_PAUSED)
      let guard: string = next ? await CloudSyncService.checkRecordedPair(client, next) : ''
      if (next && !guard) return 'conflict'
      // A replacement in a different folder does not protect the old
      // descriptor. Bind retirement of its PDF to that revision too.
      if (oldDescriptor && next?.files[1].remote !== oldDescriptor) {
        const oldGuard: string = bracketGuard || client.taggedFileCondition(CloudSyncService.remotePath(oldDescriptor), oldTag)
        guard = guard ? guard + ' ' + oldGuard : oldGuard
      }
      response = await client.deleteFileIfMatch(wire, tag, guard)
      CloudSyncService.checkMirrorBackoff(response)
    } else {
      if (await CloudSyncService.mountedDigest(client, remote) !== digest) return 'conflict'
      response = await (client as HuaweiCloudClient).deleteFileIfMatch(wire, tag, digest)
    }
    if (response.status === 404) return 'absent'
    return response.ok ? 'deleted' : 'conflict'
  }

  /**
   * Reconcile the OneDrive-style visible tree:
   *   <primary category>/<content hash prefix>/<PDF + metadata.json>
   * Uploads complete before stale paths are removed. A missing/unreadable
   * local source disables all deletion for the run, preventing permission
   * loss in external mode from being interpreted as a user deletion.
   */
  static async rebuildCategoryMirror(context: common.UIAbilityContext,
    onProgress: (stage: string) => void,
    partOfSync: boolean = false): Promise<CloudSyncResult> {
    const result: CloudSyncResult = new CloudSyncResult()
    if (CloudSyncService.syncInProgress && !partOfSync) {
      result.message = CloudSyncService.busyMessage(context)
      return result
    }
    if (!partOfSync) CloudSyncService.syncInProgress = true
    try {
      if (!StorageService.isExternalStorageAvailable()) {
        hilog.warn(DOMAIN, TAG,
          'mirror rebuild aborted: external storage unavailable')
        result.message = '外部存储目录当前不可访问，请重新授权后再同步'
        return result
      }
      await CloudSyncService.ensureRemoteFolder(context, '', true)
      await CloudSyncService.ensureRemoteFolder(context, CloudSyncService.CONTROL_DIR, true)
      const client: CloudStorageClient = CloudSyncService.clientFromConfig()
      const stagePrefix: string = I18nUtil.getString(context,
        $r('app.string.cloud_mirror_stage').id)
      const unsortedName: string = I18nUtil.getString(context,
        $r('app.string.cloud_mirror_unsorted').id)
      const collections: Array<Collection> = await DBHelper.queryAllCollections()

      const items: Array<LiteratureItem> = await DBHelper.queryAllLiteratureItems()
      const wantedFiles: Record<string, boolean> = {}
      const plans: Array<MirrorItemPlan> = []
      const mirrorPins: Map<Attachment, string> = new Map<Attachment, string>()
      const mirrorSizes: Map<Attachment, number> = new Map<Attachment, number>()
      const huawei: boolean = PreferencesUtil.getCloudProvider() === 'huawei'
      const successfulPaths: Array<string> = []
      let uploaded: number = 0
      let existing: number = 0
      let deleted: number = 0
      let failed: number = 0
      let totalAttachments: number = 0
      let scanComplete: boolean = true
      const uploadedRecords: Array<MirrorUploadRecord> = []
      const mirrorTags: Map<string, string> = new Map<string, string>()
      const mirrorDigests: Map<string, string> = new Map<string, string>()
      let writtenBytes: number = 0

      for (let i: number = 0; i < items.length; i++) {
        const item: LiteratureItem = items[i]
        onProgress(stagePrefix + ' ' + (i + 1).toString() + '/' + items.length.toString())
        const attachments: Array<Attachment> = await DBHelper.queryAttachmentsByItemId(item.id)
        if (attachments.length === 0) continue
        const collectionIds: Array<number> = await DBHelper.queryCollectionIdsByArticleId(item.id)
        const categoryPath: string = StorageService.getPrimaryCollectionRelativePath(
          collectionIds, collections, unsortedName)
        const categorySegments: Array<string> = categoryPath.split('/')
        const itemKey: string = await CloudSyncService.identityKeyFor(item)
        for (let a: number = 0; a < attachments.length; a++) {
          const attachment: Attachment = attachments[a]
          totalAttachments++
          const sourcePath: string = StorageService.resolveAttachmentPath(attachment, context)
          let sourceExists: boolean = false
          if (sourcePath.length > 0) {
            try {
              sourceExists = (await fs.access(sourcePath)) && (await fs.stat(sourcePath)).size > 100
            } catch (_accessError) {
              sourceExists = false
            }
          }
          if (!sourceExists) {
            failed++
            scanComplete = false
            continue
          }
          const pins: Map<Attachment, string> = new Map<Attachment, string>()
          const sizes: Map<Attachment, number> = new Map<Attachment, number>()
          const digests: Map<string, string> = new Map<string, string>()
          const itemJson: string = await LibraryTransferService.buildSingleItemArchiveJson(
            item.id, context, attachment.id, pins, digests, sizes)
          const sha256: string = digests.get(attachment.id) ?? ''
          if (!itemJson || !sha256) {
            failed++
            scanComplete = false
            continue
          }
          const attachmentFolder: string = CloudSyncService.visibleAttachmentFolder(
            sha256, attachment.id, item.id)
          // The mirror root (Library) must be part of the folder chain — PUT
          // targets include it, so its parents have to be created too.
          const itemSegments: Array<string> = categorySegments.concat([attachmentFolder])
          const safeFileName: string = attachment.fileName.length > 0 &&
            attachment.fileName.indexOf('/') < 0 && attachment.fileName.indexOf('\\') < 0 ?
            attachment.fileName : 'original.pdf'
          const pdfRemote: string = itemSegments.join('/') + '/' + safeFileName
          const metadataRemote: string = itemSegments.join('/') + '/metadata.json'
          const plan: MirrorItemPlan = { item: item, segments: itemSegments, files: [], pins: pins, sizes: sizes }
          const pdfFile: MirrorFile = {
            'remote': pdfRemote,
            'source': sourcePath,
            'text': '',
            'isMetadata': false,
            'objectKey': pdfRemote,
            'itemId': item.id,
            'itemKey': itemKey,
            'attachmentId': attachment.id,
            'sha256': sha256,
            'revision': item.dateModified
          }
          const metadataFile: MirrorFile = {
            'remote': metadataRemote,
            'source': '',
            'text': itemJson,
            'isMetadata': true,
            'objectKey': metadataRemote,
            'itemId': item.id,
            'itemKey': itemKey,
            'attachmentId': attachment.id,
            'sha256': '',
            'revision': item.dateModified
          }
          plan.files.push(pdfFile)
          plan.files.push(metadataFile)
          plans.push(plan)
        }
      }

      // Upload/verify the complete desired tree before considering deletion.
      const storedPaths: Array<string> = await DBHelper.queryCloudSyncObjectPaths()
      const folders: MirrorFolderIndex = new MirrorFolderIndex()
      folders.tracked = new Set<string>(storedPaths)
      for (const key of Array.from(CloudSyncService.unrecordedMirrorWrites.keys())) folders.tracked.add(key)
      const groups: Map<string, MirrorItemPlan[]> = CloudSyncService.mirrorCollisions(plans, folders)
      const blocked: Set<MirrorItemPlan> = new Set<MirrorItemPlan>()
      const scope: string = PreferencesUtil.cloudTargetPrefix()
      const dav: boolean = client instanceof WebDavClient
      const preceding: MirrorScan | undefined = CloudSyncService.mirrorContinuation.get(scope)
      const scan: MirrorScan = new MirrorScan()
      folders.unsupported = preceding?.unsupported ?? scan.unsupported
      scan.unsupported = folders.unsupported
      // The database can return the same articles in another order on
      // the next pass. Finish the previous prefix first so stopping at
      // the budget boundary never discards the other end's progress.
      if (dav) {
        const orderKey = (plan: MirrorItemPlan): string =>
          plan.files[0].itemId.toString() + ':' + plan.files[0].attachmentId
        if (preceding) {
          plans.sort((a: MirrorItemPlan, b: MirrorItemPlan): number =>
            (preceding.planOrder.get(orderKey(a)) ?? preceding.planOrder.size) -
            (preceding.planOrder.get(orderKey(b)) ?? preceding.planOrder.size))
        }
        for (let i: number = 0; i < plans.length; i++) scan.planOrder.set(orderKey(plans[i]), i)
      }
      const carried: Map<string, MirrorItemPlan> = new Map<string, MirrorItemPlan>()
      const revisit: Map<string, MirrorItemPlan> = new Map<string, MirrorItemPlan>()
      const earlier: Map<string, MirrorItemPlan> = new Map<string, MirrorItemPlan>()
      const replacements: Map<string, MirrorItemPlan> = new Map<string, MirrorItemPlan>()
      CloudSyncService.mirrorContinuation.delete(scope)
      let paused: boolean = false
      for (let i: number = 0; i < plans.length; i++) {
        const plan: MirrorItemPlan = plans[i]
        if (blocked.has(plan)) continue
        const path: string = CloudSyncService.dbRemotePath(plan.files[1].remote)
        const group: MirrorItemPlan[] | undefined = groups.get(path)
        // A singleton without a receipt can require a listing or HEAD
        // before its final path is known. Carry failures by the local
        // revision, so every later window can reach unprocessed items.
        let failedPlan: string = ''
        if (dav && group?.length === 1) {
          const pdf: MirrorFile = plan.files[0]
          plan.descriptorSuffix = await CloudSyncService.mirrorMetadataSuffix(plan.files[1].text)
          failedPlan = 'single:' + JSON.stringify([pdf.remote, pdf.itemId.toString(), pdf.itemKey,
            pdf.attachmentId, pdf.revision.toString(), pdf.sha256, plan.descriptorSuffix])
          if (preceding?.failed.has(failedPlan)) {
            scan.failed.add(failedPlan)
            scanComplete = false
            failed++
            continue
          }
        }
        if (group) {
          if (dav && WebDavClient.budgetExhausted(2)) {
            paused = true
            scanComplete = false
            break
          }
          groups.delete(path)
          const conflict: string = failedPlan || 'folder:' + path
          try {
            if (preceding?.failed.has(conflict)) throw new Error('Unresolved mirror folder conflict')
            await CloudSyncService.resolveMirrorFolders(client, path, group, folders, scan, preceding)
          } catch (folderError) {
            scanComplete = false
            if ((folderError as Error).message === CloudSyncService.MIRROR_PAUSED) {
              paused = true
              break
            }
            // Leave all copies in a conflicting folder untouched, but
            // continue with the rest of the library, including later windows.
            scan.failed.add(conflict)
            for (const candidate of group) blocked.add(candidate)
            failed += group.length
            hilog.warn(DOMAIN, TAG, 'Mirror folder conflict: ' + (folderError as Error).message)
            continue
          }
        }
        if (plan.folderConflict) {
          failed++
          scanComplete = false
          continue
        }
        if (dav && plan.recheckFolder) {
          const previousKey: string = await CloudSyncService.mirrorPairKey(plan)
          if (!preceding?.verified.has(previousKey) && !preceding?.failed.has(previousKey)) {
            try {
              await CloudSyncService.recheckMirrorAddress(client, plan, folders, scan, preceding)
            } catch (recheckError) {
              scanComplete = false
              if ((recheckError as Error).message === CloudSyncService.MIRROR_PAUSED) {
                paused = true
                break
              }
              scan.failed.add(failedPlan || previousKey)
              failed++
              hilog.warn(DOMAIN, TAG, 'Mirror sibling check failed: ' + (recheckError as Error).message)
              continue
            }
          }
        }
        for (const file of plan.files) {
          if (wantedFiles[file.remote] === true) throw new Error('Conflicting cloud mirror destination')
          wantedFiles[file.remote] = true
        }
        const failuresBefore: number = failed
        let pair: string = ''
        if (dav) {
          const pdf: MirrorFile = plan.files[0]
          const descriptor: MirrorFile = plan.files[1]
          replacements.set(pdf.itemId + ':' + pdf.attachmentId, plan)
          replacements.set(pdf.itemId + ':digest:' + pdf.sha256, plan)
          // A legacy receipt can predate the attachment id column. Prefer
          // its digest folder and only fall back to an unambiguous owner.
          replacements.set(pdf.itemId + ':folder:' + plan.segments[plan.segments.length - 1], plan)
          const digestKey: string = 'digest:' + pdf.sha256
          const folderKey: string = 'folder:' + plan.segments[plan.segments.length - 1].replace(/-[a-f0-9]{16}$/, '')
          const lookup: string[] = [digestKey, folderKey]
          if (pdf.itemKey) {
            replacements.set('identity:' + pdf.itemKey, plan)
            lookup.push(JSON.stringify([pdf.itemKey, digestKey]), JSON.stringify([pdf.itemKey, folderKey]))
          }
          for (const key of lookup) {
            if (replacements.has(key)) replacements.set('ambiguous:' + key, plan)
            else replacements.set(key, plan)
          }
          if (replacements.has(pdf.itemId + ':')) {
            replacements.delete(pdf.itemId + ':')
            replacements.set(pdf.itemId + ':multiple', plan)
          } else if (!replacements.has(pdf.itemId + ':multiple')) replacements.set(pdf.itemId + ':', plan)
          pair = await CloudSyncService.mirrorPairKey(plan)
          if (preceding?.failed.has(pair)) {
            scan.failed.add(pair)
            failed++
            scanComplete = false
            continue
          }
          if (preceding?.verified.has(pair) && !CloudSyncService.mirrorRevisionChanged(plan.pins, plan.sizes)) {
            scan.verified.add(pair)
            if (preceding.rechecked.has(pair)) {
              scan.rechecked.add(pair)
              if (preceding.finalized.has(pair)) {
                scan.finalized.add(pair)
                earlier.set(pair, plan)
              } else revisit.set(pair, plan)
            } else carried.set(pair, plan)
            successfulPaths.push(pdf.remote, descriptor.remote)
            existing += 2
            continue
          }
          // Reserve the directory checks and one complete PDF + metadata
          // pair, including possible reads to recover an unrecorded upload.
          let reserve: number = Math.min(Math.floor(WebDavClient.REQUEST_BUDGET / 2), plan.segments.length * 3 + 8)
          if (plan.recheckFolder) {
            // In a small window a missing pair can require one local
            // descriptor HEAD plus two probes per alternative (up to
            // three UUID spellings and the public address). Leave one
            // request beyond the reserve, retaining the range-read guard.
            const probes: number = 1 + 4 * 2
            reserve = Math.min(reserve, Math.max(6, WebDavClient.REQUEST_BUDGET - probes - 1))
          }
          if (WebDavClient.budgetExhausted(reserve)) {
            paused = true
            scanComplete = false
            break
          }
        }
        const targets: MirrorTarget[] = []
        try {
          if (!plan.existingPairOnly) await CloudSyncService.ensureFolderPath(context, client, plan.segments, false, dav)
          // Check both occupants before changing either member of a pair.
          for (const candidate of plan.files) {
            targets.push(await CloudSyncService.prepareMirrorTarget(client, candidate, huawei))
          }
          if (plan.existingPairOnly && targets.some((target: MirrorTarget): boolean =>
            !target.current && !target.staged)) throw new Error('Missing verified mirror sibling')
          // Recovery can involve a long GET or many range reads. Check
          // both revisions again before accepting either recovered receipt.
          if (dav && (targets[0].staged || targets[1].staged || (targets[0].current && targets[1].current))) {
            const recovered: boolean = targets[0].staged || targets[1].staged
            for (let j: number = 0; recovered && j < targets.length; j++) {
              const remote: string = plan.files[j].remote
              if (targets[j].etag && await CloudSyncService.mirrorHead(client, remote) !== targets[j].etag) {
                await DBHelper.markCloudSyncObjectPending(CloudSyncService.dbRemotePath(remote))
                throw new Error('Cloud mirror pair changed during verification')
              }
            }
            // Verify the PDF once more after the metadata HEAD. Bind this
            // last read to the companion on servers enforcing WebDAV If.
            if (targets[0].etag && targets[1].etag) {
              await CloudSyncService.checkMirrorPair(client as WebDavClient, plan, targets[0].etag, targets[1].etag)
            }
          }
        } catch (ownershipError) {
          if ((ownershipError as Error).message === CloudSyncService.MIRROR_PAUSED) {
            const range: MirrorRange | undefined = CloudSyncService.mirrorRanges.get(scope)
            // A server pause can outlive a peer's entire folder move.
            // Repeat discovery for the affected group on server backoff.
            // The byte cursor remains bound to its exact path and tag.
            // Keep assignments on a budget pause to ensure progress.
            if (plan.assignmentKey && (ownershipError as Error).name === CloudSyncService.MIRROR_SERVER_BACKOFF) {
              scan.assignments.delete(plan.assignmentKey)
            }
            if (range && targets.length === 1 && targets[0].predecessor &&
              range.wire === CloudSyncService.remotePath(plan.files[1].remote)) {
              range.checkedPdf = CloudSyncService.remotePath(plan.files[0].remote)
              range.checkedTag = targets[0].etag
              range.checkedDigest = targets[0].predecessor
            }
            paused = true
            scanComplete = false
            break
          }
          if (dav) scan.failed.add(failedPlan || pair)
          failed++
          scanComplete = false
          hilog.warn(DOMAIN, TAG, 'Mirror ownership check failed: ' + (ownershipError as Error).message)
          continue
        }
        let pdfTag: string = ''
        for (let f: number = 0; f < plan.files.length; f++) {
          const file: MirrorFile = plan.files[f]
          let published: boolean = false
          onProgress(stagePrefix + ' ' + (i + 1).toString() + '/' + plans.length.toString())
          try {
            const dbPath: string = CloudSyncService.dbRemotePath(file.remote)
            const current: boolean = targets[f].current
            const staged: boolean = targets[f].staged
            const predecessor: string = targets[f].predecessor
            const companionTag: string = file.isMetadata ? pdfTag : targets[1].etag
            let fileBytes: number = 0
            let etag: string = targets[f].etag
            let retirementPending: boolean = false
            if (current || staged) {
              existing++
            } else {
              let response: WebDavResponse
              const wire: string = CloudSyncService.remotePath(file.remote)
              const bytes: ArrayBuffer = file.isMetadata ? new ArrayBuffer(0) :
                await CloudSyncService.readAllBytes(file.source)
              if (!file.isMetadata && await CloudSyncService.bufferDigest(bytes) !== file.sha256) {
                throw new Error('PDF changed during mirror upload')
              }
              if (!huawei) {
                response = await CloudSyncService.putMirrorDav(context, client as WebDavClient,
                  plan, file, bytes, etag, companionTag)
              } else if (file.isMetadata) {
                response = await (client as HuaweiCloudClient).putText(wire, file.text, etag, predecessor)
              } else {
                response = await (client as HuaweiCloudClient).putBuffer(wire, bytes, etag, predecessor)
              }
              retirementPending = huawei && response.retirementPending
              if (dav) CloudSyncService.checkMirrorBackoff(response)
              if (!response.ok && !retirementPending) throw new Error(CloudSyncService.httpErrorMessage(response))
              etag = response.headers['etag'] ?? ''
              uploaded++
              fileBytes = file.isMetadata ? file.text.length : bytes.byteLength
              writtenBytes += fileBytes
            }
            if (huawei) {
              if (!etag) throw new Error('Missing Huawei mirror revision')
              mirrorTags.set(file.remote, etag)
              mirrorDigests.set(file.remote, file.sha256.split(':')[0])
            }
            published = !retirementPending
            if (!current) {
              const record: MirrorUploadRecord = {
                'objectKey': dbPath,
                'itemId': file.itemId,
                'itemKey': file.itemKey,
                'attachmentId': file.attachmentId,
                'localPath': file.source,
                'remotePath': dbPath,
                'sha256': file.sha256,
                'revision': file.revision,
                'etag': etag
              }
              if (!staged && dav && !WebDavClient.isStrongEtag(etag)) {
                // Preserve the intended bytes across a transient GET error.
                // Without a tag the next pass still requires a full digest
                // comparison and a strong revision before writing or deleting.
                record.etag = ''
                CloudSyncService.unrecordedMirrorWrites.set(dbPath, record)
                const revision: MirrorRevision = await CloudSyncService.readMirrorRevision(client as WebDavClient,
                  CloudSyncService.remotePath(file.remote), '', file.isMetadata ? 0 : fileBytes)
                if (revision.digest !== file.sha256.split(':')[0]) throw new Error('Unverified WebDAV mirror write')
                etag = revision.etag
                record.etag = etag
              }
              if (!staged && etag) CloudSyncService.unrecordedMirrorWrites.set(dbPath, record)
              // Some HTTP servers silently ignore WebDAV If. Verify the
              // other member also when restoring just the missing PDF.
              if (dav && !staged && companionTag) {
                await CloudSyncService.checkMirrorPair(client as WebDavClient, plan, companionTag, etag, f)
              }
              // The conditional move succeeded even though deleting the
              // old file failed. Keep the exact new receipt for the next
              // pass without confirming it or advancing any backup pins.
              if (retirementPending) throw new Error('Previous cloud file cleanup pending')
              uploadedRecords.push(record)
              // Keep a previous WebDAV validator when a clean mirror file
              // did not need a PUT and there is no new response header.
              await DBHelper.upsertCloudSyncObject(dbPath, file.itemId, file.itemKey,
                file.attachmentId, file.source, dbPath, file.sha256, file.revision,
                huawei ? 'staged' : 'synced', etag)
              CloudSyncService.unrecordedMirrorWrites.delete(dbPath)
            }
            if (!file.isMetadata) pdfTag = etag
            successfulPaths.push(file.remote)
          } catch (fileError) {
            if ((fileError as Error).message === CloudSyncService.MIRROR_PAUSED) {
              paused = true
              scanComplete = false
              break
            }
            failed++
            scanComplete = false
            hilog.warn(DOMAIN, TAG,
              `visible tree file failed ${file.remote}: ${(fileError as Error).message}`)
            if (dav) scan.failed.add(failedPlan || pair)
            if (dav || !published) break
          }
        }
        if (paused) break
        if (failed === failuresBefore) {
          if (dav) scan.verified.add(pair)
          plan.pins.forEach((digest: string, row: Attachment): void => { mirrorPins.set(row, digest) })
          plan.sizes.forEach((size: number, row: Attachment): void => { mirrorSizes.set(row, size) })
        }
      }

      let unconfirmed: boolean = false
      // Huawei: a write into cloudFileDir only becomes "on the cloud" when
      // the system daemon reports the round COMPLETED.
      if (huawei && (uploadedRecords.length > 0 || CloudSyncService.mirrorRevisionChanged(mirrorPins, mirrorSizes))) {
        // ~250 KB/s uplink assumption, bounded to 15 minutes: the daemon
        // uploads in parallel while files are written, so the window only
        // starts once the write loop has ended.
        const roundTimeoutMs: number = Math.min(15 * 60 * 1000,
          30 * 1000 + Math.ceil(writtenBytes / 250))
        let verdict: string = await CloudSyncService.waitForFileSyncRound(roundTimeoutMs, CloudSyncService.activeTask)
        hilog.info(DOMAIN, TAG, `huawei upload round: ${verdict} (` +
          `${uploadedRecords.length.toString()} files, ${writtenBytes.toString()} bytes, ` +
          `window ${roundTimeoutMs.toString()}ms)`)
        // Completion describes a whole daemon round, not each object.
        // Confirm both files before publishing pins or cleaning the old tree.
        if (verdict === 'completed') {
          for (const remote of Array.from(mirrorTags.keys())) {
            // A provider can reuse inode and mtime after a same-size edit.
            const expected: string | undefined = mirrorDigests.get(remote)
            if (expected) {
              const local: string = (client as HuaweiCloudClient).pathFor(CloudSyncService.remotePath(remote))
              try {
                if (await StorageService.sha256File(local, true) !== expected) {
                  verdict = 'failed'
                  await DBHelper.markCloudSyncObjectPending(CloudSyncService.dbRemotePath(remote))
                  break
                }
              } catch (_unavailable) {
                verdict = 'failed'
                break
              }
            }
            if (await CloudSyncService.zipHead(client, remote) !== mirrorTags.get(remote)) {
              verdict = 'failed'
              break
            }
          }
        }
        if (verdict === 'completed' && (mirrorPins.size > 0 || mirrorSizes.size > 0)) {
          await DBHelper.refreshBackupDigests(mirrorPins, mirrorSizes)
        }
        if (verdict === 'completed' || verdict === 'failed') {
          for (let i: number = 0; i < uploadedRecords.length; i++) {
            const record: MirrorUploadRecord = uploadedRecords[i]
            await DBHelper.upsertCloudSyncObject(record.objectKey, record.itemId,
              record.itemKey, record.attachmentId, record.localPath, record.remotePath,
              record.sha256, record.revision, verdict === 'completed' ? 'synced' : 'pending', record.etag)
            CloudSyncService.unrecordedMirrorWrites.delete(record.objectKey)
          }
        }
        if (verdict !== 'completed') {
          scanComplete = false
          unconfirmed = true
          failed++
        }
      } else if (mirrorPins.size > 0 || mirrorSizes.size > 0) {
        await DBHelper.refreshBackupDigests(mirrorPins, mirrorSizes)
      }

      // Finish the upload pass before rechecking pairs from older windows.
      // A separate cursor lets large libraries advance without repeatedly
      // spending every fresh window on the first few hundred files.
      if (dav && scanComplete && carried.size > 0) {
        for (const key of Array.from(scan.verified)) {
          if (!carried.has(key)) scan.rechecked.add(key)
        }
        for (const key of Array.from(carried.keys())) {
          if (WebDavClient.budgetExhausted(3)) {
            paused = true
            scanComplete = false
            break
          }
          const plan: MirrorItemPlan | undefined = carried.get(key)
          if (!plan) continue
          try {
            await CloudSyncService.checkRecordedPair(client as WebDavClient, plan)
            scan.rechecked.add(key)
          } catch (e) {
            scanComplete = false
            if ((e as Error).message === CloudSyncService.MIRROR_PAUSED) paused = true
            else failed++
            hilog.warn(DOMAIN, TAG, 'Carried mirror verification failed: ' + (e as Error).message)
            break
          }
        }
      }
      for (const key of Array.from(CloudSyncService.unrecordedMirrorWrites.keys())) {
        if (CloudSyncService.isMirrorRecord(key) && storedPaths.indexOf(key) < 0) storedPaths.push(key)
      }
      let oldIndex: Array<string> = []
      for (let i: number = 0; i < storedPaths.length; i++) {
        if (!CloudSyncService.isMirrorRecord(storedPaths[i])) continue
        const visiblePath: string = CloudSyncService.stripDbRemotePath(storedPaths[i])
        oldIndex.push(visiblePath)
      }
      try {
        const compatibilityIndex: Array<string> =
          JSON.parse(PreferencesUtil.getCloudMirrorIndex()) as Array<string>
        for (let i: number = 0; i < compatibilityIndex.length; i++) {
          if (oldIndex.indexOf(compatibilityIndex[i]) < 0) oldIndex.push(compatibilityIndex[i])
        }
      } catch (_parseError) {
      }
      if (scanComplete) {
        const cleaningPrefix: string = I18nUtil.getString(context,
          $r('app.string.cloud_mirror_cleaning').id)
        // A filename can sort after metadata.json. Always keep the
        // descriptor available to guard its PDF, regardless of DB order.
        const blockedDescriptors: Set<string> = new Set<string>()
        if (dav) {
          oldIndex.sort((a: string, b: string): number =>
            (a.endsWith('/metadata.json') ? 1 : 0) - (b.endsWith('/metadata.json') ? 1 : 0))
        }
        // Never issue a recursive directory DELETE. A sibling may have
        // been created by another device since the last mirror scan.
        for (let i: number = 0; i < oldIndex.length; i++) {
          const path: string = oldIndex[i]
          if (wantedFiles[path] === true) continue
          // Control-channel artifacts (objects/pdf, objects/meta, deltas)
          // live under .citeora-sync and are managed by their own flows —
          // they must NEVER be treated as stale mirror files. The old code
          // deleted them here every sync, then backfill re-uploaded them:
          // a delete/recreate loop that duplicated cloud revisions and
          // ballooned storage.
          if (path.indexOf(CloudSyncService.CONTROL_DIR + '/') === 0 || path.startsWith('attachments/')) continue
          if (dav && preceding?.conflicts.has(path)) {
            scan.conflicts.add(path)
            blockedDescriptors.add(path.substring(0, path.lastIndexOf('/') + 1) + 'metadata.json')
            failed++
            successfulPaths.push(path)
            continue
          }
          if (dav && WebDavClient.budgetExhausted(replacements.size ? 5 : 2)) {
            paused = true
            break
          }
          onProgress(cleaningPrefix)
          let retirement: string = 'conflict'
          try {
            retirement = await CloudSyncService.retireMirrorFile(client, path, replacements, blockedDescriptors.has(path))
          } catch (retireError) {
            if ((retireError as Error).message === CloudSyncService.MIRROR_PAUSED) {
              paused = true
              break
            }
            hilog.warn(DOMAIN, TAG, 'Mirror retirement failed: ' + (retireError as Error).message)
          }
          if (retirement !== 'conflict') {
            if (retirement === 'deleted') deleted++
            await DBHelper.deleteCloudSyncObjectByRemotePath(
              CloudSyncService.dbRemotePath(path))
            CloudSyncService.unrecordedMirrorWrites.delete(CloudSyncService.dbRemotePath(path))
          } else {
            if (dav) {
              scan.conflicts.add(path)
              blockedDescriptors.add(path.substring(0, path.lastIndexOf('/') + 1) + 'metadata.json')
            }
            failed++
            successfulPaths.push(path)
          }
        }
      }

      // Resume at the next unchecked pair after a long scan or cleanup.
      // Keying by revision keeps progress across reordering but forces an
      // edited pair through the normal verification path again.
      if (dav && !paused && !failed) {
        for (const key of Array.from(revisit.keys())) {
          if (WebDavClient.budgetExhausted(3)) {
            paused = true
            break
          }
          const plan: MirrorItemPlan | undefined = revisit.get(key)
          if (!plan) continue
          try {
            await CloudSyncService.checkRecordedPair(client as WebDavClient, plan)
            scan.finalized.add(key)
          } catch (e) {
            if ((e as Error).message === CloudSyncService.MIRROR_PAUSED) paused = true
            else failed++
            hilog.warn(DOMAIN, TAG, 'Final mirror verification failed: ' + (e as Error).message)
            break
          }
        }
      }

      // Spend the closing window's remaining budget refreshing pairs
      // finalized in older windows. Never restart a completed scan just
      // because the whole library cannot fit in a single request window.
      let outstanding: number = earlier.size
      let refreshStatus: number = 0
      if (dav && !paused && !failed && outstanding > 0) {
        let useListing: boolean = WebDavClient.budgetExhausted(outstanding * 2 + 1)
        for (const plan of Array.from(earlier.values())) {
          if (WebDavClient.budgetExhausted(useListing ? 4 : 3)) break
          try {
            let listing: WebDavListResult | undefined = undefined
            if (useListing) {
              try {
                listing = await client.listCollection(CloudSyncService.remotePath(plan.segments.join('/')))
                // A server asking us to back off must not trigger a burst
                // of fallback HEAD requests for all remaining pairs.
                if (listing.status === 429 || listing.status === 503 || listing.status === 409 ||
                  listing.backoffStatus === 429 || listing.backoffStatus === 503) {
                  refreshStatus = listing.backoffStatus || listing.status
                  paused = true
                  break
                }
                useListing = listing.ok && listing.entries.some((entry: WebDavEntry): boolean =>
                  WebDavClient.isStrongEtag(entry.etag))
              } catch (_unsupported) {
                useListing = false
              }
            }
            await CloudSyncService.checkRecordedPair(client as WebDavClient, plan, listing)
            outstanding--
          } catch (e) {
            if ((e as Error).message === CloudSyncService.MIRROR_PAUSED) paused = true
            else failed++
            hilog.warn(DOMAIN, TAG, 'Earlier mirror verification failed: ' + (e as Error).message)
            break
          }
        }
      }

      // Keep the previous compatibility index until the new mirror is
      // confirmed. Otherwise a timeout would orphan its legacy paths.
      if (paused) {
        CloudSyncService.mirrorContinuation.set(scope, scan)
        result.deferred = true
      } else if (!unconfirmed) {
        CloudSyncService.mirrorRanges.delete(scope)
        if (blocked.size === 0) {
          PreferencesUtil.setCloudMirrorIndex(JSON.stringify(successfulPaths))
          PreferencesUtil.setCloudMirrorBuiltAt(Date.now())
        }
      }
      result.success = failed === 0 && !paused
      result.changed = uploaded > 0 || deleted > 0
      result.message = I18nUtil.format(context,
        $r('app.string.cloud_mirror_done_detail').id,
        uploaded.toString(), existing.toString(), deleted.toString(), failed.toString())
      if (refreshStatus) {
        result.message += ' WebDAV 服务暂时不可用（HTTP ' + refreshStatus.toString() + '），请稍后继续核验分类镜像'
      } else if (paused) result.message += ' WebDAV 请求额度暂时不足，下个请求窗口将继续核验分类镜像'
      if (result.success && outstanding > 0) {
        result.message += ' 已分批核验，其中 ' + outstanding.toString() + ' 组文件的核验结果来自之前的请求窗口'
      }
      if (unconfirmed) {
        result.message += ' ' + I18nUtil.getString(context, $r('app.string.cloud_mirror_upload_unconfirmed').id)
      }
      hilog.info(DOMAIN, TAG,
        `visible tree: items=${items.length} attachments=${totalAttachments} ` +
        `uploaded=${uploaded} existing=${existing} deleted=${deleted} failed=${failed}`)
    } catch (e) {
      result.message = (e as Error).message
      result.success = false
      if (result.message === CloudSyncService.MIRROR_PAUSED) result.deferred = true
      hilog.error(DOMAIN, TAG, `rebuildCategoryMirror failed: ${(e as Error).message}`)
    } finally {
      if (!partOfSync) CloudSyncService.syncInProgress = false
    }
    return result
  }


  private static bumpFeedAndWebsiteVersions(): void {
    // Keep individual notifications independent of observer lifetimes.
    for (const key of ['localDataVersion', 'feedDataVersion', 'websiteDataVersion']) {
      try {
        AppStorage.setOrCreate<number>(key, (AppStorage.get<number>(key) ?? 0) + 1)
      } catch (_detached) {
      }
    }
  }

  /** Pull-only sync: replay remote base/deltas this device has not seen. */
  static async downloadAndRestore(context: common.UIAbilityContext,
    choices: OrganizationDecision[] = []): Promise<CloudSyncResult> {
    const result: CloudSyncResult = new CloudSyncResult()
    if (!context) {
      return result
    }
    if (CloudSyncService.syncInProgress) {
      result.message = CloudSyncService.busyMessage(context)
      return result
    }
    CloudSyncService.syncInProgress = true
    try {
      CloudSyncService.beginTask('restore')
      CloudSyncService.phase('pull')
      await CloudSyncService.syncProviderTransport()
      const hasArchive: CloudSyncResult = await CloudSyncService.probeCloudLibrary()
      if (!hasArchive.success) {
        result.message = hasArchive.message
        return result
      }
      CloudSyncService.markConnected(true)
      if (!hasArchive.cloudHasArchive) {
        result.success = true
        result.changed = false
        result.message = I18nUtil.getString(context, $r('app.string.cloud_no_remote').id)
        return result
      }
      const changed: boolean = await CloudSyncService.restoreFromCloudArchive(context, choices)
      result.success = true
      result.changed = changed
      if (changed) {
        result.message = I18nUtil.getString(context, $r('app.string.cloud_done_restore').id)
      }
    } catch (e) {
      result.message = (e as Error).message
      hilog.error(DOMAIN, TAG, `downloadAndRestore failed: ${(e as Error).message}`)
    } finally {
      CloudSyncService.finishTask(result)
      CloudSyncService.syncInProgress = false
    }
    return result
  }
}
