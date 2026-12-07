import { cloudSync, fileIo as fs, fileUri } from '@kit.CoreFileKit'
import { zlib } from '@kit.BasicServicesKit'
import common from '@ohos.app.ability.common'
import deviceInfo from '@ohos.deviceInfo'
import { BusinessError } from '@kit.BasicServicesKit'
import { hilog } from '@kit.PerformanceAnalysisKit'
import { Sha256Compat } from '../utils/Sha256Compat'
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
import { CloudSyncObjectRecord, CloudSyncTombstoneRecord, DBHelper } from '../model/DBHelper'
import { StorageService } from './StorageService'
import { TrashService } from './TrashService'
import { LiteratureItem } from '../model/LiteratureItem'
import { RssFeed } from '../model/RssFeed'
import { Website } from '../model/Website'
import { Collection } from '../model/Collection'
import { Attachment } from '../model/Attachment'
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
}

interface MirrorItemPlan {
  segments: Array<string>
  files: Array<MirrorFile>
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





export class CloudSyncResult {
  success: boolean = false
  message: string = ''
  changed: boolean = false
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
  private static readonly DELTAS_DIR: string = '.citeora-sync/deltas'
  private static readonly OBJECTS_DIR: string = '.citeora-sync/objects'
  private static readonly LEGACY_MANIFEST_FILE: string = 'citeora.manifest.json'
  private static syncInProgress: boolean = false
  /** Set when the manifest lists a base whose file is absent on cloud; the
   * next push must rebuild a fresh baseline instead of appending a delta. */
  private static baseMissingOnCloud: boolean = false
  /** HTTP status of the most recent failed getLarge download (0 = none). */
  private static lastDownloadStatus: number = 0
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

  /** WebDAV keeps its legacy database keys for migration compatibility;
   * Huawei uses a namespace so identical category paths never cross-delete. */
  private static dbRemotePath(relativePath: string): string {
    return PreferencesUtil.getCloudProvider() === 'huawei' ?
      'huawei|' + relativePath : relativePath
  }

  private static isCurrentProviderDbPath(path: string): boolean {
    return PreferencesUtil.getCloudProvider() === 'huawei' ?
      path.startsWith('huawei|') : !path.startsWith('huawei|')
  }

  /** Turn a stored provider-namespaced path back into a downloadable path. */
  static stripDbRemotePath(path: string): string {
    return path.startsWith('huawei|') ? path.substring('huawei|'.length) : path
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
  /** Deferred-pull retry ladder: when a sync defers because the cloud
   * archive has not been delivered yet, re-trigger a full sync on a
   * 1/5/15/15 minute gradient (max 4 attempts, ~36min window) so the pull
   * recovers by itself instead of stalling until the next user event.
   * Independent of the session self-heal timer above. */
  private static deferredRetryTimerId: number = -1
  private static deferredRetryAttempts: number = 0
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
      await fileSync.start()
      return true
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
    const delay: number = CloudSyncService.selfHealAttempts === 1 ?
      2 * 60 * 1000 : 5 * 60 * 1000
    CloudSyncService.selfHealTimerId = setTimeout((): void => {
      CloudSyncService.selfHealTimerId = -1
      const attempt = async (): Promise<void> => {
        const fileSync: cloudSync.FileSync = new cloudSync.FileSync()
        if (await CloudSyncService.tryStart(fileSync)) {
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

  /**
   * Schedule the next rung of the deferred-pull retry ladder. Only valid
   * for the Huawei provider (the defer is a lazy-materialization wait);
   * idempotent while a rung is already pending; stops for good once all 4
   * rungs have fired — the next user event (data change / app open /
   * session recovery) restarts the ladder from scratch via cancel+schedule.
   * The timer itself only bumps the 'cloudDeferredRetryTick' AppStorage
   * key; Index listens and re-enters the normal auto-sync path, so retry
   * and manual syncs share the same syncInProgress lock.
   */
  static scheduleDeferredPullRetry(): void {
    if (PreferencesUtil.getCloudProvider() !== 'huawei') return
    if (CloudSyncService.deferredRetryTimerId !== -1) return
    if (CloudSyncService.deferredRetryAttempts >=
      CloudSyncService.DEFERRED_RETRY_DELAYS_MS.length) {
      hilog.info(DOMAIN, TAG,
        'deferred retry ladder exhausted; waiting for the next sync trigger')
      PreferencesUtil.appendCloudActivityLog('自动重试已耗尽，等待下次同步触发')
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
      const minutes: number = Math.round(delay / 60000)
      hilog.info(DOMAIN, TAG,
        `deferred retry ${(attempt + 1).toString()}/${total.toString()}: re-triggering cloud sync`)
      PreferencesUtil.appendCloudActivityLog(
        `云盘数据未送达，${minutes.toString()}分钟后自动重试 (${(attempt + 1).toString()}/${total.toString()})`)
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
  }

  static async syncProviderTransport(): Promise<void> {
    if (PreferencesUtil.getCloudProvider() !== 'huawei') return
    CloudSyncService.clearSelfHeal()
    const fileSync: cloudSync.FileSync = new cloudSync.FileSync()
    let errCode: number = 0
    try {
      await fileSync.start()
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
  static async clearCloudConflictFlags(context: common.UIAbilityContext): Promise<void> {
    if (PreferencesUtil.getCloudProvider() !== 'huawei') return
    try {
      const fileVersion: cloudSync.FileVersion = new cloudSync.FileVersion()
      let cleared: number = 0
      // 1. The canonical metadata archive
      const paths: Array<string> = [
        context.cloudFileDir + '/Citeora/' + CloudSyncService.ARCHIVE_FILE
      ]
      // 2. Item zips
      try {
        const attDir: string = context.cloudFileDir + '/Citeora/attachments'
        const attNames: Array<string> = await fs.listFile(attDir)
        for (let i: number = 0; i < attNames.length; i++) {
          if (attNames[i].endsWith('.zip')) {
            paths.push(attDir + '/' + attNames[i])
          }
        }
      } catch (_e) {
        // attachments dir may not exist yet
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

  /**
   * Legacy fallback identity (DOI, or title/year/author). Superseded by
   * identityKeyFor()'s persistent UUID but kept for items that cannot be
   * keyed (id <= 0 probes).
   */
  static itemIdentityKey(item: LiteratureItem): string {
    return LibraryTransferService.publicItemIdentity(item)
  }

  /**
   * Stable cross-device identity for the item's cloud artifacts. MUST be
   * device-independent: both ends compute it from the item's own metadata
   * (DOI, or title/year/author) and must arrive at the SAME value. A
   * per-device UUID would break cross-device lookup (each device would name
   * the same artifact differently) — the item_sync_keys table is kept for a
   * future scheme where the key itself rides the synced archive.
   */
  static async identityKeyFor(item: LiteratureItem): Promise<string> {
    return LibraryTransferService.publicItemIdentity(item)
  }

  /** Short, file-safe cloud name for one item's attachment zip. */
  private static async itemZipName(itemKey: string): Promise<string> {
    try {
      const hex: string = await Sha256Compat.hashString(itemKey)
      return 'attachments/' + hex.substring(0, 16) + '.zip'
    } catch (_e) {
      return ''
    }
  }

  /**
   * Build one item's attachment package (single-item archive + its PDFs) as a
   * zip in cache staging. The layout matches importLibraryFile's package
   * expectations: library.jsonl at the root plus files/<attachmentId>/<name>.
   * Returns the zip path; caller removes the staging tree.
   */
  static async buildItemZip(itemId: number,
    context: common.UIAbilityContext): Promise<string> {
    const staging: string = context.cacheDir + '/citeora-itemzip-' +
      Date.now().toString() + '-' + Math.floor(Math.random() * 10000).toString()
    const unpacked: string = staging + '/unpacked'
    await CloudSyncService.ensureDirectory(unpacked)
    try {
      const json: string = await LibraryTransferService.buildSingleItemArchiveJson(
        itemId, context, '')
      if (json.length === 0) {
        throw new Error('single item archive is empty')
      }
      const jsonFile: fs.File = await fs.open(unpacked + '/library.jsonl',
        fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC)
      try {
        await fs.write(jsonFile.fd, json)
      } finally {
        await fs.close(jsonFile)
      }
      const attachments: Array<Attachment> = await DBHelper.queryAttachmentsByItemId(itemId)
      let copied: number = 0
      for (let i: number = 0; i < attachments.length; i++) {
        const src: string = StorageService.resolveAttachmentPath(attachments[i], context)
        if (src.length === 0) continue
        const rel: string = 'files/' +
          LibraryTransferService.safeSegment(attachments[i].id, 'attachment') + '/' +
          LibraryTransferService.safeSegment(attachments[i].fileName, 'original.pdf')
        const dest: string = unpacked + '/' + rel
        await CloudSyncService.ensureDirectory(dest.substring(0, dest.lastIndexOf('/')))
        await fs.copyFile(src, dest)
        copied++
      }
      if (copied === 0) {
        throw new Error('item has no readable attachment files')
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

  /**
   * ZIP CHANNEL — upload: for every item with local PDFs, pack one zip and
   * write it to `attachments/<keyhash>.zip`. One file per item, one write,
   * original file names preserved inside the zip (immune to delivery-layer
   * renaming). Huawei receipts are awaited; only a definite daemon failure
   * rolls records back to pending (timeouts keep synced — rewriting creates
   * new cloud revisions and multiplies storage).
   */
  static async uploadItemZips(context: common.UIAbilityContext,
    client: CloudStorageClient): Promise<number> {
    const items: Array<LiteratureItem> = await DBHelper.queryAllLiteratureItems()
    await CloudSyncService.ensureRemoteFolder(context, 'attachments')
    let uploaded: number = 0
    const pendingReceipt: Array<string> = []
    for (let i: number = 0; i < items.length; i++) {
      const item: LiteratureItem = items[i]
      if (item.deletedAt > 0) continue
      if (WebDavClient.budgetExhausted()) return uploaded
      const attachments: Array<Attachment> = await DBHelper.queryAttachmentsByItemId(item.id)
      if (attachments.length === 0) continue
      const itemKey: string = await CloudSyncService.identityKeyFor(item)
      if (itemKey.length === 0) continue
      const remote: string = await CloudSyncService.itemZipName(itemKey)
      if (remote.length === 0) continue
      const dbPath: string = CloudSyncService.dbRemotePath(remote)
      if (await DBHelper.isCloudSyncObjectCurrent(dbPath, '', item.dateModified)) continue
      let zipPath: string = ''
      try {
        zipPath = await CloudSyncService.buildItemZip(item.id, context)
        const put: WebDavResponse = await client.putBuffer(
          CloudSyncService.remotePath(remote), await CloudSyncService.readAllBytes(zipPath))
        if (!put.ok) {
          hilog.warn(DOMAIN, TAG,
            `item zip upload failed ${remote}: ${CloudSyncService.httpErrorMessage(put)}`)
          continue
        }
        uploaded++
        pendingReceipt.push(dbPath)
        await DBHelper.upsertCloudSyncObject(dbPath, item.id, itemKey, '', '', dbPath,
          '', item.dateModified, 'synced')
      } catch (packError) {
        hilog.warn(DOMAIN, TAG, `item zip build failed ${item.id}: ` +
          `${(packError as Error).message}`)
      } finally {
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
    if (PreferencesUtil.getCloudProvider() === 'huawei' && pendingReceipt.length > 0) {
      const verdict: string = await CloudSyncService.waitForFileSyncRound(
        Math.min(15 * 60 * 1000, 30 * 1000 + pendingReceipt.length * 5000))
      hilog.info(DOMAIN, TAG, `item zip upload round: ${verdict} ` +
        `(${pendingReceipt.length.toString()} zips)`)
      if (verdict === 'failed') {
        for (let i: number = 0; i < pendingReceipt.length; i++) {
          await DBHelper.markCloudSyncObjectPending(pendingReceipt[i])
        }
      }
    }
    return uploaded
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
      _t: number, _title: string): void => {}): Promise<number> {
    // Items whose zip was confirmed missing (HTTP 404) are blacklisted for
    // 24h like the pdf sweep does — without this, a library of PDF-less
    // entries costs 2 requests per item per pass and starves the WebDAV
    // request budget before the zips that DO exist get their turn.
    const probeCutoff: number = Date.now() - 24 * 60 * 60 * 1000
    const items: Array<LiteratureItem> =
      await DBHelper.queryLiteratureItemsWithoutPdf(maxItems, probeCutoff)
    const total: number = items.length
    let imported: number = 0
    const workDir: string = context.cacheDir + '/citeora-zipdl'
    await CloudSyncService.ensureDirectory(workDir)
    // Zips the local cloud view currently cannot serve: the daemon dehydrates
    // local copies to reclaim space, and entries flap to ENOENT while it
    // reconciles. These are REQUESTED for download (batch CloudFileCache) at
    // the end of the pass instead of being silently skipped — skipping made
    // every pass idle while the full zip set sat in the cloud one stat away.
    const queuedDownloads: Array<string> = []
    for (let i: number = 0; i < items.length; i++) {
      const item: LiteratureItem = items[i]
      onProgress(i, total, item.title)
      if (WebDavClient.budgetExhausted()) return imported
      const itemKey: string = await CloudSyncService.identityKeyFor(item)
      if (itemKey.length === 0) continue
      // remotePath prepends the provider root ('Citeora' for Huawei) — the
      // SAME wrapping uploadItemZips used when it wrote the zip. Without it
      // the probe stats cloudRoot/attachments/… and every zip reads as
      // missing even though the bytes are one level deeper.
      const remote: string = CloudSyncService.remotePath(
        await CloudSyncService.itemZipName(itemKey))
      if (remote.length === 0) continue
      const materialized: boolean = client instanceof HuaweiCloudClient ?
        await client.isMaterialized(remote) : true
      hilog.info(DOMAIN, TAG, `item zip probe: item=${item.id.toString()} ` +
        `remote=${remote} materialized=${materialized ? 1 : 0}`)
      if (!materialized) {
        queuedDownloads.push(remote)
        continue
      }
      const tmpZip: string = workDir + '/item-' + Date.now().toString() + '.zip'
      const ok: boolean = await CloudSyncService.downloadArchiveTo(client, remote, tmpZip)
      if (!ok) {
        // Confirmed 404: no zip has been uploaded for this item yet. Blacklist
        // it for 24h (WebDAV only — a Huawei "absence" is usually daemon
        // flakiness and its local probe is free).
        if (CloudSyncService.lastDownloadStatus === 404 &&
          PreferencesUtil.getCloudProvider() !== 'huawei') {
          await DBHelper.upsertCloudSyncObject(`absent|${item.id}`, item.id, itemKey,
            '', '', `absent://${item.id}`, '', 0, 'absent')
        }
        try {
          await fs.unlink(tmpZip)
        } catch (_e) {
        }
        continue
      }
      const result: LibraryTransferResult =
        await LibraryTransferService.importLibraryFile(tmpZip, context)
      try {
        await fs.unlink(tmpZip)
      } catch (_e) {
      }
      if (result.success && result.imported > 0) {
        imported++
        const pdfReady: number = AppStorage.get<number>('pdfStoreReadyVersion') ?? 0
        AppStorage.setOrCreate<number>('pdfStoreReadyVersion', pdfReady + 1)
        hilog.info(DOMAIN, TAG,
          `item zip imported: ${item.title.substring(0, 40)}`)
      }
    }
    if (queuedDownloads.length > 0 && client instanceof HuaweiCloudClient) {
      const requested: number = await CloudSyncService.queueCloudFileDownloads(
        context, client, queuedDownloads)
      hilog.info(DOMAIN, TAG,
        `item zip batch download requested: ${requested.toString()} of ` +
        `${queuedDownloads.length.toString()}`)
    }
    return imported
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

  /**
   * Hidden per-item metadata index; visible folders also contain metadata.json.
   *
   * Identity keys may contain DOI separators such as ':' and '/'. They must not
   * be used as WebDAV path segments: Jianguoyun rejects those PUT paths with
   * HTTP 400. SHA-256 keeps the address stable across devices while producing
   * a fixed-length, WebDAV-safe file name.
   */
  private static async metaPathFor(identityKey: string): Promise<string> {
    const hex: string = await Sha256Compat.hashString(identityKey)
    return CloudSyncService.OBJECTS_DIR + '/meta/' + hex + '.json'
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
    const metaFullRemote: string = CloudSyncService.remotePath(metaRemote)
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
   * users never have to do it manually in the WebDAV client. Uses MKCOL via
   * the RCP transport; a pre-existing folder (405) counts as success.
   * subPath targets nested working dirs (deltas/, pdf/, meta/...).
   * Successful checks are cached for the process lifetime — per-item artifact
   * uploads would otherwise probe the server once per item.
   */
  private static ensuredFolders: Record<string, boolean> = {}
  /** Session-scoped sha256 cache: hashing every attachment on every sync pass
   * was the dominant cost of automatic sync. Keyed path|size|mtime. */
  private static shaCache: Record<string, string> = {}

  private static async sha256FileCached(path: string): Promise<string> {
    let cacheKey: string = path
    try {
      const stat: fs.Stat = await fs.stat(path)
      cacheKey = path + '|' + stat.size.toString() + '|' + stat.mtime.toString()
    } catch (_statError) {
      // Fall back to path-only caching.
    }
    const cached: string | undefined = CloudSyncService.shaCache[cacheKey]
    if (cached !== undefined) return cached
    const sha256: string = await StorageService.sha256File(path)
    CloudSyncService.shaCache[cacheKey] = sha256
    return sha256
  }

  static async ensureRemoteFolder(context: common.UIAbilityContext,
    subPath: string = ''): Promise<void> {
    const segments: Array<string> = subPath.length > 0 ? subPath.split('/') : []
    await CloudSyncService.ensureFolderPath(context,
      CloudSyncService.clientFromConfig(), segments)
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
        if (stat.size > 0) await fs.read(file.fd, buffer)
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


  private static async getLarge(client: CloudStorageClient,
    remoteFile: string, localPath: string): Promise<boolean> {
    CloudSyncService.lastDownloadStatus = 0
    const idxResponse: WebDavResponse | null = await client.getText(remoteFile + '.idx')
    if (idxResponse !== null && idxResponse.ok) {
      let partCount: number = 0
      try {
        const obj: Record<string, Object> =
          JSON.parse(idxResponse.bodyText) as Record<string, Object>
        partCount = Number(obj['parts'] ?? 0)
      } catch (_parseError) {
        partCount = 0
      }
      if (partCount > 0) {
        let file: fs.File | undefined = undefined
        try {
          file = await fs.open(localPath,
            fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC)
          for (let i: number = 0; i < partCount; i++) {
            const partResponse: WebDavResponse | null =
              await client.getBuffer(remoteFile + '.p' + i.toString())
            if (partResponse === null || !partResponse.ok || partResponse.body.byteLength === 0) {
              hilog.warn(DOMAIN, TAG, `part ${i} download failed`)
              return false
            }
            await fs.write(file.fd, partResponse.body)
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
        return true
      }
    }
    const response: WebDavResponse | null = await client.getBuffer(remoteFile)
    if (response === null || !response.ok) {
      CloudSyncService.lastDownloadStatus = response === null ? 404 : response.status
      hilog.warn(DOMAIN, TAG, `getLarge ${remoteFile} failed: status=` +
        (response === null ? '404' : response.status.toString()) +
        (response !== null ? ' body=' + response.bodyText.substring(0, 200) : ''))
      return false
    }
    let file: fs.File | undefined = undefined
    try {
      file = await fs.open(localPath,
        fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC)
      await fs.write(file.fd, response.body)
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
    return true
  }

  private static async downloadArchiveTo(client: CloudStorageClient, remoteFile: string,
    localPath: string): Promise<boolean> {
    // Large artefacts may be stored as numbered parts with an .idx index;
    // getLarge transparently handles both layouts.
    const ok: boolean = await CloudSyncService.getLarge(client, remoteFile, localPath)
    if (ok) return true
    if (CloudSyncService.lastDownloadStatus === 404) return false
    // Whole-file GET was rejected (409 edge throttle): fall back to small
    // ranged reads stitched locally. Jianguoyun honours RFC 7233 ranges, and
    // 2 MB requests stay far below the size that attracts its 409s.
    if (client instanceof WebDavClient) {
      return CloudSyncService.rangedDownloadTo(client, remoteFile, localPath)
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
   * throttle after the fallback also failed). The bytes come back from the
   * local file, and the ETag is refreshed for the push phase's If-Match.
   */
  private static async pullArchiveWithFallback(client: CloudStorageClient,
    remoteFile: string, localPath: string): Promise<WebDavResponse | null> {
    const ok: boolean = await CloudSyncService.downloadArchiveTo(client, remoteFile, localPath)
    if (!ok) {
      if (CloudSyncService.lastDownloadStatus === 404) return null
      const failed: WebDavResponse = new WebDavResponse()
      failed.status = CloudSyncService.lastDownloadStatus
      failed.errorMessage = `archive pull failed after ranged fallback: HTTP ${failed.status}`
      hilog.warn(DOMAIN, TAG, `pullArchiveWithFallback ${remoteFile}: HTTP ${failed.status}`)
      return failed
    }
    const result: WebDavResponse = new WebDavResponse()
    result.status = 200
    result.ok = true
    result.body = await CloudSyncService.readAllBytes(localPath)
    try {
      const head: WebDavResponse | null = await client.head(remoteFile)
      if (head !== null && head.ok) {
        result.headers['etag'] = head.headers['etag'] ?? ''
      }
    } catch (_headError) {
      // ETag is optional here: an empty etag just means the push cannot use
      // If-Match this round (putBufferIfMatch falls back to a plain PUT).
    }
    hilog.info(DOMAIN, TAG,
      `archive pull ok: ${remoteFile} (${result.body.byteLength.toString()} bytes)`)
    return result
  }

  // Jianguoyun's WAF answers whole-file GETs of even ~1 MB with empty 409s
  // while accepting the same bytes in small ranged slices, so chunks must
  // stay well below the threshold that attracts the block.
  private static readonly RANGE_CHUNK: number = 512 * 1024

  private static async rangedDownloadTo(client: CloudStorageClient,
    remoteFile: string, localPath: string): Promise<boolean> {
    const probe: WebDavResponse = await (client as WebDavClient).getBufferRange(
      remoteFile, 0, 0)
    if (probe.status !== 206) {
      hilog.warn(DOMAIN, TAG, `range probe ${remoteFile}: status=${probe.status.toString()}`)
      return false
    }
    const contentRange: string = probe.headers['content-range'] ?? ''
    const slash: number = contentRange.lastIndexOf('/')
    if (slash < 0) return false
    const total: number = Number(contentRange.substring(slash + 1))
    if (!(total > 0)) return false
    let file: fs.File | undefined = undefined
    try {
      file = await fs.open(localPath,
        fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC)
      let offset: number = 0
      while (offset < total) {
        if (WebDavClient.budgetExhausted()) {
          hilog.warn(DOMAIN, TAG, 'ranged download aborted: request budget')
          return false
        }
        const end: number = Math.min(offset + CloudSyncService.RANGE_CHUNK - 1, total - 1)
        let part: WebDavResponse = await (client as WebDavClient).getBufferRange(
          remoteFile, offset, end)
        if (!part.ok || part.body.byteLength === 0) {
          // One transient retry (the WAF rejects bursts, a short pause and a
          // fresh request usually pass).
          await new Promise<void>((resolve: () => void) => setTimeout(resolve, 2000))
          part = await (client as WebDavClient).getBufferRange(remoteFile, offset, end)
        }
        if (!part.ok || part.body.byteLength === 0) {
          hilog.warn(DOMAIN, TAG,
            `ranged chunk ${offset.toString()}-${end.toString()} failed: ` +
            part.status.toString())
          return false
        }
        await fs.write(file.fd, part.body)
        offset = end + 1
      }
      hilog.info(DOMAIN, TAG,
        `ranged download ok: ${remoteFile} (${total.toString()} bytes)`)
      return true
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
      if (!CloudSyncService.isCurrentProviderDbPath(record.remotePath)) continue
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
      if (WebDavClient.budgetExhausted()) return
      const itemKey: string = await CloudSyncService.identityKeyFor(items[i])
      if (itemKey.length === 0) continue
      const metaFullRemote: string = CloudSyncService.remotePath(
        await CloudSyncService.metaPathFor(itemKey))
      // Skip only when the meta artifact is recorded as uploaded; the PDF's
      // single canonical copy lives in the mirror tree (rebuild's job).
      const metaRecorded: string = await DBHelper.queryCloudSyncMetaPathByItem(items[i].id)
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
   * PDF path for this item, downloading or upgrading it when needed.
   * 1. The cloud metadata states the expected content sha256.
   * 2. A matching local file is returned untouched (fast path).
   * 3. Otherwise the content-addressed copy (or the recorded mirror path for
   *    legacy items) downloads and replaces/creates the local attachment.
   * Returns '' when the cloud holds no readable copy for this item.
   */
  static async ensureItemPdfReady(item: LiteratureItem,
    context: common.UIAbilityContext): Promise<string> {
    if (StorageService.isExternalStorage()) {
      // External-library mode manages its own copies; never write sandbox
      // files it would refuse to open.
      return ''
    }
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
    let localPath: string = ''
    let primary: Attachment | null = null
    for (let i: number = 0; i < attachments.length; i++) {
      if (primary === null) primary = attachments[i]
      const resolved: string = StorageService.resolveAttachmentPath(attachments[i], context)
      if (resolved.length > 0 && localPath.length === 0) localPath = resolved
    }
    // Ask the cloud what the current content is (a few hundred bytes).
    let expectedSha256: string = ''
    let cloudReachable: boolean = false
    const metaRemote: string = await CloudSyncService.metaPathFor(itemKey)
    let metaResponse: WebDavResponse | null = await client.getText(
      CloudSyncService.remotePath(metaRemote))
    if ((metaResponse === null || !metaResponse.ok) && localPath.length === 0) {
      // The provider WAF (Jianguoyun) may still be throttling this client right
      // after a sync burst; one short retry before giving up on the cloud.
      await new Promise<void>((resolve: () => void) => setTimeout(resolve, 3000))
      metaResponse = await client.getText(CloudSyncService.remotePath(metaRemote))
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
        metaResponse = await client.getText(CloudSyncService.remotePath(metaRemote))
      }
    }
    if (metaResponse !== null && metaResponse.ok && metaResponse.bodyText.length > 0) {
      cloudReachable = true
      const descriptor: SingleItemArchiveDescriptor | null =
        LibraryTransferService.describeSingleItemArchive(metaResponse.bodyText)
      if (descriptor !== null) expectedSha256 = descriptor.attachmentSha256
    }
    hilog.info(DOMAIN, TAG, `ensureItemPdfReady: item=${item.id.toString()} ` +
      `metaStatus=${(metaResponse === null ? -1 : metaResponse.status).toString()} ` +
      `reachable=${cloudReachable ? '1' : '0'} ` +
      `expectedSha=${expectedSha256.length > 0 ? expectedSha256.substring(0, 12) : 'none'} ` +
      `local=${localPath.length > 0 ? 'yes' : 'no'}`)
    if (!cloudReachable) {
      // Meta lookup failed even after the retry (throttling or offline):
      // flag it so the caller offers a retry instead of a silent web fallback.
      CloudSyncService.lastPdfFetchThrottled = localPath.length === 0
    }
    if (localPath.length > 0) {
      if (!cloudReachable) {
        // Offline (or legacy item without artifacts): the local copy is the
        // best effort — never fail an open that used to work.
        hilog.info(DOMAIN, TAG, 'ensureItemPdfReady outcome: LOCAL (cloud unreachable)')
        return localPath
      }
      try {
        const localSha256: string = await StorageService.sha256File(localPath)
        if (localSha256 === expectedSha256) {
          hilog.info(DOMAIN, TAG,
            'ensureItemPdfReady outcome: LOCAL (hash match, no download)')
          return localPath
        }
        hilog.info(DOMAIN, TAG,
          `ensureItemPdfReady: local hash mismatch (local=${localSha256.substring(0, 12)} ` +
          `expected=${expectedSha256.substring(0, 12)}) — pulling from cloud`)
      } catch (hashError) {
        hilog.info(DOMAIN, TAG,
          `ensureItemPdfReady outcome: local unreadable (${(hashError as Error).message}) — pulling from cloud`)
      }
    } else {
      hilog.info(DOMAIN, TAG, 'ensureItemPdfReady outcome: no local file — pulling from cloud')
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
      await DBHelper.queryCloudSyncPdfPathByItem(item.id))
    if (mirrorPdfRemote.length > 0) {
      downloaded = await CloudSyncService.downloadArchiveTo(
        client, mirrorPdfRemote, tmpPath)
    }
    if (!downloaded && expectedSha256.length >= 16) {
      const discovered: string = await CloudSyncService.discoverMirrorPdf(
        client, expectedSha256, preferredCategory)
      if (discovered.length > 0) {
        downloaded = await CloudSyncService.downloadArchiveTo(client, discovered, tmpPath)
        if (downloaded) {
          await DBHelper.upsertCloudSyncObject(
            CloudSyncService.dbRemotePath(discovered), item.id, itemKey,
            primary !== null ? primary.id : '', '', CloudSyncService.dbRemotePath(discovered),
            expectedSha256, item.dateModified, 'synced')
        }
      }
    }
    if (!downloaded && expectedSha256.length > 0) {
      // Legacy channel (pre single-copy scheme): objects/pdf copies may still
      // be materialized on devices from earlier uploads.
      downloaded = await CloudSyncService.downloadArchiveTo(
        client, CloudSyncService.pdfPathFor(expectedSha256), tmpPath)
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
      const zipRemote: string = await CloudSyncService.itemZipName(itemKey)
      if (zipRemote.length > 0) {
        const zipLocal: string = workDir + '/open-' + Date.now().toString() + '.zip'
        const zipOk: boolean = await CloudSyncService.downloadArchiveTo(
          client, CloudSyncService.remotePath(zipRemote), zipLocal)
        if (zipOk) {
          try {
            const importResult: LibraryTransferResult =
              await LibraryTransferService.importLibraryFile(zipLocal, context)
            if (importResult.success) {
              const refreshed: Array<Attachment> =
                await DBHelper.queryAttachmentsByItemId(item.id)
              for (let i: number = 0; i < refreshed.length; i++) {
                const resolved: string =
                  StorageService.resolveAttachmentPath(refreshed[i], context)
                if (resolved.length > 0) {
                  CloudSyncService.lastPdfFetchThrottled = false
                  const pdfReady: number = AppStorage.get<number>('pdfStoreReadyVersion') ?? 0
                  AppStorage.setOrCreate<number>('pdfStoreReadyVersion', pdfReady + 1)
                  hilog.info(DOMAIN, TAG, 'ensureItemPdfReady outcome: ITEM ZIP pull ok')
                  return resolved
                }
              }
            }
          } finally {
            try {
              await fs.unlink(zipLocal)
            } catch (_cleanupError) {
            }
          }
        }
      }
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
      // A stale local copy still beats the web fallback.
      return localPath
    }
    // Place the bytes into attachment storage: overwrite the existing row's
    // file, or create the row for a cloud-only item.
    if (primary !== null) {
      const targetDir: string = StorageService.getSandboxStorageDir(context) +
        '/' + primary.id
      await CloudSyncService.ensureDirectory(targetDir)
      const targetPath: string = targetDir + '/' + primary.fileName
      try {
        const pulledBytes: number = (await fs.stat(tmpPath)).size
        await fs.copyFile(tmpPath, targetPath)
        try {
          await fs.unlink(tmpPath)
        } catch (_cleanupError) {
        }
        hilog.info(DOMAIN, TAG,
          `ensureItemPdfReady outcome: CLOUD PULL ok, bytes=${pulledBytes.toString()} ` +
          `sha=${expectedSha256.substring(0, 12)}`)
        return targetPath
      } catch (copyError) {
        hilog.warn(DOMAIN, TAG, `pdf replace failed: ${(copyError as Error).message}`)
        try {
          await fs.unlink(tmpPath)
        } catch (_cleanupError) {
        }
        return ''
      }
    }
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
      await DBHelper.insertAttachment(created)
    } catch (insertError) {
      hilog.warn(DOMAIN, TAG,
        `cloud-only attachment insert failed: ${(insertError as Error).message}`)
      return ''
    }
    PreferencesUtil.addCloudPdfPulledTotal(1)
    return StorageService.resolveAttachmentPath(created, context)
  }

  /** Remembered mirror category of the last successful probe: items were
   * uploaded grouped by category, so probing it first usually hits. */
  private static lastGoodMirrorCategory: string = ''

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

  static async getCloudUsage(context: common.UIAbilityContext): Promise<CloudUsageInfo> {
    const now: number = Date.now()
    if (CloudSyncService.cloudUsageCacheInfo !== null &&
      now - CloudSyncService.cloudUsageCacheAt < 15000) {
      return CloudSyncService.cloudUsageCacheInfo
    }
    const info: CloudUsageInfo = new CloudUsageInfo()
    const root: string = context.cloudFileDir
    if (root.length === 0) return info
    await CloudSyncService.walkCloudUsage(root, info)
    CloudSyncService.cloudUsageCacheInfo = info
    CloudSyncService.cloudUsageCacheAt = Date.now()
    return info
  }

  /** Staged restore status for the diagnostics view. Cheap: one directory
   * walk, one archive stat, two small DB queries. The per-directory counts
   * answer "did the daemon actually deliver each channel" — the exact fork
   * between upload-side failure and manifest-sync lag. */
  static async getRestoreStatus(context: common.UIAbilityContext): Promise<RestoreStatusInfo> {
    const info: RestoreStatusInfo = new RestoreStatusInfo()
    const usage: CloudUsageInfo = await CloudSyncService.getCloudUsage(context)
    info.deliveredFiles = usage.fileCount
    info.deliveredBytes = usage.totalBytes
    const cloudRoot: string = context.cloudFileDir
    if (cloudRoot.length > 0) {
      CloudSyncService.dumpCloudDirSample(cloudRoot + '/Citeora', 0)
      try {
        const archivePath: string = cloudRoot + '/Citeora/' + CloudSyncService.ARCHIVE_FILE
        const st: fs.Stat = await fs.stat(archivePath)
        info.archiveReady = st.size > 0
      } catch (_e) {
        info.archiveReady = false
      }
      const objectsPdfDir: string = cloudRoot + '/Citeora/' + CloudSyncService.OBJECTS_DIR + '/pdf'
      info.objectsPdfReady = await CloudSyncService.countMaterializedFiles(objectsPdfDir)
      const objectsMetaDir: string = cloudRoot + '/Citeora/' + CloudSyncService.OBJECTS_DIR + '/meta'
      info.objectsMetaReady = await CloudSyncService.countMaterializedFiles(objectsMetaDir)
      const mirrorRoot: string = cloudRoot + '/Citeora'
      info.mirrorFilesReady = await CloudSyncService.countMaterializedFilesRecursive(mirrorRoot) -
        info.objectsPdfReady - info.objectsMetaReady
      if (info.mirrorFilesReady < 0) info.mirrorFilesReady = 0
    }
    const items: Array<LiteratureItem> = await DBHelper.queryAllLiteratureItems()
    let live: number = 0
    for (let i: number = 0; i < items.length; i++) {
      if (items[i].deletedAt === 0) live++
    }
    info.localItems = live
    info.itemsWithoutPdf = (await DBHelper.queryLiteratureItemsWithoutPdf(500, 0)).length
    info.pdfsPulled = PreferencesUtil.getCloudPdfPulledTotal()
    return info
  }

  /** Count non-empty files directly under one directory (non-recursive). */
  private static async dumpCloudDirSample(dir: string, depth: number): Promise<void> {
    if (depth > 2) return
    let names: Array<string> = []
    try {
      names = await fs.listFile(dir)
    } catch (_e) {
      hilog.info(DOMAIN, TAG, `cloudDir sample: '${dir}' unreadable`)
      return
    }
    let dumped: number = 0
    for (let i: number = 0; i < names.length && dumped < 12; i++) {
      const child: string = dir + '/' + names[i]
      try {
        const stat: fs.Stat = await fs.stat(child)
        if (stat.isDirectory()) {
          hilog.info(DOMAIN, TAG, `cloudDir sample d${depth}: [DIR] ${names[i]}`)
          await CloudSyncService.dumpCloudDirSample(child, depth + 1)
        } else {
          hilog.info(DOMAIN, TAG, `cloudDir sample d${depth}: ${names[i]} ` +
            `${stat.size.toString()} bytes`)
        }
        dumped++
      } catch (_e) {
      }
    }
  }

  /** Count non-empty files directly under one directory (non-recursive). */
  private static async countMaterializedFiles(dir: string): Promise<number> {
    let count: number = 0
    let names: Array<string> = []
    try {
      names = await fs.listFile(dir)
    } catch (_e) {
      return 0
    }
    for (let i: number = 0; i < names.length; i++) {
      try {
        const child: string = dir + '/' + names[i]
        const stat: fs.Stat = await fs.stat(child)
        if (!stat.isDirectory() && stat.size > 0) count++
      } catch (_e) {
      }
    }
    return count
  }

  /** Recursive variant for tree-shaped channels (the visible mirror). */
  private static async countMaterializedFilesRecursive(dir: string): Promise<number> {
    let count: number = 0
    let names: Array<string> = []
    try {
      names = await fs.listFile(dir)
    } catch (_e) {
      return 0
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
      if (isDir) {
        count += await CloudSyncService.countMaterializedFilesRecursive(child)
      } else if (size > 0) {
        count++
      }
    }
    return count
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
  static async waitForFileSyncRound(timeoutMs: number): Promise<string> {
    try {
      const fileSync: cloudSync.FileSync = new cloudSync.FileSync()
      const verdict: string = await new Promise<string>((resolve: (v: string) => void) => {
        let settled: boolean = false
        const finish: (v: string) => void = (v: string): void => {
          if (!settled) {
            settled = true
            try {
              fileSync.off('progress')
            } catch (_e) {
            }
            resolve(v)
          }
        }
        fileSync.on('progress', (pg: cloudSync.SyncProgress) => {
          if (pg.state === cloudSync.SyncState.COMPLETED) finish('completed')
          if (pg.state === cloudSync.SyncState.UPLOAD_FAILED ||
            pg.state === cloudSync.SyncState.DOWNLOAD_FAILED ||
            pg.state === cloudSync.SyncState.STOPPED) {
            hilog.warn(DOMAIN, TAG,
              `file sync failure: state=${pg.state.toString()} error=${pg.error}`)
            finish('failed')
          }
        })
        fileSync.start().catch((_e: Error) => finish('failed'))
        setTimeout((): void => finish('timeout'), timeoutMs)
      })
      return verdict
    } catch (_e) {
      return 'timeout'
    }
  }

  static async waitForFileSyncCompleted(timeoutMs: number): Promise<boolean> {
    return (await CloudSyncService.waitForFileSyncRound(timeoutMs)) === 'completed'
  }

  private static async walkCloudUsage(dir: string, info: CloudUsageInfo): Promise<void> {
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
      if (isDir) {
        await CloudSyncService.walkCloudUsage(child, info)
      } else {
        info.fileCount++
        info.totalBytes += size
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
    await DBHelper.deleteAllCloudSyncObjects()
    PreferencesUtil.setCloudMirrorIndex('')
    PreferencesUtil.setCloudRemoteEtag('')
    PreferencesUtil.setCloudPushedSha('')
    PreferencesUtil.setCloudLastSuccess(0, '')
    PreferencesUtil.setCloudWeeklyBackupAt(0)
    PreferencesUtil.setCloudMirrorScanAt(0)
    PreferencesUtil.setCloudPullBlockedUntil(0)
    PreferencesUtil.setCloudPushBlockedUntil(0)
  }

  /**
   * Locate a visible-mirror PDF purely from its content hash:
   *   <category>/<sha16>/<attachment file name>
   * The attachment file name is only recorded inside the folder's
   * metadata.json, so a probe of that fixed name identifies the folder.
   * Probe order: (1) the item's own primary category path — the receiving
   * device knows it from the metadata archive, it is one request, and it is
   * the ONLY way nested collections (a/b/<sha16>) can be found; (2) the
   * cached last-good category and the enumerable root categories; (3) one
   * level deeper under each root category (process-cached listings) for
   * items whose folder sits below a renamed or locale-dependent root.
   * Returns the remote PDF path ('' when not found).
   */
  private static async discoverMirrorPdf(client: CloudStorageClient,
    sha256: string, preferredCategoryPath: string = ''): Promise<string> {
    if (sha256.length < 16) return ''
    const sha16: string = sha256.substring(0, 16)
    if (preferredCategoryPath.length > 0) {
      const found: string = await CloudSyncService.probeMirrorPdf(
        client, preferredCategoryPath, sha16)
      hilog.info(DOMAIN, TAG, `mirror discovery: preferred='${preferredCategoryPath}' ` +
        `sha16=${sha16} hit=${found.length > 0 ? 'yes' : 'no'}`)
      if (found.length > 0) return found
    }
    const root: WebDavListResult = await client.listCollection(
      CloudSyncService.remotePath(''))
    if (!root.ok) return ''
    const categories: Array<string> = []
    if (CloudSyncService.lastGoodMirrorCategory.length > 0) {
      categories.push(CloudSyncService.lastGoodMirrorCategory)
    }
    for (let i: number = 0; i < root.entries.length; i++) {
      const entry: WebDavEntry = root.entries[i]
      if (!entry.isCollection) continue
      if (entry.name === CloudSyncService.CONTROL_DIR || entry.name.startsWith('.') ||
        entry.name === CloudSyncService.lastGoodMirrorCategory) continue
      categories.push(entry.name)
    }
    for (let c: number = 0; c < categories.length; c++) {
      const found: string = await CloudSyncService.probeMirrorPdf(
        client, categories[c], sha16)
      if (found.length > 0) return found
    }
    for (let c: number = 0; c < categories.length; c++) {
      const subs: Array<string> = await CloudSyncService.mirrorSubCategories(
        client, categories[c])
      for (let s: number = 0; s < subs.length; s++) {
        const found: string = await CloudSyncService.probeMirrorPdf(
          client, subs[s], sha16)
        if (found.length > 0) return found
      }
    }
    return ''
  }

  /** Probe exactly one candidate mirror folder for this content hash. */
  private static async probeMirrorPdf(client: CloudStorageClient,
    categoryPath: string, sha16: string): Promise<string> {
    const metaPath: string = categoryPath + '/' + sha16 + '/metadata.json'
    const meta: WebDavResponse | null = await client.getText(
      CloudSyncService.remotePath(metaPath))
    if (meta === null || !meta.ok || meta.bodyText.length === 0) return ''
    const descriptor: SingleItemArchiveDescriptor | null =
      LibraryTransferService.describeSingleItemArchive(meta.bodyText)
    if (descriptor === null || descriptor.attachmentRelativePath.length === 0) return ''
    const slash: number = descriptor.attachmentRelativePath.lastIndexOf('/')
    const pdfName: string = slash >= 0 ?
      descriptor.attachmentRelativePath.substring(slash + 1) :
      descriptor.attachmentRelativePath
    if (pdfName.length === 0 || !pdfName.toLowerCase().endsWith('.pdf')) return ''
    CloudSyncService.lastGoodMirrorCategory = categoryPath
    return categoryPath + '/' + sha16 + '/' + pdfName
  }

  /** Child collections of one mirror category, cached for the process. */
  private static mirrorSubCategoryCache: Record<string, Array<string>> = {}
  private static async mirrorSubCategories(client: CloudStorageClient,
    categoryPath: string): Promise<Array<string>> {
    const cached: Array<string> | undefined =
      CloudSyncService.mirrorSubCategoryCache[categoryPath]
    if (cached !== undefined) return cached
    const subs: Array<string> = []
    const listing: WebDavListResult = await client.listCollection(
      CloudSyncService.remotePath(categoryPath))
    if (listing.ok) {
      for (let i: number = 0; i < listing.entries.length; i++) {
        const entry: WebDavEntry = listing.entries[i]
        if (!entry.isCollection || entry.name.startsWith('.') ||
          entry.name === CloudSyncService.CONTROL_DIR) continue
        subs.push(categoryPath + '/' + entry.name)
      }
    }
    CloudSyncService.mirrorSubCategoryCache[categoryPath] = subs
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
    onProgress: (stage: string) => void = (_s: string): void => {}): Promise<number> {
    if (!PreferencesUtil.isCloudSyncConfigured()) return 0
    const probeCutoff: number = Date.now() - 24 * 60 * 60 * 1000
    // Probe the whole missing-PDF population in one pass (cap 500): the
    // daemon delivers files in its own order, so restricting the window to
    // the newest items starves exactly the ones that are already ready.
    const items: Array<LiteratureItem> =
      await DBHelper.queryLiteratureItemsWithoutPdf(500, probeCutoff)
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
    for (let i: number = 0; i < items.length && pulled < maxDownloads; i++) {
      if (WebDavClient.budgetExhausted()) {
        hilog.info(DOMAIN, TAG, 'pdf sweep paused: request budget')
        break
      }
      const item: LiteratureItem = items[i]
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
        await DBHelper.queryCloudSyncPdfPathByItem(item.id))
      if (mirrorPdf.length > 0) {
        downloaded = await CloudSyncService.downloadArchiveTo(client, mirrorPdf, tmpPath)
        if (!downloaded && client instanceof HuaweiCloudClient) {
          // The daemon truncates long file names on delivery: the content is
          // in the sha16 folder under a shortened name. Take the .pdf that is
          // actually there and re-point this item's record at it.
          const folder: string = mirrorPdf.substring(0, mirrorPdf.lastIndexOf('/'))
          const alt: string = await client.findPdfInFolder(folder)
          if (alt.length > 0) {
            downloaded = await CloudSyncService.downloadArchiveTo(client, alt, tmpPath)
            if (downloaded) {
              await DBHelper.upsertCloudSyncObject(
                CloudSyncService.dbRemotePath(alt), item.id, itemKey,
                '', '', CloudSyncService.dbRemotePath(alt),
                '', item.dateModified, 'synced')
            }
          }
        }
        if (!downloaded) {
          queuedDownloads.push(mirrorPdf)
        }
      }
      if (!downloaded) {
        const metaFull: string = CloudSyncService.remotePath(
          await CloudSyncService.metaPathFor(itemKey))
        let metaResponse: WebDavResponse | null = null
        try {
          metaResponse = await client.getText(metaFull)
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
            await DBHelper.upsertCloudSyncObject(`absent|${item.id}`, item.id, itemKey,
              '', '', `absent://${item.id}`, '', 0, 'absent')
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
        if (descriptor !== null) {
          expectedSha256 = descriptor.attachmentSha256
          rawName = descriptor.title.length > 0 ? descriptor.title : ''
        }
        if (expectedSha256.length === 0) continue
        const collectionIds: Array<number> =
          await DBHelper.queryCollectionIdsByArticleId(item.id)
        preferredCategory = StorageService.getPrimaryCollectionRelativePath(
          collectionIds, collections, unsortedName)
        const discoveredPath: string = await CloudSyncService.discoverMirrorPdf(
          client, expectedSha256, preferredCategory)
        if (discoveredPath.length > 0) {
          downloaded = await CloudSyncService.downloadArchiveTo(client, discoveredPath, tmpPath)
          if (!downloaded && client instanceof HuaweiCloudClient) {
            const folder: string = discoveredPath.substring(0, discoveredPath.lastIndexOf('/'))
            const alt: string = await client.findPdfInFolder(folder)
            if (alt.length > 0) {
              downloaded = await CloudSyncService.downloadArchiveTo(client, alt, tmpPath)
            }
          }
          if (!downloaded) {
            queuedDownloads.push(discoveredPath)
          }
          if (downloaded) {
            await DBHelper.upsertCloudSyncObject(
              CloudSyncService.dbRemotePath(discoveredPath), item.id, itemKey,
              '', '', CloudSyncService.dbRemotePath(discoveredPath),
              expectedSha256, item.dateModified, 'synced')
          }
        }
        if (!downloaded) {
          // Legacy channel (pre single-copy scheme): already-materialized
          // objects copies from earlier uploads. Huawei lazy mount: most
          // copies materialize locally over successive daemon rounds and
          // on-demand downloads cannot be forced (the file service rejects
          // the request), so a cheap local existence check skips items whose
          // copy has not been delivered yet instead of stalling on each.
          if (client instanceof HuaweiCloudClient) {
            if (!(await client.isMaterialized(CloudSyncService.pdfPathFor(expectedSha256)))) {
              // Listed in the cloud view but content not delivered yet (the
              // 0-byte placeholder passes existence checks) — queue it for
              // the batch downloader instead of dropping it.
              queuedDownloads.push(CloudSyncService.pdfPathFor(expectedSha256))
              continue
            }
          }
          downloaded = await CloudSyncService.downloadArchiveTo(
            client, CloudSyncService.pdfPathFor(expectedSha256), tmpPath)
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
        await DBHelper.insertAttachment(created)
        pulled++
        PreferencesUtil.addCloudPdfPulledTotal(1)
        // Tell the UI a PDF just landed so the article list flips its icon
        // immediately instead of waiting for the next data change.
        const pdfReady: number = AppStorage.get<number>('pdfStoreReadyVersion') ?? 0
        AppStorage.setOrCreate<number>('pdfStoreReadyVersion', pdfReady + 1)
      } catch (insertError) {
        hilog.warn(DOMAIN, TAG,
          `pdf sweep attach failed: ${(insertError as Error).message}`)
      }
    }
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

  /**
   * Incremental upload (pull-then-push). Appends a delta with this device's
   * changes; never touches the cloud base or other devices' deltas, so a
   * second confirmation is not required for safety.
   */
  /**
   * Single-file sync (Zotero-style economy): GET the canonical metadata
   * archive, merge it into the local database with the per-item LWW
   * pipeline, then publish the full metadata archive back behind an
   * If-Match precondition. Two small requests per sync; every pass
   * rewrites the complete canonical state, so nothing can wedge.
   */
  static async uploadArchive(context: common.UIAbilityContext,
    onStage: (stage: ResourceStr) => void,
    verifyMirror: boolean = true,
    longWait: boolean = false): Promise<CloudSyncResult> {
    const result: CloudSyncResult = new CloudSyncResult()
    if (CloudSyncService.syncInProgress) {
      result.message = CloudSyncService.busyMessage(context)
      return result
    }
    CloudSyncService.syncInProgress = true
    const syncStartedAt: number = Date.now()
    try {
      await CloudSyncService.syncProviderTransport()
      if (PreferencesUtil.getCloudProvider() === 'huawei') {
        // FileSync.start() kicks the daemon into a reconciliation pass.
        // Wait for the daemon to finish pulling remote cloud files (including
        // the Citeora/ directory) before we write anything locally — otherwise
        // our local writes race the daemon and create Citeora(1)/ or
        // library(n).citeora conflict copies.
        const settled: boolean = await CloudSyncService.waitForFileSyncCompleted(30000)
        if (!settled) {
          // Give the daemon a bit more time even if the round hasn't
          // fully completed — the key directories are usually ready by now.
          await new Promise<void>((resolve: () => void) => setTimeout(resolve, 5000))
        }
        hilog.info(DOMAIN, TAG,
          `daemon settled: ${settled ? 'COMPLETED' : 'still running (5s grace given)'}`)
        // Clean up any leftover conflict copies (Citeora(1), etc.) from
        // previous daemon reconciliation races. This happens while the daemon
        // is still running (pull phase), before we pause it for writes.
        const client0: CloudStorageClient = CloudSyncService.clientFromConfig()
        if (client0 instanceof HuaweiCloudClient) {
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
        result.success = true
        result.message = CloudSyncService.downloadLimitedMessage()
        hilog.info(DOMAIN, TAG, 'upload skipped: push quota block active')
        return result
      }
      await CloudSyncService.ensureRemoteFolder(context)
      await CloudSyncService.ensureRemoteFolder(context, CloudSyncService.CONTROL_DIR)
      const client: CloudStorageClient = CloudSyncService.clientFromConfig()

      // PULL: fetch the canonical archive and merge it locally. A cheap HEAD
      // compares the remote ETag against the one stored at the last pull —
      // when no other device pushed anything, the whole download+merge is
      // skipped (the archive is a full snapshot, so skipping unchanged pulls
      // saves the largest recurring cost of a sync).
      onStage($r('app.string.cloud_stage_pull'))
      let etag: string = ''
      let pulledChanged: boolean = false
      let skipPull: boolean = false
      const pullDir: string = context.cacheDir + '/citeora-cloud-download'
      await CloudSyncService.ensureDirectory(pullDir)
      const pullLocal: string = pullDir + '/library.citeora'
      const headProbe: WebDavResponse | null = await client.head(
        CloudSyncService.remotePath(CloudSyncService.ARCHIVE_FILE))
      if (headProbe !== null && headProbe.ok) {
        const remoteEtag: string = headProbe.headers['etag'] ?? ''
        const storedEtag: string = PreferencesUtil.getCloudRemoteEtag()
        if (remoteEtag.length > 0 && storedEtag.length > 0 && remoteEtag === storedEtag) {
          skipPull = true
          etag = remoteEtag
          hilog.info(DOMAIN, TAG, 'pull skipped: remote archive unchanged (etag match)')
          // Upper bound on the short-circuit: the Huawei FUSE etag is a
          // local stand-in (size+mtime) that never changes until the daemon
          // delivers, so an etag match can be stale forever and mask real
          // remote changes. Force a full pull at least once every 6 hours.
          if (Date.now() - PreferencesUtil.getCloudLastForcedPullAt() > 6 * 60 * 60 * 1000) {
            skipPull = false
            etag = ''
            PreferencesUtil.setCloudLastForcedPullAt(Date.now())
            hilog.info(DOMAIN, TAG,
              'forced pull: etag short-circuit upper bound (6h) reached')
          }
        }
      }
      let pull: WebDavResponse | null = null
      // An ETag match above already proves the remote archive exists.
      let remoteArchiveFound: boolean = skipPull
      if (!skipPull) {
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
      remoteArchiveFound = skipPull ||
        (pull !== null && pull.ok && pull.body.byteLength > 0)
      let deferred: boolean = false
      if (PreferencesUtil.getCloudProvider() === 'huawei' && !remoteArchiveFound &&
        PreferencesUtil.getCloudLastSuccessAt() > 0) {
        // This device has synced from this cloud before, yet the archive is
        // unreadable now — the daemon has not delivered the cloud's current
        // archive (or a reset/re-upload is still propagating). Pushing our
        // local snapshot now would overwrite cloud data and create
        // library(n).citeora conflict copies. Defer the whole push; the
        // daemon keeps delivering and a later pass picks everything up.
        hilog.info(DOMAIN, TAG,
          'push deferred: remote archive not delivered yet (avoid conflict copies)')
        onStage($r('app.string.cloud_no_backup_stage'))
        result.success = true
        result.deferred = true
        result.message = '云端数据尚未同步到本机，已暂停上传以避免冲突副本，稍后自动重试'
        deferred = true
        PreferencesUtil.appendCloudActivityLog('云端归档未送达，已暂停上传等待自动重试')
      }
      if (deferred) {
        // Defer path: the PUSH phase and the empty-push guard below are
        // skipped entirely, but the restoration channels keep running — a
        // wedged push must never block PDF restoration, and their batch
        // download requests actively nudge the daemon to deliver (which is
        // what finally un-wedges the archive itself). Bookkeeping calls
        // (markSyncSucceeded / completeCloudSyncEventsCreatedBefore) stay
        // off this path: a defer is not a success.
        try {
          if (PreferencesUtil.isCloudSyncConfigured() && !WebDavClient.budgetExhausted()) {
            const sweptDeferred: number = await CloudSyncService.sweepMissingCloudPdfs(
              context, client, verifyMirror ? 500 : 10, onStage)
            if (sweptDeferred > 0) {
              result.changed = true
            }
          }
        } catch (sweepError) {
          hilog.warn(DOMAIN, TAG, 'pdf sweep failed: ' + (sweepError as Error).message)
        }
        if (!WebDavClient.budgetExhausted()) {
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
        hilog.info(DOMAIN, TAG, 'sync: deferred (archive not delivered yet)')
        return result
      }
      if (!skipPull && pull === null) {
        // No archive on the cloud at all — say so instead of leaving a
        // "pulling" stage on screen.
        onStage($r('app.string.cloud_no_backup_stage'))
        hilog.info(DOMAIN, TAG, 'pull: no remote archive (cloud has no backup yet)')
      }
      if (pull !== null && pull.ok && pull.body.byteLength > 0) {
        etag = pull.headers['etag'] ?? ''
        PreferencesUtil.setCloudRemoteEtag(etag)
        // A real successful pull refreshes the forced-pull clock, so the 6h
        // etag short-circuit bound restarts fairly instead of forcing again
        // on the very next sync.
        PreferencesUtil.setCloudLastForcedPullAt(Date.now())
        const file: fs.File = await fs.open(pullLocal,
          fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC)
        try {
          await fs.write(file.fd, pull.body)
        } finally {
          await fs.close(file)
        }
        const imported: LibraryTransferResult =
          await LibraryTransferService.importLibraryFile(pullLocal, context)
        if (!imported.success) {
          throw new Error('cloud merge failed: ' + imported.message)
        }
        pulledChanged = imported.imported > 0 || imported.merged > 0
        await DBHelper.promoteAllReadSnapshots()
        // The archive carries feed records and RSS read-state deltas: refresh
        // the subscription UI immediately instead of waiting for the user to
        // tap the RSS tab (unread badges listen on feedDataVersion).
        CloudSyncService.bumpFeedAndWebsiteVersions()
      } else if (pull !== null && pull.ok) {
        // A 0-byte archive is an interrupted upload, not a valid empty
        // library: ignore it and let the mirror scan rebuild the state.
        hilog.warn(DOMAIN, TAG, 'pull skipped: remote archive is 0 bytes')
      } else if (pull !== null && pull.status === 409) {
        PreferencesUtil.setCloudPullBlockedUntil(Date.now() + 60 * 60 * 1000)
        PreferencesUtil.setCloudPushBlockedUntil(Date.now() + 60 * 60 * 1000)
        result.success = false
        result.message = CloudSyncService.downloadLimitedMessage()
        hilog.warn(DOMAIN, TAG, 'transfer blocked by 409; deferred 1h')
        return result
      } else if (pull !== null && !pull.ok) {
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

      // PDF catch-up, right after the archive pull: pulls any cloud PDFs the
      // local items are missing and queues the not-yet-delivered ones for
      // background download. A wedged push must never block PDF restoration.
      // WebDAV: the per-PDF sweep probes meta artifacts that new uploads no
      // longer create and burns several requests per item — on that provider
      // it is manual-sync-only; auto syncs rely on the item-zip channel.
      try {
        if (PreferencesUtil.isCloudSyncConfigured() && !WebDavClient.budgetExhausted() &&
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

      // Metadata-only sync: PDFs live on the device that imported them and
      // never travel through the cloud. The per-item mirror tree, the hidden
      // meta artifacts and the background PDF sweep were removed from the
      // flow — a fresh device restores the full literature list from this
      // archive alone, and PDF-less items open their web page on demand.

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
          result.success = true
          result.changed = false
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
      onStage($r('app.string.cloud_stage_delta'))
      const workDir: string = context.cacheDir + '/citeora-cloud-upload'
      await CloudSyncService.ensureDirectory(workDir)
      const localArchive: string = workDir + '/library.citeora'
      const exported: LibraryTransferResult = await LibraryTransferService.exportLibraryFile(
        localArchive, context, 0, false)
      if (!exported.success) {
        result.message = exported.message
        return result
      }
      let data: ArrayBuffer = await CloudSyncService.readAllBytes(localArchive)
      const localSha: string = await StorageService.sha256File(localArchive)
      let currentEtag: string = etag
      // PDFs travel through the visible mirror tree, which only a manual sync
      // rebuilds. A device holding local PDFs must reach the rebuild even when
      // the metadata archive is unchanged — on Huawei the bypass is
      // unconditional for manual syncs (per-file skip decisions are local DB
      // checks); on WebDAV pending-upload records key the same bypass.
      const huaweiProvider: boolean = PreferencesUtil.getCloudProvider() === 'huawei'
      const retryPendingUploads: boolean = verifyMirror && (huaweiProvider ||
        await DBHelper.hasPendingCloudSyncObjects(false))
      if (localSha === PreferencesUtil.getCloudPushedSha() && !pulledChanged &&
        !retryPendingUploads) {
        result.success = true
        result.changed = false
        result.message = I18nUtil.getString(context, $r('app.string.cloud_up_to_date').id)
        PreferencesUtil.setCloudLastPushAt(Date.now())
        await DBHelper.completeCloudSyncEventsCreatedBefore(syncStartedAt)
        CloudSyncService.markSyncSucceeded()
        hilog.info(DOMAIN, TAG, 'sync: already up to date (content sha match)')
        return result
      }
      let pushed: boolean = false
      for (let attempt: number = 0; attempt < 3 && !pushed; attempt++) {
        const put: WebDavResponse = client instanceof WebDavClient ?
          await client.putBufferIfMatch(
            CloudSyncService.remotePath(CloudSyncService.ARCHIVE_FILE),
            data, currentEtag) :
          await client.putBuffer(
            CloudSyncService.remotePath(CloudSyncService.ARCHIVE_FILE), data)
        if (put.ok) {
          pushed = true
          currentEtag = put.headers['etag'] ?? currentEtag
          break
        }
        if (put.status === 409) {
          PreferencesUtil.setCloudPushBlockedUntil(Date.now() + 60 * 60 * 1000)
          result.message = CloudSyncService.downloadLimitedMessage()
          hilog.warn(DOMAIN, TAG, 'archive PUT 409 body=' + put.bodyText.substring(0, 160))
          return result
        }
        if (put.status === 412) {
          onStage($r('app.string.cloud_stage_pull'))
          const again: WebDavResponse | null = await CloudSyncService.pullArchiveWithFallback(
            client, CloudSyncService.remotePath(CloudSyncService.ARCHIVE_FILE), pullLocal)
          if (again === null || !again.ok) {
            throw new Error('conflict re-pull failed')
          }
          currentEtag = again.headers['etag'] ?? ''
          const conflictFile: fs.File = await fs.open(pullLocal,
            fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC)
          try {
            await fs.write(conflictFile.fd, again.body)
          } finally {
            await fs.close(conflictFile)
          }
          const reImported: LibraryTransferResult =
            await LibraryTransferService.importLibraryFile(pullLocal, context)
          if (!reImported.success) {
            throw new Error('conflict merge failed: ' + reImported.message)
          }
          await DBHelper.promoteAllReadSnapshots()
          CloudSyncService.bumpFeedAndWebsiteVersions()
          const reExported: LibraryTransferResult =
            await LibraryTransferService.exportLibraryFile(localArchive, context, 0, false)
          if (!reExported.success) {
            result.message = reExported.message
            return result
          }
          data = await CloudSyncService.readAllBytes(localArchive)
          continue
        }
        throw new Error(CloudSyncService.httpErrorMessage(put))
      }
      if (!pushed) {
        result.message = I18nUtil.getString(context, $r('app.string.cloud_action_failed').id)
        return result
      }
      PreferencesUtil.setCloudPushedSha(localSha)
      PreferencesUtil.setCloudRemoteEtag(currentEtag)
      PreferencesUtil.setCloudLastSync(Date.now(), CloudSyncService.deviceName())
      PreferencesUtil.setCloudLastPushAt(Date.now())
      result.success = true
      result.changed = true
      // Per-item zip channel: every item with local PDFs is packed into ONE
      // zip (single-item archive + files, original names preserved) and
      // written to attachments/<keyhash>.zip; items missing their PDF
      // download their zip and import it through the standard pipeline.
      // Runs on EVERY pass for both providers: the zip is the canonical PDF
      // channel (one GET per item, upload is DB-gated so steady state costs
      // no requests at all). WebDAV auto-syncs previously fell back to the
      // per-PDF sweep instead — that channel burns several requests per item
      // against Jianguoyun's request budget and is now manual-sync-only.
      if (!WebDavClient.budgetExhausted()) {
        if (client instanceof HuaweiCloudClient) {
          try {
            // NOTE: remotePath() adds the 'Citeora/' namespace prefix; a bare
            // pathFor('attachments') resolves to cloud/attachments (no such
            // dir) and raised a misleading ENOENT warning on every sync.
            const attNames: Array<string> = await fs.listFile(
              (client as HuaweiCloudClient).pathFor(
                CloudSyncService.remotePath('attachments')))
            hilog.info(DOMAIN, TAG,
              `attachments dir listing: ${attNames.length.toString()} entries`)
          } catch (listError) {
            hilog.warn(DOMAIN, TAG,
              'attachments listing failed: ' + (listError as Error).message)
          }
        }
        try {
          await CloudSyncService.uploadItemZips(context, client)
        } catch (zipUploadError) {
          hilog.warn(DOMAIN, TAG,
            'item zip upload failed: ' + (zipUploadError as Error).message)
        }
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
        }
      }

      await DBHelper.completeCloudSyncEventsCreatedBefore(syncStartedAt)
      // With manualConflictResolution enabled, clear the conflict flags on
      // all files we wrote (archive + item zips) BEFORE triggering the daemon
      // sync. The daemon blocks uploads on files flagged as conflicting — if
      // we clear AFTER the sync round, the files never upload in that round.
      await CloudSyncService.clearCloudConflictFlags(context)
      // Now trigger the daemon to pick up our writes and upload them.
      await CloudSyncService.syncProviderTransport()
      // A copy into cloudFileDir is not "on the cloud" until the daemon
      // reports the round COMPLETED. Wait a bounded window so small deltas
      // are truly uploaded before we claim success; large backlogs keep
      // going in the background.
      if (PreferencesUtil.getCloudProvider() === 'huawei') {
        const uploaded: boolean = await CloudSyncService.waitForFileSyncCompleted(
          verifyMirror ? 90000 : 30000)
        hilog.info(DOMAIN, TAG,
          `file sync round: ${uploaded ? 'COMPLETED' : 'still running in background'}`)
      }
      CloudSyncService.markSyncSucceeded()
      if (!remoteArchiveFound) {
        // First upload into an empty cloud: state it plainly instead of a
        // generic "sync done".
        result.message = I18nUtil.getString(context,
          $r('app.string.cloud_first_upload_done').id)
      }
      hilog.info(DOMAIN, TAG, 'sync: OK (single-file)')
    } catch (e) {
      result.message = (e as Error).message
      hilog.error(DOMAIN, TAG, 'uploadArchive failed: ' + (e as Error).message)
    } finally {
      CloudSyncService.syncInProgress = false
      // Best-effort cleanup of sync work directories that accumulate stale
      // temp files when the sync is interrupted or when individual item
      // unlink calls are skipped on error paths.
      await CloudSyncService.removeTreeSafe(context.cacheDir + '/citeora-zipdl')
      await CloudSyncService.removeTreeSafe(context.cacheDir + '/citeora-pdf-sweep')
      await CloudSyncService.removeTreeSafe(context.cacheDir + '/citeora-cloud-download')
      await CloudSyncService.removeTreeSafe(context.cacheDir + '/citeora-cloud-upload')
      // citeora-itemzip-* staging directories: each buildItemZip() call creates
      // one, and the finally block in uploadItemZips now removes them per-item,
      // but older builds left them behind. Sweep the cache dir for any remaining.
      await CloudSyncService.removeItemZipStagingDirs(context)
    }
    return result
  }

  /** Download-and-merge the canonical archive without publishing. */
  static async restoreFromCloudArchive(context: common.UIAbilityContext): Promise<boolean> {
    const client: CloudStorageClient = CloudSyncService.clientFromConfig()
    const pullDir: string = context.cacheDir + '/citeora-cloud-download'
    await CloudSyncService.ensureDirectory(pullDir)
    const pullLocal: string = pullDir + '/library.citeora'
    const ok: boolean = await CloudSyncService.downloadArchiveTo(
      client, CloudSyncService.remotePath(CloudSyncService.ARCHIVE_FILE), pullLocal)
    if (!ok) return false
    const imported: LibraryTransferResult =
      await LibraryTransferService.importLibraryFile(pullLocal, context)
    if (!imported.success) {
      throw new Error(imported.message)
    }
    await DBHelper.promoteAllReadSnapshots()
    CloudSyncService.bumpFeedAndWebsiteVersions()
    return imported.imported > 0 || imported.merged > 0
  }

  /** HEAD the canonical archive to learn whether the cloud copy moved. */
  static async hasRemoteLibraryChanged(): Promise<boolean> {
    try {
      const client: CloudStorageClient = CloudSyncService.clientFromConfig()
      const head: WebDavResponse | null = await client.head(
        CloudSyncService.remotePath(CloudSyncService.ARCHIVE_FILE))
      if (head === null || !head.ok) return false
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
      const head: WebDavResponse | null = await client.head(
        CloudSyncService.remotePath(CloudSyncService.ARCHIVE_FILE))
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
  private static async ensureFolderPath(context: common.UIAbilityContext,
    client: CloudStorageClient, segments: Array<string>): Promise<void> {
    // Callers pass repo-relative segments (e.g. Library/<category>/<hash>).
    // The provider root (Citeora for Huawei, the configured WebDAV folder
    // otherwise) is prepended here so folders always land INSIDE it.
    let cumulative: string = CloudSyncService.remoteDirName()
    for (let i: number = 0; i < segments.length; i++) {
      const segment: string = segments[i].trim()
      if (segment.length === 0) {
        continue
      }
      cumulative = cumulative.length > 0 ? cumulative + '/' + segment : segment
      if (CloudSyncService.ensuredFolders[cumulative] === true) {
        continue
      }
      const probe: WebDavResponse | null = await client.getText(cumulative + '/')
      if (probe !== null && probe.ok) {
        CloudSyncService.ensuredFolders[cumulative] = true
        continue
      }
      const created: WebDavResponse = await client.makeCollection(cumulative)
      if (!created.ok && created.status !== 405) {
        throw new Error((created.status === 409 ?
          CloudSyncService.httpErrorMessage(created) :
          I18nUtil.getString(context,
            $r('app.string.cloud_err_folder_missing').id) +
          ` (${cumulative}) HTTP ${created.status}`) +
          (created.errorMessage.length > 0 ? ' ' + created.errorMessage : ''))
      }
      CloudSyncService.ensuredFolders[cumulative] = true
    }
  }

  private static addWantedFolders(segments: Array<string>, wantedFolders: Record<string, boolean>): void {
    let cumulative: string = ''
    for (let i: number = 0; i < segments.length; i++) {
      cumulative = cumulative.length > 0 ? cumulative + '/' + segments[i] : segments[i]
      wantedFolders[cumulative] = true
    }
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
      await CloudSyncService.ensureRemoteFolder(context)
      await CloudSyncService.ensureRemoteFolder(context, CloudSyncService.CONTROL_DIR)
      const client: CloudStorageClient = CloudSyncService.clientFromConfig()
      const stagePrefix: string = I18nUtil.getString(context,
        $r('app.string.cloud_mirror_stage').id)
      const unsortedName: string = I18nUtil.getString(context,
        $r('app.string.cloud_mirror_unsorted').id)
      const collections: Array<Collection> = await DBHelper.queryAllCollections()

      const items: Array<LiteratureItem> = await DBHelper.queryAllLiteratureItems()
      const wantedFiles: Record<string, boolean> = {}
      const wantedFolders: Record<string, boolean> = {}
      const plans: Array<MirrorItemPlan> = []
      const successfulPaths: Array<string> = []
      let uploaded: number = 0
      let existing: number = 0
      let deleted: number = 0
      let failed: number = 0
      let totalAttachments: number = 0
      let scanComplete: boolean = true
      const uploadedRecords: Array<MirrorUploadRecord> = []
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
              sourceExists = (await fs.access(sourcePath)) && (await fs.stat(sourcePath)).size > 0
            } catch (_accessError) {
              sourceExists = false
            }
          }
          if (!sourceExists) {
            failed++
            scanComplete = false
            continue
          }
          const sha256: string = await CloudSyncService.sha256FileCached(sourcePath)
          const attachmentFolder: string = CloudSyncService.visibleAttachmentFolder(
            sha256, attachment.id, item.id)
          // The mirror root (Library) must be part of the folder chain — PUT
          // targets include it, so its parents have to be created too.
          const itemSegments: Array<string> = categorySegments.concat([attachmentFolder])
          CloudSyncService.addWantedFolders(itemSegments, wantedFolders)
          const safeFileName: string = attachment.fileName.length > 0 &&
            attachment.fileName.indexOf('/') < 0 && attachment.fileName.indexOf('\\') < 0 ?
            attachment.fileName : 'original.pdf'
          const pdfRemote: string = itemSegments.join('/') + '/' + safeFileName
          const metadataRemote: string = itemSegments.join('/') + '/metadata.json'
          wantedFiles[pdfRemote] = true
          wantedFiles[metadataRemote] = true
          const itemJson: string = await LibraryTransferService.buildSingleItemArchiveJson(
            item.id, context, attachment.id)
          if (itemJson.length === 0) {
            failed++
            scanComplete = false
            continue
          }
          const plan: MirrorItemPlan = { 'segments': itemSegments, 'files': [] }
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
      for (let i: number = 0; i < plans.length; i++) {
        const plan: MirrorItemPlan = plans[i]
        await CloudSyncService.ensureFolderPath(context, client, plan.segments)
        for (let f: number = 0; f < plan.files.length; f++) {
          const file: MirrorFile = plan.files[f]
          onProgress(stagePrefix + ' ' + (i + 1).toString() + '/' + plans.length.toString())
          try {
            const dbPath: string = CloudSyncService.dbRemotePath(file.remote)
            const current: boolean = await DBHelper.isCloudSyncObjectCurrent(
              dbPath, file.sha256, file.revision)
            // DB state is the authority for skip decisions — a HEAD per file
            // per sync is hundreds of requests and trips Jianguoyun 503s.
            if (current) {
              existing++
            } else {
              const response: WebDavResponse = file.isMetadata ?
                await client.putText(CloudSyncService.remotePath(file.remote), file.text) :
                await client.putBuffer(CloudSyncService.remotePath(file.remote),
                  await CloudSyncService.readAllBytes(file.source))
              if (!response.ok) throw new Error(CloudSyncService.httpErrorMessage(response))
              uploaded++
              let fileBytes: number = file.isMetadata ? file.text.length : 0
              if (!file.isMetadata) {
                try {
                  fileBytes = (await fs.stat(file.source)).size
                } catch (_statError) {
                  fileBytes = 0
                }
              }
              writtenBytes += fileBytes
              const record: MirrorUploadRecord = {
                'objectKey': dbPath,
                'itemId': file.itemId,
                'itemKey': file.itemKey,
                'attachmentId': file.attachmentId,
                'localPath': file.source,
                'remotePath': dbPath,
                'sha256': file.sha256,
                'revision': file.revision
              }
              uploadedRecords.push(record)
            }
            await DBHelper.upsertCloudSyncObject(dbPath, file.itemId, file.itemKey,
              file.attachmentId, file.source, dbPath, file.sha256, file.revision, 'synced')
            successfulPaths.push(file.remote)
          } catch (fileError) {
            failed++
            scanComplete = false
            hilog.warn(DOMAIN, TAG,
              `visible tree file failed ${file.remote}: ${(fileError as Error).message}`)
          }
        }
      }

      const storedPaths: Array<string> = await DBHelper.queryCloudSyncObjectPaths()
      let oldIndex: Array<string> = []
      for (let i: number = 0; i < storedPaths.length; i++) {
        if (!CloudSyncService.isCurrentProviderDbPath(storedPaths[i])) continue
        const visiblePath: string = storedPaths[i].startsWith('huawei|') ?
          storedPaths[i].substring('huawei|'.length) : storedPaths[i]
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
        const staleFolders: Record<string, boolean> = {}
        for (let i: number = 0; i < oldIndex.length; i++) {
          const path: string = oldIndex[i]
          if (wantedFiles[path] === true) continue
          // Control-channel artifacts (objects/pdf, objects/meta, deltas)
          // live under .citeora-sync and are managed by their own flows —
          // they must NEVER be treated as stale mirror files. The old code
          // deleted them here every sync, then backfill re-uploaded them:
          // a delete/recreate loop that duplicated cloud revisions and
          // ballooned storage.
          if (path.indexOf(CloudSyncService.CONTROL_DIR + '/') === 0) continue
          onProgress(cleaningPrefix)
          const deleteResponse: WebDavResponse = await client.delete(
            CloudSyncService.remotePath(path))
          if (deleteResponse.ok || deleteResponse.status === 404) {
            deleted++
            await DBHelper.deleteCloudSyncObjectByRemotePath(
              CloudSyncService.dbRemotePath(path))
          } else {
            failed++
            successfulPaths.push(path)
          }
          const pathSegments: Array<string> = path.split('/')
          let cumulative: string = ''
          for (let s: number = 0; s < pathSegments.length - 1; s++) {
            cumulative = cumulative.length > 0 ? cumulative + '/' + pathSegments[s] : pathSegments[s]
            staleFolders[cumulative] = true
          }
        }
        const staleList: Array<string> = Object.keys(staleFolders).sort(
          (a: string, b: string): number => b.split('/').length - a.split('/').length)
        for (let i: number = 0; i < staleList.length; i++) {
          const folder: string = staleList[i]
          if (wantedFolders[folder] === true || folder === CloudSyncService.CONTROL_DIR) continue
          const deleteFolder: WebDavResponse = await client.delete(
            CloudSyncService.remotePath(folder))
          if (!deleteFolder.ok && deleteFolder.status !== 404 && deleteFolder.status !== 409) {
            failed++
          }
        }
      }

      PreferencesUtil.setCloudMirrorIndex(JSON.stringify(successfulPaths))
      PreferencesUtil.setCloudMirrorBuiltAt(Date.now())
      result.success = failed === 0
      result.changed = uploaded > 0 || deleted > 0
      result.message = I18nUtil.format(context,
        $r('app.string.cloud_mirror_done_detail').id,
        uploaded.toString(), existing.toString(), deleted.toString(), failed.toString())
      // Huawei: a write into cloudFileDir only becomes "on the cloud" when
      // the system daemon reports the round COMPLETED. Wait for that receipt;
      // when the round fails or never completes, roll this run's records back
      // to 'pending' so later syncs re-upload instead of permanently trusting
      // bytes the cloud may never have received (the unconditional 'synced'
      // record is what left libraries whose PDFs never reached the drive).
      if (PreferencesUtil.getCloudProvider() === 'huawei' && uploadedRecords.length > 0) {
        // ~250 KB/s uplink assumption, bounded to 15 minutes: the daemon
        // uploads in parallel while files are written, so the window only
        // starts once the write loop has ended.
        const roundTimeoutMs: number = Math.min(15 * 60 * 1000,
          30 * 1000 + Math.ceil(writtenBytes / 250))
        const verdict: string = await CloudSyncService.waitForFileSyncRound(roundTimeoutMs)
        hilog.info(DOMAIN, TAG, `huawei upload round: ${verdict} (` +
          `${uploadedRecords.length.toString()} files, ${writtenBytes.toString()} bytes, ` +
          `window ${roundTimeoutMs.toString()}ms)`)
        // CRITICAL: only a DEFINITE daemon failure may roll records back to
        // 'pending'. A timeout means the backlog is still draining in the
        // background — rewriting the files on the next pass would create a
        // new cloud revision for every file on every sync, which is the
        // multiply-growing cloud storage this once caused. Timeout keeps
        // 'synced': the daemon confirms on its own and receivers pick the
        // files up whenever they land.
        if (verdict === 'failed') {
          for (let i: number = 0; i < uploadedRecords.length; i++) {
            const record: MirrorUploadRecord = uploadedRecords[i]
            await DBHelper.upsertCloudSyncObject(record.objectKey, record.itemId,
              record.itemKey, record.attachmentId, record.localPath, record.remotePath,
              record.sha256, record.revision, 'pending')
          }
          result.message = result.message + ' ' + I18nUtil.getString(context,
            $r('app.string.cloud_mirror_upload_unconfirmed').id)
          result.success = false
        } else if (verdict === 'timeout') {
          hilog.warn(DOMAIN, TAG,
            'upload round timed out; keeping synced — the daemon continues ' +
            'uploading in the background, files are NOT rewritten')
        }
      }
      hilog.info(DOMAIN, TAG,
        `visible tree: items=${items.length} attachments=${totalAttachments} ` +
        `uploaded=${uploaded} existing=${existing} deleted=${deleted} failed=${failed}`)
    } catch (e) {
      result.message = (e as Error).message
      hilog.error(DOMAIN, TAG, `rebuildCategoryMirror failed: ${(e as Error).message}`)
    } finally {
      if (!partOfSync) CloudSyncService.syncInProgress = false
    }
    return result
  }


  private static bumpFeedAndWebsiteVersions(): void {
    const feedVersion: number = AppStorage.get<number>('feedDataVersion') ?? 0
    AppStorage.setOrCreate<number>('feedDataVersion', feedVersion + 1)
    const websiteVersion: number = AppStorage.get<number>('websiteDataVersion') ?? 0
    AppStorage.setOrCreate<number>('websiteDataVersion', websiteVersion + 1)
  }

  /** Pull-only sync: replay remote base/deltas this device has not seen. */
  static async downloadAndRestore(context: common.UIAbilityContext): Promise<CloudSyncResult> {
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
      await CloudSyncService.syncProviderTransport()
      const hasArchive: CloudSyncResult = await CloudSyncService.probeCloudLibrary()
      if (!hasArchive.success) {
        result.message = hasArchive.message
        return result
      }
      if (!hasArchive.cloudHasArchive) {
        result.success = true
        result.changed = false
        result.message = I18nUtil.getString(context, $r('app.string.cloud_no_remote').id)
        return result
      }
      const changed: boolean = await CloudSyncService.restoreFromCloudArchive(context)
      result.success = true
      result.changed = changed
      if (changed) {
        result.message = I18nUtil.getString(context, $r('app.string.cloud_done_restore').id)
      }
    } catch (e) {
      result.message = (e as Error).message
      hilog.error(DOMAIN, TAG, `downloadAndRestore failed: ${(e as Error).message}`)
    } finally {
      CloudSyncService.syncInProgress = false
    }
    return result
  }
}
