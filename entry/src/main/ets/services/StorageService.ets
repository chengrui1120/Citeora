import { picker } from '@kit.CoreFileKit'
import { ServiceMsg } from '../utils/ServiceMsg'
import { fileIo as fs } from '@kit.CoreFileKit'
import { fileShare } from '@kit.CoreFileKit'
import { fileUri } from '@kit.CoreFileKit'
import { common, Want, wantConstant } from '@kit.AbilityKit'
import { BusinessError } from '@kit.BasicServicesKit'
import { PreferencesUtil } from '../utils/PreferencesUtil'
import { FolderPickerHelper } from '../utils/FolderPickerHelper'
import { DBHelper } from '../model/DBHelper'
import { Attachment } from '../model/Attachment'
import { LiteratureItem } from '../model/LiteratureItem'
import { Collection } from '../model/Collection'
import { Tag } from '../model/Tag'
import { Note } from '../model/Note'
import { hilog } from '@kit.PerformanceAnalysisKit'
import { AsyncHasher, Sha256Compat } from '../utils/Sha256Compat'

const DOMAIN: number = 0xA000
const TAG: string = 'StorageService'
const STORAGE_DIR: string = 'Storage'
const COLLECTIONS_DIR: string = 'Collections'
// The user-visible sandbox projection deliberately matches the WebDAV root.
// Storage/ remains the compatibility-safe authoritative store until every
// existing installation has completed a verified migration.
const INTERNAL_LIBRARY_DIR: string = 'Citeora'
const INCOMING_DIR: string = '.citeora-incoming'
const TRASH_DIR: string = '.citeora-trash'
const METADATA_FILE: string = 'metadata.json'

class ItemMetadataFile {
  schemaVersion: number = 1
  itemKey: string = ''
  item: LiteratureItem = new LiteratureItem()
  attachment: Attachment | null = null
  attachments: Array<Attachment> = []
  collections: Array<Collection> = []
  tags: Array<Tag> = []
  notes: Array<Note> = []
  generatedAt: number = 0
}

export class StorageMigrationResult {
  success: boolean = false
  migrated: number = 0
  failed: number = 0
  skipped: number = 0
  oldDataRemoved: boolean = false
  message: string = ''
}

class MigrationReplacement {
  destinationPath: string = ''
  backupPath: string = ''
}

class FileHashCacheEntry {
  size: number = 0
  modifiedTime: string = ''
  changedTime: string = ''
  sha256: string = ''
}

/** Thrown when the picked folder is not readable/writable at all (user should pick another one). */
export class StoragePermissionError extends Error {
  constructor(message: string) {
    super(message)
  }
}

export class StorageService {
  private static librarySyncPromise: Promise<boolean> | null = null
  private static librarySyncRequested: boolean = false
  private static fileHashCache: Map<string, FileHashCacheEntry> = new Map<string, FileHashCacheEntry>()
  // External mode is deliberately fail-closed. This flag becomes true only
  // after the persisted grant has been activated and the configured root has
  // passed a read/write probe. The URI itself remains in preferences so the UI
  // can ask the user to authorize that same location again.
  private static externalPermissionHealthy: boolean = false

  /** Let long-running library jobs yield so rendering and input stay responsive. */
  private static async yieldToUi(): Promise<void> {
    await new Promise<void>((resolve: () => void): void => {
      setTimeout(resolve, 0)
    })
  }

  /** Convert picker/file URIs to paths before passing them to fs APIs. */
  static uriToPath(uri: string): string {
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

  /**
   * Check if external storage mode is enabled
   */
  static isExternalStorage(): boolean {
    return PreferencesUtil.getStorageMode() === 'external'
  }

  /**
   * Get the stored external folder URI
   */
  static getStorageUri(): string {
    return PreferencesUtil.getStorageUri()
  }

  /** Whether the configured external root is currently authorized and usable. */
  static isExternalStorageAvailable(): boolean {
    return !StorageService.isExternalStorage() || StorageService.externalPermissionHealthy
  }

  /** Whether the current device is in no-persist mode (FolderAuthorization unavailable). */
  static isNoPersistMode(): boolean {
    return PreferencesUtil.getStorageNoPersist()
  }

  /**
   * Re-check the configured external root without changing storage mode or URI.
   * EntryAbility may call this after activation to expose a re-authorization UI.
   */
  static checkExternalStorageHealth(): boolean {
    if (!StorageService.isExternalStorage()) {
      StorageService.externalPermissionHealthy = false
      return true
    }
    const folderUri: string = StorageService.normalizeFolderUri(PreferencesUtil.getStorageUri())
    StorageService.externalPermissionHealthy = StorageService.probeExternalRoot(folderUri)
    return StorageService.externalPermissionHealthy
  }

  private static probeExternalRoot(folderUri: string): boolean {
    if (folderUri.length === 0) return false
    try {
      const rootPath: string = StorageService.uriToPath(folderUri)
      hilog.info(DOMAIN, TAG, `[PERM-DEBUG] probeExternalRoot: uri='${folderUri.substring(0, 50)}...', path='${rootPath.substring(0, 50)}...'`)
      if (!fs.accessSync(rootPath, fs.AccessModeType.READ_WRITE)) {
        hilog.error(DOMAIN, TAG, `[PERM-DEBUG] probeExternalRoot: accessSync READ_WRITE FAILED for '${rootPath.substring(0, 50)}...'`)
        return false
      }
      const stat: fs.Stat = fs.statSync(rootPath)
      if (!stat.isDirectory()) {
        hilog.error(DOMAIN, TAG, `[PERM-DEBUG] probeExternalRoot: not a directory '${rootPath.substring(0, 50)}...'`)
        return false
      }
      // A directory listing verifies that the activated grant can actually be
      // used by FileIO; accessSync alone is insufficient on some providers.
      const listing: string[] = fs.listFileSync(rootPath)
      hilog.info(DOMAIN, TAG, `[PERM-DEBUG] probeExternalRoot: SUCCESS, ${listing.length} entries in root`)
      // Also verify that we can CREATE files, not just read/write existing ones.
      // This catches the case where WRITE_MODE was granted without CREATE_MODE.
      const probePath: string = rootPath + '/.citeora-probe-' + Date.now().toString()
      try {
        const probeFile: fs.File = fs.openSync(probePath, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE)
        fs.closeSync(probeFile.fd)
        fs.unlinkSync(probePath)
        hilog.info(DOMAIN, TAG, `[PERM-DEBUG] probeExternalRoot: write-create probe PASSED`)
      } catch (probeErr) {
        hilog.error(DOMAIN, TAG, `[PERM-DEBUG] probeExternalRoot: write-create probe FAILED: ${(probeErr as Error).message}`)
        // access+list work but file creation fails — permission is incomplete
        return false
      }
      return true
    } catch (e) {
      hilog.warn(DOMAIN, TAG, `[PERM-DEBUG] probeExternalRoot FAILED: ${(e as Error).message}`)
      return false
    }
  }

  /**
   * Open FolderPicker to let user select a local folder as literature storage root.
   * Persists the URI permission. The caller commits the selected location only
   * after existing attachments have been copied and verified.
   * Returns the selected URI, or '' on failure.
   */
  static async pickStorageFolder(context: common.UIAbilityContext): Promise<string> {
    try {
      const documentSelectOptions: picker.DocumentSelectOptions = new picker.DocumentSelectOptions()
      const folderSelSupported: boolean = canIUse('SystemCapability.FileManagement.UserFileService.FolderSelection')
      hilog.info(DOMAIN, TAG, `[PICKER-DEBUG] pickStorageFolder: FolderSelection supported=${folderSelSupported}`)
      if (folderSelSupported) {
        FolderPickerHelper.applyFolderSelectMode(documentSelectOptions)
      }
      documentSelectOptions.maxSelectNumber = 1

      const documentViewPicker: picker.DocumentViewPicker = new picker.DocumentViewPicker(context)
      const uris: string[] = await documentViewPicker.select(documentSelectOptions)

      if (uris.length === 0) {
        hilog.info(DOMAIN, TAG, 'pickStorageFolder: user cancelled')
        return ''
      }

      let folderUri: string = uris[0]
      hilog.info(DOMAIN, TAG, `[PICKER-DEBUG] Selected URI=${folderUri}`)

      if (!folderSelSupported) {
        // Check if MIXED mode returned a folder URI directly (2in1 devices)
        if (FolderPickerHelper.isFolderUri(folderUri)) {
          hilog.info(DOMAIN, TAG, `[PICKER-DEBUG] MIXED mode returned folder URI directly`)
        } else {
          const parentUri: string = StorageService.parentFolderUri(folderUri)
          if (parentUri.length === 0) {
            throw new Error(ServiceMsg.format('ss_parent_dir_undetermined'))
          }
          hilog.info(DOMAIN, TAG, `[PICKER-DEBUG] FolderSelection not supported, derived parent URI=${parentUri}`)
          folderUri = parentUri
        }
      }

      await StorageService.persistFolderPermission(folderUri)

      // The source folder picked by the user may differ from the configured
      // storage root.  If the configured root's permission was not healthy,
      // try re-activating it now — the picker interaction may have refreshed
      // the sandbox token on some platforms.
      if (StorageService.isExternalStorage() && !StorageService.externalPermissionHealthy) {
        hilog.info(DOMAIN, TAG, `[PICKER-DEBUG] Configured storage permission not healthy, trying re-activation`)
        const configuredUri: string = PreferencesUtil.getStorageUri()
        if (configuredUri.length > 0 && StorageService.normalizeFolderUri(configuredUri) !== StorageService.normalizeFolderUri(folderUri)) {
          try {
            if (canIUse('SystemCapability.FileManagement.AppFileService.FolderAuthorization')) {
              const basicPolicy: fileShare.PolicyInfo = {
                uri: configuredUri,
                operationMode: fileShare.OperationMode.READ_MODE | fileShare.OperationMode.WRITE_MODE
              }
              await fileShare.activatePermission([basicPolicy])
            }
            if (StorageService.probeExternalRoot(configuredUri)) {
              StorageService.externalPermissionHealthy = true
              hilog.info(DOMAIN, TAG, `[PICKER-DEBUG] Re-activated configured storage root permission`)
            }
          } catch (e) {
            hilog.warn(DOMAIN, TAG, `[PICKER-DEBUG] Failed to re-activate configured root: ${(e as Error).message}`)
          }
        }
      }

      return folderUri
    } catch (e) {
      const errMsg: string = (e as BusinessError).message
      hilog.error(DOMAIN, TAG, `pickStorageFolder failed: ${errMsg}`)
      throw new Error(ServiceMsg.format('ss_cannot_use_folder', [errMsg]))
    }
  }

  /**
   * Persist folder permission for long-term access
   */
  static async persistFolderPermission(folderUri: string): Promise<void> {
    try {
      if (!canIUse('SystemCapability.FileManagement.AppFileService.FolderAuthorization')) {
        hilog.warn(DOMAIN, TAG, 'persistFolderPermission: FolderAuthorization not supported')
        if (!StorageService.probeExternalRoot(folderUri)) {
          throw new StoragePermissionError(ServiceMsg.format('ss_parent_permission_denied'))
        }
        // FolderAuthorization unavailable is a device limitation, not an error.
        // Record no-persist mode and return normally.
        PreferencesUtil.setStorageNoPersist(true)
        hilog.info(DOMAIN, TAG, '[NO-PERSIST] persistFolderPermission: device does not support FolderAuthorization, recorded storageNoPersist=true')
        if (StorageService.normalizeFolderUri(PreferencesUtil.getStorageUri()) ===
          StorageService.normalizeFolderUri(folderUri)) StorageService.externalPermissionHealthy = true
        return
      }
      // Step 1: Persist only the modes that the Picker temporary grant covers.
      // The Picker grants READ_MODE + WRITE_MODE for folders.  persistPermission
      // requires that the requested modes be a subset of the temporary grant,
      // otherwise INVALID_MODE (2) is returned.  CREATE_MODE and DELETE_MODE
      // are not needed here — when the parent directory has WRITE_MODE, create
      // and delete are implicitly allowed per the OperationMode documentation.
      const basicPolicy: fileShare.PolicyInfo = {
        uri: folderUri,
        operationMode: fileShare.OperationMode.READ_MODE | fileShare.OperationMode.WRITE_MODE
      }
      let persistErrorMessage: string = ''
      try {
        await fileShare.persistPermission([basicPolicy])
        PreferencesUtil.setStorageNoPersist(false)
        hilog.info(DOMAIN, TAG, 'persistFolderPermission: basic READ+WRITE persisted')
      } catch (persistErr) {
        const err: BusinessError = persistErr as BusinessError
        persistErrorMessage = err.message
        hilog.warn(DOMAIN, TAG,
          `persistFolderPermission: basic persist failed (code=${err.code}): ${err.message}`)
      }
      if (persistErrorMessage.length > 0) {
        // Phone/tablet fallback: the URI may have been derived from a picked
        // FILE (the picker grant covers the file, not the parent folder), and
        // FILE_ACCESS_PERSIST is a restricted permission that may be absent
        // from the signing profile. Degrade to no-persist mode instead of
        // failing setup when the folder is usable in this session.
        if (!StorageService.probeExternalRoot(folderUri)) {
          throw new Error(ServiceMsg.format('ss_persist_permission_failed', [persistErrorMessage]))
        }
        PreferencesUtil.setStorageNoPersist(true)
        if (StorageService.normalizeFolderUri(PreferencesUtil.getStorageUri()) ===
          StorageService.normalizeFolderUri(folderUri)) StorageService.externalPermissionHealthy = true
        hilog.warn(DOMAIN, TAG,
          '[NO-PERSIST] persistFolderPermission: folder usable this session only; re-authorization needed after restart')
        return
      }

      // Step 2: Try to upgrade with CREATE+DELETE modes.  After the basic
      // persistence succeeds, the URI now has a persisted grant, which
      // satisfies persistPermission's prerequisite.  This is best-effort —
      // some devices/providers may reject the expanded modes.
      const fullPolicy: fileShare.PolicyInfo = {
        uri: folderUri,
        operationMode: fileShare.OperationMode.READ_MODE | fileShare.OperationMode.WRITE_MODE |
          fileShare.OperationMode.CREATE_MODE | fileShare.OperationMode.DELETE_MODE
      }
      try {
        await fileShare.persistPermission([fullPolicy])
        hilog.info(DOMAIN, TAG, 'persistFolderPermission: CREATE+DELETE upgrade succeeded')
      } catch (upgradeErr) {
        hilog.warn(DOMAIN, TAG,
          `persistFolderPermission: CREATE+DELETE upgrade failed (non-fatal): ${(upgradeErr as BusinessError).message}`)
      }

      if (!StorageService.probeExternalRoot(folderUri)) {
        throw new Error(ServiceMsg.format('ss_permission_saved_verify_failed'))
      }
      if (StorageService.normalizeFolderUri(PreferencesUtil.getStorageUri()) ===
        StorageService.normalizeFolderUri(folderUri)) StorageService.externalPermissionHealthy = true
      hilog.info(DOMAIN, TAG, 'persistFolderPermission: success')
    } catch (e) {
      StorageService.externalPermissionHealthy = false
      const message: string = (e as BusinessError).message
      hilog.error(DOMAIN, TAG, `persistFolderPermission failed: ${message}`)
      // Keep the specific "parent folder not accessible" error intact so callers
      // can distinguish it; wrap everything else with the generic persistence error.
      if (e instanceof StoragePermissionError) {
        throw e
      }
      throw new Error(ServiceMsg.format('ss_persist_permission_failed', [message]))
    }
  }

  /**
   * Activate persisted permission on app start
   */
  static async activatePersistedPermission(): Promise<boolean> {
    if (!StorageService.isExternalStorage()) {
      StorageService.externalPermissionHealthy = false
      return true
    }
      const folderUri: string = PreferencesUtil.getStorageUri()
      hilog.info(DOMAIN, TAG, `[PERM-DEBUG] activatePersistedPermission: folderUri='${folderUri.substring(0, 50)}...'`)
      if (folderUri.length === 0) {
        StorageService.externalPermissionHealthy = false
        hilog.error(DOMAIN, TAG, `[PERM-DEBUG] No storage URI configured`)
        throw new Error(ServiceMsg.format('ss_no_folder_configured'))
      }
      try {
        if (!canIUse('SystemCapability.FileManagement.AppFileService.FolderAuthorization')) {
          hilog.warn(DOMAIN, TAG, `[PERM-DEBUG] FolderAuthorization NOT supported, falling back to probeExternalRoot`)
          if (!StorageService.checkExternalStorageHealth()) {
            // In no-persist mode, permission loss after restart is expected.
            // Notify UI instead of throwing.
            if (PreferencesUtil.getStorageNoPersist()) {
              hilog.info(DOMAIN, TAG, '[NO-PERSIST] activatePersistedPermission: permission lost in no-persist mode, notifying UI')
              StorageService.externalPermissionHealthy = false
              AppStorage.setOrCreate('externalPermissionLost', true)
              return false
            }
            hilog.error(DOMAIN, TAG, `[PERM-DEBUG] probeExternalRoot FAILED for '${folderUri.substring(0, 40)}...'`)
            throw new Error(ServiceMsg.format('ss_permission_expired'))
          }
          hilog.info(DOMAIN, TAG, `[PERM-DEBUG] probeExternalRoot succeeded, permissionHealthy=${StorageService.externalPermissionHealthy}`)
          return true
        }
        // FolderAuthorization is supported but the grant could not be
        // persisted (no-persist mode, e.g. derived parent URI on phone/tablet):
        // permission loss after restart is expected. Notify the UI banner
        // instead of throwing at startup.
        if (PreferencesUtil.getStorageNoPersist()) {
          if (!StorageService.checkExternalStorageHealth()) {
            hilog.info(DOMAIN, TAG, '[NO-PERSIST] activatePersistedPermission: no-persist mode, notifying UI')
            StorageService.externalPermissionHealthy = false
            AppStorage.setOrCreate('externalPermissionLost', true)
            return false
          }
          return true
        }
        // Activate with READ+WRITE first — these are the modes that were
        // persisted.  activatePermission can only activate already-persisted
        // modes; requesting CREATE+DELETE here would fail if they were never
        // persisted.
        const basicPolicy: fileShare.PolicyInfo = {
          uri: folderUri,
          operationMode: fileShare.OperationMode.READ_MODE | fileShare.OperationMode.WRITE_MODE
        }
        await fileShare.activatePermission([basicPolicy])
        hilog.info(DOMAIN, TAG, `[PERM-DEBUG] activatePermission READ+WRITE succeeded`)
        // After activation the URI is temporarily accessible, which satisfies
        // persistPermission's prerequisite.  Try upgrading to include
        // CREATE+DELETE modes — this is best-effort.
        const fullPolicy: fileShare.PolicyInfo = {
          uri: folderUri,
          operationMode: fileShare.OperationMode.READ_MODE | fileShare.OperationMode.WRITE_MODE |
            fileShare.OperationMode.CREATE_MODE | fileShare.OperationMode.DELETE_MODE
        }
        try {
          await fileShare.persistPermission([fullPolicy])
          hilog.info(DOMAIN, TAG, `[PERM-DEBUG] persistPermission upgrade succeeded (added CREATE+DELETE modes)`)
        } catch (upgradeErr) {
          // Non-fatal: the old READ+WRITE persisted grant still works for
          // existing files; only new file creation may fail.  The health
          // probe below will catch this.
          hilog.warn(DOMAIN, TAG,
            `[PERM-DEBUG] persistPermission upgrade failed (non-fatal): ${(upgradeErr as BusinessError).message}`)
        }
        // Activate the upgraded modes if the persist succeeded
        try {
          await fileShare.activatePermission([fullPolicy])
          hilog.info(DOMAIN, TAG, `[PERM-DEBUG] activatePermission full modes succeeded`)
        } catch (activateErr) {
          hilog.warn(DOMAIN, TAG,
            `[PERM-DEBUG] activatePermission full modes failed (non-fatal): ${(activateErr as BusinessError).message}`)
        }
      if (!StorageService.checkExternalStorageHealth()) {
        hilog.error(DOMAIN, TAG, `[PERM-DEBUG] Health check FAILED after activatePermission`)
        throw new Error(ServiceMsg.format('ss_permission_active_verify_failed'))
      }
      hilog.info(DOMAIN, TAG, `[PERM-DEBUG] activatePersistedPermission SUCCESS, permissionHealthy=${StorageService.externalPermissionHealthy}`)
      return true
    } catch (e) {
      StorageService.externalPermissionHealthy = false
      const message: string = (e as BusinessError).message
      hilog.error(DOMAIN, TAG, `[PERM-DEBUG] activatePersistedPermission FAILED: ${message}`)
      throw new Error(message.length > 0 ? message : ServiceMsg.format('ss_permission_expired'))
    }
  }

  /**
   * Revoke persisted folder permission
   */
  static async revokePersistedPermission(): Promise<void> {
    StorageService.externalPermissionHealthy = false
    const folderUri: string = PreferencesUtil.getStorageUri()
    if (folderUri.length === 0) {
      return
    }
    try {
      if (!canIUse('SystemCapability.FileManagement.AppFileService.FolderAuthorization')) {
        return
      }
      const policyInfo: fileShare.PolicyInfo = {
        uri: folderUri,
        operationMode: fileShare.OperationMode.READ_MODE | fileShare.OperationMode.WRITE_MODE |
          fileShare.OperationMode.CREATE_MODE | fileShare.OperationMode.DELETE_MODE
      }
      const policies: fileShare.PolicyInfo[] = [policyInfo]
      await fileShare.revokePermission(policies)
      hilog.info(DOMAIN, TAG, 'revokePersistedPermission: success')
    } catch (e) {
      hilog.error(DOMAIN, TAG, `revokePersistedPermission failed: ${(e as BusinessError).message}`)
    }
  }

  // ---------- HEXID-based storage methods ----------

  /**
   * Generate an 8-character hex ID for a new attachment.
   * Checks DB for uniqueness.
   */
  static async generateHexId(): Promise<string> {
    let hexId: string = ''
    let attempts: number = 0
    while (attempts < 100) {
      attempts++
      // Generate 4 random bytes as 8 hex chars
      const bytes: number[] = []
      for (let i: number = 0; i < 4; i++) {
        bytes.push(Math.floor(Math.random() * 256))
      }
      hexId = ''
      for (let i: number = 0; i < bytes.length; i++) {
        const b: number = bytes[i]
        const hi: string = ((b >> 4) & 0x0F).toString(16)
        const lo: string = (b & 0x0F).toString(16)
        hexId += hi + lo
      }
      // Check uniqueness against DB
      const existing: Attachment | null = await DBHelper.queryAttachmentById(hexId)
      if (existing === null) {
        return hexId
      }
    }
    throw new Error('Unable to generate a unique attachment ID')
  }

  /**
   * Get the sandbox directory for storing files: context.filesDir/Storage
   */
  static getSandboxStorageDir(context: common.UIAbilityContext): string {
    return context.filesDir + '/' + STORAGE_DIR
  }

  /**
   * Ensure the Storage/HEXID directory exists in sandbox.
   * Returns the full sandbox path, or '' on failure.
   */
  static ensureHexDirSandbox(hexId: string, context: common.UIAbilityContext): string {
    const storageDir: string = StorageService.getSandboxStorageDir(context)
    try {
      if (!fs.accessSync(storageDir)) {
        fs.mkdirSync(storageDir)
      }
      const hexDir: string = storageDir + '/' + hexId
      if (!fs.accessSync(hexDir)) {
        fs.mkdirSync(hexDir)
      }
      return hexDir
    } catch (e) {
      hilog.error(DOMAIN, TAG, `ensureHexDirSandbox failed: ${(e as Error).message}`)
      return ''
    }
  }

  private static isValidHexId(hexId: string): boolean {
    return new RegExp('^[0-9a-fA-F]{8}$').test(hexId)
  }

  /**
   * Create an incoming attachment directory. External mode stages PDFs under
   * the selected local library instead of application-private storage.
   */
  static ensureHexDirForImport(hexId: string, context: common.UIAbilityContext): string {
    if (!StorageService.isValidHexId(hexId)) {
      hilog.error(DOMAIN, TAG, `[IMPORT-DEBUG] ensureHexDirForImport: invalid hexId ${hexId}`)
      return ''
    }
    if (!StorageService.isExternalStorage()) {
      return StorageService.ensureHexDirSandbox(hexId, context)
    }
    if (!StorageService.externalPermissionHealthy) {
      hilog.error(DOMAIN, TAG, `[IMPORT-DEBUG] ensureHexDirForImport: externalPermissionHealthy=false, cannot create dir for ${hexId}`)
      return ''
    }
    const rootUri: string = StorageService.normalizeFolderUri(PreferencesUtil.getStorageUri())
    if (rootUri.length === 0) return ''
    const hexDir: string = StorageService.uriToPath(rootUri) + '/' + INCOMING_DIR + '/' + hexId
    return StorageService.ensureDirectory(hexDir) ? hexDir : ''
  }

  /**
   * Transient network downloads must follow the configured storage policy.
   * External mode never places PDF bytes in the application sandbox.
   */
  static getTransientImportDirectory(context: common.UIAbilityContext): string {
    if (StorageService.isExternalStorage()) {
      if (!StorageService.externalPermissionHealthy) return ''
      const rootUri: string = StorageService.normalizeFolderUri(PreferencesUtil.getStorageUri())
      if (rootUri.length === 0) return ''
      const externalDir: string = StorageService.uriToPath(rootUri) + '/' + INCOMING_DIR + '/downloads'
      return StorageService.ensureDirectory(externalDir) ? externalDir : ''
    }
    const cacheDir: string = context.cacheDir + '/citeora-import'
    return StorageService.ensureDirectory(cacheDir) ? cacheDir : ''
  }

  /** Resolve a safe Storage/HEXID/file incoming path in either storage mode. */
  static resolveIncomingFilePath(relativePath: string, context: common.UIAbilityContext): string {
    const normalized: string = relativePath.replace(new RegExp('\\\\', 'g'), '/')
    const segments: Array<string> = normalized.split('/')
    if (segments.length !== 3 || segments[0] !== STORAGE_DIR ||
      !StorageService.isValidHexId(segments[1]) || segments[2].length === 0 ||
      segments[2] === '.' || segments[2] === '..') {
      return ''
    }
    if (StorageService.isExternalStorage()) {
      if (!StorageService.externalPermissionHealthy) return ''
      const rootUri: string = StorageService.normalizeFolderUri(PreferencesUtil.getStorageUri())
      if (rootUri.length > 0) {
        const externalPath: string = StorageService.uriToPath(rootUri) + '/' + INCOMING_DIR +
          '/' + segments[1] + '/' + segments[2]
        try {
          if (fs.accessSync(externalPath)) return externalPath
        } catch (_e) {
        }
      }
      // External mode never falls through to an old application-private PDF.
      return ''
    }
    const privatePath: string = context.filesDir + '/' + normalized
    try {
      if (fs.accessSync(privatePath)) return privatePath
    } catch (_e) {
    }
    return ''
  }

  /** Resolve old URI, absolute, sandbox-relative, and external-relative item paths. */
  static resolveLegacyFilePath(storedPath: string, context: common.UIAbilityContext): string {
    if (storedPath.length === 0) return ''
    const candidates: Array<string> = []
    const externalMode: boolean = StorageService.isExternalStorage()
    if (storedPath.indexOf('://') >= 0) {
      const uriPath: string = StorageService.uriToPath(storedPath)
      if (!externalMode || StorageService.isPathInsideConfiguredExternalRoot(uriPath)) {
        candidates.push(uriPath)
      }
    }
    const isAbsolute: boolean = storedPath.startsWith('/') ||
      (storedPath.length > 2 && storedPath.substring(1, 2) === ':')
    if (isAbsolute) {
      if (!externalMode || StorageService.isPathInsideConfiguredExternalRoot(storedPath)) {
        candidates.push(storedPath)
      }
    } else {
      if (!externalMode) candidates.push(context.filesDir + '/' + storedPath)
      if (externalMode && StorageService.externalPermissionHealthy) {
        const externalRoot: string = StorageService.uriToPath(
          StorageService.normalizeFolderUri(PreferencesUtil.getStorageUri()))
        if (externalRoot.length > 0) candidates.push(externalRoot + '/' + storedPath)
      }
    }
    for (let i: number = 0; i < candidates.length; i++) {
      try {
        if (fs.accessSync(candidates[i])) return candidates[i]
      } catch (_e) {
        // Try the next legacy representation.
      }
    }
    return ''
  }

  private static isPathInsideConfiguredExternalRoot(candidatePath: string): boolean {
    if (!StorageService.externalPermissionHealthy) return false
    const rootUri: string = StorageService.normalizeFolderUri(PreferencesUtil.getStorageUri())
    if (rootUri.length === 0) return false
    const rootPath: string = StorageService.uriToPath(rootUri).replace(new RegExp('\\\\', 'g'), '/')
    const normalizedCandidate: string = candidatePath.replace(new RegExp('\\\\', 'g'), '/')
    return normalizedCandidate === rootPath || normalizedCandidate.startsWith(rootPath + '/')
  }

  /** Discard a completed but unused incoming PDF without touching other files. */
  static discardIncomingFile(relativePath: string, context: common.UIAbilityContext): boolean {
    const fullPath: string = StorageService.resolveIncomingFilePath(relativePath, context)
    if (fullPath.length === 0) return true
    try {
      fs.unlinkSync(fullPath)
      const parentEnd: number = fullPath.lastIndexOf('/')
      if (parentEnd > 0) {
        const parent: string = fullPath.substring(0, parentEnd)
        if (fs.accessSync(parent) && fs.listFileSync(parent).length === 0) fs.rmdirSync(parent)
      }
      return !fs.accessSync(fullPath)
    } catch (e) {
      hilog.warn(DOMAIN, TAG, `discardIncomingFile failed: ${(e as Error).message}`)
      return false
    }
  }

  private static normalizeFolderUri(folderUri: string): string {
    let normalized: string = folderUri
    while (normalized.endsWith('/')) {
      normalized = normalized.substring(0, normalized.length - 1)
    }
    return normalized
  }

  static parentFolderUri(uri: string): string {
    if (uri.startsWith('file://')) {
      try {
        return new fileUri.FileUri(uri).getFullDirectoryUri()
      } catch (e) {
        hilog.warn(DOMAIN, TAG, `parentFolderUri: getFullDirectoryUri failed: ${(e as Error).message}`)
      }
    }
    let path: string = uri
    try {
      if (path.startsWith('file://')) {
        path = new fileUri.FileUri(path).path
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, `parentFolderUri: FileUri parse failed: ${(e as Error).message}`)
    }
    const lastSlash: number = path.lastIndexOf('/')
    if (lastSlash <= 0) return ''
    const parentPath: string = path.substring(0, lastSlash)
    if (uri.startsWith('file://')) {
      const schemeEnd: number = uri.indexOf('/', 7)
      if (schemeEnd > 0) {
        const authority: string = uri.substring(7, schemeEnd)
        return 'file://' + authority + parentPath
      }
    }
    return parentPath
  }

  private static getActiveRootPath(context: common.UIAbilityContext): string {
    if (StorageService.isExternalStorage()) {
      if (!StorageService.externalPermissionHealthy) return ''
      const folderUri: string = StorageService.normalizeFolderUri(PreferencesUtil.getStorageUri())
      if (folderUri.length > 0) {
        return StorageService.uriToPath(folderUri)
      }
      return ''
    }
    return context.filesDir
  }

  private static ensureDirectory(directoryPath: string): boolean {
    try {
      if (!fs.accessSync(directoryPath)) {
        fs.mkdirSync(directoryPath, true)
      }
      return fs.accessSync(directoryPath)
    } catch (e) {
      hilog.error(DOMAIN, TAG, `ensureDirectory failed for ${directoryPath}: ${(e as Error).message}`)
      return false
    }
  }

  private static sanitizeDirectoryName(name: string): string {
    let safeName: string = name.trim().replace(/[\\\/:*?"<>|]/g, '_')
    while (safeName.endsWith('.') || safeName.endsWith(' ')) {
      safeName = safeName.substring(0, safeName.length - 1)
    }
    return safeName.length > 0 ? safeName : '未命名分类'
  }

  /** Build a readable, filesystem-safe PDF name from the literature title. */
  static buildPdfFileName(title: string): string {
    let safeName: string = StorageService.sanitizeDirectoryName(title).replace(/\s+/g, ' ').trim()
    if (safeName === '未命名分类') {
      safeName = '未命名文献'
    }
    if (safeName.toLowerCase().endsWith('.pdf')) {
      safeName = safeName.substring(0, safeName.length - 4).trim()
    }
    if (safeName.length > 120) {
      safeName = safeName.substring(0, 120).trim()
    }
    return safeName + '.pdf'
  }

  private static collectionSegmentBase(collection: Collection): string {
    let safeName: string = StorageService.sanitizeDirectoryName(collection.name)
    if (collection.parentId === 0 && (safeName === STORAGE_DIR || safeName === COLLECTIONS_DIR ||
      safeName === INCOMING_DIR || safeName === TRASH_DIR || safeName === '未分类')) {
      safeName += ' [' + collection.id.toString() + ']'
    }
    return safeName
  }

  /** Build all collection paths in O(collections + total hierarchy depth). */
  private static buildCollectionPathIndex(collections: Array<Collection>): Map<number, string> {
    const collectionById: Map<number, Collection> = new Map<number, Collection>()
    const siblingNameCounts: Map<string, number> = new Map<string, number>()
    for (let i: number = 0; i < collections.length; i++) {
      const collection: Collection = collections[i]
      collectionById.set(collection.id, collection)
      const segment: string = StorageService.collectionSegmentBase(collection)
      const siblingKey: string = collection.parentId.toString() + ':' + segment.length.toString() + ':' + segment
      const count: number | undefined = siblingNameCounts.get(siblingKey)
      siblingNameCounts.set(siblingKey, count === undefined ? 1 : count + 1)
    }

    const paths: Map<number, string> = new Map<number, string>()
    for (let i: number = 0; i < collections.length; i++) {
      const startingCollection: Collection = collections[i]
      if (paths.has(startingCollection.id)) continue
      const chain: Array<Collection> = []
      const visited: Set<number> = new Set<number>()
      let current: Collection | undefined = startingCollection
      let parentPath: string = ''
      while (current !== undefined && current.id > 0 && !visited.has(current.id)) {
        const cachedPath: string | undefined = paths.get(current.id)
        if (cachedPath !== undefined) {
          parentPath = cachedPath
          break
        }
        visited.add(current.id)
        chain.push(current)
        current = current.parentId > 0 ? collectionById.get(current.parentId) : undefined
      }
      for (let chainIndex: number = chain.length - 1; chainIndex >= 0; chainIndex--) {
        const collection: Collection = chain[chainIndex]
        let segment: string = StorageService.collectionSegmentBase(collection)
        const siblingKey: string = collection.parentId.toString() + ':' + segment.length.toString() + ':' + segment
        const duplicateCount: number | undefined = siblingNameCounts.get(siblingKey)
        if (duplicateCount !== undefined && duplicateCount > 1) {
          segment += ' [' + collection.id.toString() + ']'
        }
        parentPath = parentPath.length > 0 ? parentPath + '/' + segment : segment
        paths.set(collection.id, parentPath)
      }
    }
    return paths
  }

  private static getCollectionRelativePath(collectionId: number, collections: Array<Collection>): string {
    const relativePath: string | undefined =
      StorageService.buildCollectionPathIndex(collections).get(collectionId)
    return relativePath === undefined ? '' : relativePath
  }

  /** Relative primary category path shared by the local projection and cloud
   * projection. Keeping one implementation prevents name/collision drift. */
  static getPrimaryCollectionRelativePath(
    collectionIds: Array<number>,
    collections: Array<Collection>,
    unsortedName: string
  ): string {
    if (collectionIds.length === 0) return unsortedName
    const relativePath: string = StorageService.getCollectionRelativePath(
      collectionIds[0], collections)
    return relativePath.length > 0 ? relativePath : unsortedName
  }

  private static getCollectionRelativeDir(collectionId: number, collections: Array<Collection>): string {
    const relativePath: string = StorageService.getCollectionRelativePath(collectionId, collections)
    return COLLECTIONS_DIR + (relativePath.length > 0 ? '/' + relativePath : '')
  }

  private static getItemFolderName(item: LiteratureItem, attachment: Attachment | null): string {
    if (attachment !== null && attachment.id.length > 0) {
      return attachment.id
    }
    return 'item-' + item.id.toString().padStart(8, '0')
  }

  private static isSafeManagedRelativePath(relativePath: string): boolean {
    if (relativePath.length === 0 || relativePath.startsWith('/') || relativePath.startsWith('\\')) {
      return false
    }
    const segments: Array<string> = relativePath.replace(/\\/g, '/').split('/')
    for (let i: number = 0; i < segments.length; i++) {
      if (segments[i].length === 0 || segments[i] === '.' || segments[i] === '..') {
        return false
      }
    }
    return true
  }

  /** Remove only item directories recorded as app-managed, then prune empty category directories. */
  private static cleanupManagedExternalView(
    rootUri: string,
    itemDirs: Array<string>,
    collectionDirs: Array<string>
  ): boolean {
    if (rootUri.length === 0) {
      return true
    }
    const rootPath: string = StorageService.uriToPath(StorageService.normalizeFolderUri(rootUri))
    let success: boolean = true
    for (let i: number = 0; i < itemDirs.length; i++) {
      if (!StorageService.isSafeManagedRelativePath(itemDirs[i])) {
        continue
      }
      // The path index alone is not sufficient authority for recursive
      // deletion: users may move or replace folders outside the app. Require
      // the per-item metadata marker written by Citeora before deleting.
      if (StorageService.readManagedDirectoryItemId(rootPath, itemDirs[i]) <= 0) {
        success = false
        continue
      }
      if (!StorageService.removeDirectoryTree(rootPath + '/' + itemDirs[i])) {
        success = false
      }
    }

    const orderedCollectionDirs: Array<string> = collectionDirs.slice()
    orderedCollectionDirs.sort((a: string, b: string): number => b.length - a.length)
    for (let i: number = 0; i < orderedCollectionDirs.length; i++) {
      const relativePath: string = orderedCollectionDirs[i]
      if (!StorageService.isSafeManagedRelativePath(relativePath)) {
        continue
      }
      const directoryPath: string = rootPath + '/' + relativePath
      try {
        if (fs.accessSync(directoryPath)) {
          // Never recursively delete a category directory: user-owned files may
          // coexist there. Remove it only when all managed item folders are gone.
          fs.rmdirSync(directoryPath)
        }
      } catch (_e) {
        // Keep non-empty directories and any user content intact.
      }
    }
    return success
  }

  private static async copyPdfIfChanged(sourcePath: string, targetPath: string): Promise<boolean> {
    let temporaryPath: string = ''
    let backupPath: string = ''
    try {
      if (sourcePath === targetPath) {
        return true
      }
      if (fs.accessSync(targetPath)) {
        if (await StorageService.filesMatchBySha256(sourcePath, targetPath)) {
          return true
        }
      }
      temporaryPath = StorageService.uniqueMigrationPath(targetPath, '.citeora-publish-')
      hilog.info(DOMAIN, TAG, `[SYNC-DEBUG] copyPdfIfChanged: copying ${sourcePath.substring(sourcePath.length - 40)} -> ${temporaryPath.substring(temporaryPath.length - 60)}`)
      await fs.copyFile(sourcePath, temporaryPath)
      if (!await StorageService.filesMatchBySha256(sourcePath, temporaryPath)) {
        throw new Error(ServiceMsg.format('ss_temp_pdf_sha_mismatch'))
      }
      if (fs.accessSync(targetPath)) {
        backupPath = StorageService.uniqueMigrationPath(targetPath, '.citeora-replaced-')
        fs.moveFileSync(targetPath, backupPath)
      }
      try {
        fs.moveFileSync(temporaryPath, targetPath)
        temporaryPath = ''
      } catch (moveErr) {
        // moveFileSync may fail with Permission denied on some external
        // storage providers even when copyFile succeeds.  Fall back to
        // copy + unlink.
        hilog.warn(DOMAIN, TAG,
          `copyPdfIfChanged: moveFileSync failed (${(moveErr as Error).message}), trying copyFile fallback`)
        try {
          fs.copyFileSync(temporaryPath, targetPath)
          StorageService.removeFileIfExists(temporaryPath)
          temporaryPath = ''
        } catch (copyErr) {
          if (backupPath.length > 0 && fs.accessSync(backupPath)) {
            try {
              fs.copyFileSync(backupPath, targetPath)
            } catch (_restoreCopyErr) {
              // Best-effort restore; the backup may also be unmovable.
            }
            backupPath = ''
          }
          throw new Error(ServiceMsg.format('ss_publish_pdf_failed', [(moveErr as Error).message]))
        }
      }
      if (!await StorageService.filesMatchBySha256(sourcePath, targetPath)) {
        throw new Error(ServiceMsg.format('ss_target_pdf_sha_mismatch'))
      }
      if (backupPath.length > 0 && !StorageService.removeFileIfExists(backupPath)) {
        hilog.warn(DOMAIN, TAG, `Could not remove replaced PDF backup ${backupPath}`)
      }
      backupPath = ''
      return true
    } catch (e) {
      StorageService.removeFileIfExists(temporaryPath)
      if (backupPath.length > 0) {
        StorageService.removeFileIfExists(targetPath)
        try {
          if (fs.accessSync(backupPath)) fs.moveFileSync(backupPath, targetPath)
        } catch (restoreError) {
          hilog.error(DOMAIN, TAG,
            `copyPdfIfChanged restore failed: ${(restoreError as Error).message}`)
        }
      }
      hilog.error(DOMAIN, TAG, `copyPdfIfChanged failed: ${(e as Error).message}`)
      return false
    }
  }

  /** Compare large files without putting their contents on the ArkTS heap. */
  static async filesMatchBySha256(firstPath: string, secondPath: string): Promise<boolean> {
    try {
      const firstStat: fs.Stat = fs.statSync(firstPath)
      const secondStat: fs.Stat = fs.statSync(secondPath)
      if (firstStat.size <= 0 || firstStat.size !== secondStat.size) return false
      const firstHash: string = await StorageService.sha256File(firstPath)
      const secondHash: string = await StorageService.sha256File(secondPath)
      return firstHash === secondHash
    } catch (e) {
      hilog.warn(DOMAIN, TAG, `SHA-256 comparison failed: ${(e as Error).message}`)
      return false
    }
  }

  static async sha256File(path: string): Promise<string> {
    let file: fs.File | null = null
    try {
      const stat: fs.Stat = fs.statSync(path)
      const cached: FileHashCacheEntry | undefined = StorageService.fileHashCache.get(path)
      if (cached !== undefined && cached.size === stat.size &&
        cached.modifiedTime === stat.mtime.toString() && cached.changedTime === stat.ctime.toString()) {
        return cached.sha256
      }
      const hasher: AsyncHasher = Sha256Compat.createHasher()
      file = fs.openSync(path, fs.OpenMode.READ_ONLY)
      const buffer: ArrayBuffer = new ArrayBuffer(1024 * 1024)
      while (true) {
        const readCount: number = fs.readSync(file.fd, buffer)
        if (readCount <= 0) break
        await hasher.update(new Uint8Array(buffer, 0, readCount))
        await StorageService.yieldToUi()
      }
      const value: string = await hasher.digestHex()
      // Bound the in-memory index. The cache is only an optimization: clearing
      // it simply causes the next comparison to hash the file again.
      if (StorageService.fileHashCache.size >= 8192) {
        StorageService.fileHashCache.clear()
      }
      const entry: FileHashCacheEntry = new FileHashCacheEntry()
      entry.size = stat.size
      entry.modifiedTime = stat.mtime.toString()
      entry.changedTime = stat.ctime.toString()
      entry.sha256 = value
      StorageService.fileHashCache.set(path, entry)
      return value
    } catch (e) {
      throw new Error(ServiceMsg.format('ss_sha_compute_failed', [(e as Error).message]))
    } finally {
      if (file !== null) {
        try {
          fs.closeSync(file.fd)
        } catch (_e) {
        }
      }
    }
  }

  private static getManagedItemDirectories(rootUri: string, itemId: number = -1): Array<string> {
    const indexed: Array<string> = DBHelper.queryExternalManagedPathsSync(rootUri, 'item', itemId)
    if (indexed.length > 0) return indexed
    if (itemId > 0) {
      // Older index rows may not contain item_id. Recover them from the
      // metadata marker instead of making an otherwise valid PDF unreachable.
      const allIndexed: Array<string> = DBHelper.queryExternalManagedPathsSync(rootUri, 'item')
      const rootPath: string = StorageService.uriToPath(rootUri)
      const recovered: Array<string> = []
      for (let i: number = 0; i < allIndexed.length; i++) {
        if (StorageService.managedDirectoryBelongsToItem(rootPath, allIndexed[i], itemId)) {
          recovered.push(allIndexed[i])
        }
      }
      if (recovered.length > 0) return recovered
    }
    if (PreferencesUtil.getExternalViewRoot() !== rootUri) return []
    const legacy: Array<string> = PreferencesUtil.getExternalItemDirs()
    if (itemId < 0) return legacy
    const rootPath: string = StorageService.uriToPath(rootUri)
    const filtered: Array<string> = []
    for (let i: number = 0; i < legacy.length; i++) {
      if (StorageService.managedDirectoryBelongsToItem(rootPath, legacy[i], itemId)) {
        filtered.push(legacy[i])
      }
    }
    return filtered
  }

  private static getManagedCollectionDirectories(rootUri: string): Array<string> {
    const indexed: Array<string> = DBHelper.queryExternalManagedPathsSync(rootUri, 'collection')
    if (indexed.length > 0) return indexed
    return PreferencesUtil.getExternalViewRoot() === rootUri ?
      PreferencesUtil.getExternalCollectionDirs() : []
  }

  private static findManagedExternalAttachmentPath(attachment: Attachment): string {
    const rootUri: string = StorageService.normalizeFolderUri(PreferencesUtil.getStorageUri())
    if (rootUri.length === 0 || PreferencesUtil.getExternalViewRoot() !== rootUri) {
      return ''
    }
    const itemDirs: Array<string> = StorageService.getManagedItemDirectories(rootUri, attachment.itemId)
    return StorageService.findManagedAttachmentPathInDirectories(
      attachment, StorageService.uriToPath(rootUri), itemDirs)
  }

  private static findManagedAttachmentPathInDirectories(
    attachment: Attachment,
    rootPath: string,
    itemDirs: Array<string>
  ): string {
    const expectedSuffix: string = '/' + attachment.id
    for (let i: number = 0; i < itemDirs.length; i++) {
      const relativePath: string = itemDirs[i]
      if (!StorageService.isSafeManagedRelativePath(relativePath)) {
        continue
      }
      const matchesLegacyFolder: boolean = relativePath === attachment.id || relativePath.endsWith(expectedSuffix)
      if (!matchesLegacyFolder &&
        !StorageService.managedDirectoryBelongsToItem(rootPath, relativePath, attachment.itemId)) {
        continue
      }
      const candidate: string = rootPath + '/' + relativePath + '/' + attachment.fileName
      try {
        if (fs.accessSync(candidate)) {
          return candidate
        }
      } catch (_e) {
        // Continue through the remaining category copies.
      }
    }
    return ''
  }

  private static managedDirectoryBelongsToItem(
    rootPath: string,
    relativePath: string,
    itemId: number
  ): boolean {
    if (itemId <= 0) return false
    try {
      const metadataPath: string = rootPath + '/' + relativePath + '/' + METADATA_FILE
      if (!fs.accessSync(metadataPath)) return false
      const metadata: ItemMetadataFile = JSON.parse(fs.readTextSync(metadataPath)) as ItemMetadataFile
      return metadata.item !== null && metadata.item.id === itemId
    } catch (_e) {
      return false
    }
  }

  private static readManagedDirectoryItemId(rootPath: string, relativePath: string): number {
    try {
      const metadataPath: string = rootPath + '/' + relativePath + '/' + METADATA_FILE
      if (!fs.accessSync(metadataPath)) return 0
      const metadata: ItemMetadataFile = JSON.parse(fs.readTextSync(metadataPath)) as ItemMetadataFile
      return metadata.item !== null ? metadata.item.id : 0
    } catch (_e) {
      return 0
    }
  }

  private static externalWrapperCollidesWithManagedItem(
    folderUri: string,
    wrapperName: string,
    attachment: Attachment
  ): boolean {
    const normalizedRoot: string = StorageService.normalizeFolderUri(folderUri)
    if (normalizedRoot.length === 0 || PreferencesUtil.getExternalViewRoot() !== normalizedRoot) return false
    const relativeDir: string = wrapperName + '/' + attachment.id
    const managedItemDirs: Array<string> = StorageService.getManagedItemDirectories(
      normalizedRoot, attachment.itemId)
    return managedItemDirs.indexOf(relativeDir) >= 0 &&
      StorageService.managedDirectoryBelongsToItem(
        StorageService.uriToPath(normalizedRoot), relativeDir, attachment.itemId)
  }

  /** Delete one PDF from every verified managed category mirror. */
  private static deleteManagedExternalAttachmentCopies(attachment: Attachment): boolean {
    const rootUri: string = StorageService.normalizeFolderUri(PreferencesUtil.getStorageUri())
    if (rootUri.length === 0 || PreferencesUtil.getExternalViewRoot() !== rootUri) {
      return true
    }
    const itemDirs: Array<string> = StorageService.getManagedItemDirectories(rootUri, attachment.itemId)
    const expectedSuffix: string = '/' + attachment.id
    const rootPath: string = StorageService.uriToPath(rootUri)
    let success: boolean = true
    for (let i: number = 0; i < itemDirs.length; i++) {
      const relativePath: string = itemDirs[i]
      if (!StorageService.isSafeManagedRelativePath(relativePath)) {
        continue
      }
      const matchesLegacyFolder: boolean = relativePath === attachment.id || relativePath.endsWith(expectedSuffix)
      if (!matchesLegacyFolder &&
        !StorageService.managedDirectoryBelongsToItem(rootPath, relativePath, attachment.itemId)) {
        continue
      }
      const candidate: string = rootPath + '/' + relativePath + '/' + attachment.fileName
      try {
        if (fs.accessSync(candidate)) {
          fs.unlinkSync(candidate)
        }
        if (fs.accessSync(candidate)) {
          success = false
        }
      } catch (e) {
        success = false
        hilog.warn(DOMAIN, TAG, `Failed to delete managed attachment ${candidate}: ${(e as Error).message}`)
      }
    }
    return success
  }

  /** Delete only recorded item directories whose metadata confirms ownership. */
  private static deleteManagedExternalItemDirectories(itemId: number): boolean {
    const rootUri: string = StorageService.normalizeFolderUri(PreferencesUtil.getStorageUri())
    if (rootUri.length === 0 || PreferencesUtil.getExternalViewRoot() !== rootUri) {
      return true
    }
    const itemDirs: Array<string> = StorageService.getManagedItemDirectories(rootUri, itemId)
    const rootPath: string = StorageService.uriToPath(rootUri)
    let success: boolean = true
    for (let i: number = 0; i < itemDirs.length; i++) {
      const relativePath: string = itemDirs[i]
      if (!StorageService.isSafeManagedRelativePath(relativePath) ||
        !StorageService.managedDirectoryBelongsToItem(rootPath, relativePath, itemId)) {
        continue
      }
      if (!StorageService.removeDirectoryTree(rootPath + '/' + relativePath)) {
        success = false
      }
    }
    return success
  }

  private static writeMetadataFile(
    directoryPath: string,
    item: LiteratureItem,
    attachment: Attachment | null,
    attachments: Array<Attachment>,
    linkedCollections: Array<Collection>,
    tags: Array<Tag>,
    notes: Array<Note>
  ): boolean {
    if (!StorageService.ensureDirectory(directoryPath)) {
      return false
    }
    const metadata: ItemMetadataFile = new ItemMetadataFile()
    metadata.itemKey = StorageService.getItemFolderName(item, attachment)
    metadata.item = item
    metadata.attachment = attachment
    metadata.attachments = attachments
    metadata.collections = linkedCollections
    metadata.tags = tags
    metadata.notes = notes
    metadata.generatedAt = Date.now()
    const metadataPath: string = directoryPath + '/' + METADATA_FILE
    try {
      if (fs.accessSync(metadataPath)) {
        fs.unlinkSync(metadataPath)
      }
      const file: fs.File = fs.openSync(metadataPath, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE)
      fs.writeSync(file.fd, JSON.stringify(metadata, null, 2))
      fs.closeSync(file)
      return true
    } catch (e) {
      hilog.error(DOMAIN, TAG, `writeMetadataFile failed for ${metadataPath}: ${(e as Error).message}`)
      return false
    }
  }

  /**
   * Rebuild the literature tree and refresh every metadata.json.
   * Sandbox mode keeps the private Storage/Collections layout. In external
   * mode, the user-selected folder contains category directories directly.
   * One category directory is the authoritative PDF location; additional
   * categories contain metadata.json references only, avoiding N full copies
   * of a large attachment.
   */
  static async syncLibraryStructure(context: common.UIAbilityContext): Promise<boolean> {
    if (StorageService.librarySyncPromise !== null) {
      StorageService.librarySyncRequested = true
      return await StorageService.librarySyncPromise
    }
    StorageService.librarySyncPromise = StorageService.runLibrarySyncLoop(context)
    try {
      return await StorageService.librarySyncPromise
    } finally {
      StorageService.librarySyncPromise = null
    }
  }

  private static async runLibrarySyncLoop(context: common.UIAbilityContext): Promise<boolean> {
    let success: boolean = true
    do {
      StorageService.librarySyncRequested = false
      success = await StorageService.syncLibraryStructureOnce(context)
    } while (StorageService.librarySyncRequested)
    return success
  }

  private static async syncLibraryStructureOnce(context: common.UIAbilityContext): Promise<boolean> {
    const isExternal: boolean = StorageService.isExternalStorage()
    const rootUri: string = isExternal ?
      StorageService.normalizeFolderUri(PreferencesUtil.getStorageUri()) : ''
    const rootPath: string = StorageService.getActiveRootPath(context)
    try {
      hilog.info(DOMAIN, TAG, `[SYNC-DEBUG] syncLibraryStructureOnce: isExternal=${isExternal}, rootUri='${rootUri.substring(0, 40)}...', rootPath='${rootPath.substring(0, 40)}...', permissionHealthy=${StorageService.externalPermissionHealthy}`)
      if (isExternal && (rootUri.length === 0 || rootPath.length === 0 ||
        !StorageService.externalPermissionHealthy)) {
        hilog.error(DOMAIN, TAG, `[SYNC-DEBUG] Early return FALSE: rootUri empty=${rootUri.length === 0}, rootPath empty=${rootPath.length === 0}, permissionHealthy=${StorageService.externalPermissionHealthy}`)
        return false
      }

      const collections: Array<Collection> = await DBHelper.queryAllCollections()
      const collectionById: Map<number, Collection> = new Map<number, Collection>()
      const externalCollectionPathById: Map<number, string> =
        StorageService.buildCollectionPathIndex(collections)
      const sandboxCollectionPathById: Map<number, string> = new Map<number, string>()
      for (let i: number = 0; i < collections.length; i++) {
        collectionById.set(collections[i].id, collections[i])
      }
      const oldManagedItemDirs: Array<string> = isExternal ?
        StorageService.getManagedItemDirectories(rootUri) : []
      const oldManagedCollectionDirs: Array<string> = isExternal ?
        StorageService.getManagedCollectionDirectories(rootUri) : []

      if (!isExternal) {
        const collectionsRoot: string = rootPath + '/' + INTERNAL_LIBRARY_DIR
        StorageService.removeDirectoryTree(collectionsRoot)
        if (!StorageService.ensureDirectory(collectionsRoot)) {
          return false
        }
      }

      const managedCollectionDirs: Array<string> = []
      const managedCollectionDirSet: Set<string> = new Set<string>()
      const managedItemDirs: Array<string> = []
      const managedItemDirSet: Set<string> = new Set<string>()
      const itemIdByManagedDir: Map<string, number> = new Map<string, number>()
      const publishedDirsByItemId: Map<number, Array<string>> = new Map<number, Array<string>>()
      const publishedAttachmentIds: Set<string> = new Set<string>()
      const recoverableTrashAttachmentIds: Set<string> = new Set<string>()
      let recoverableErrors: boolean = false
      let transientCleanupSucceeded: boolean = true
      let processedItemCount: number = 0
      let processedTrashCount: number = 0
      for (let i: number = 0; i < collections.length; i++) {
        const indexedExternalPath: string | undefined = externalCollectionPathById.get(collections[i].id)
        const externalCollectionPath: string = indexedExternalPath === undefined ? '' : indexedExternalPath
        const sandboxCollectionPath: string = INTERNAL_LIBRARY_DIR +
          (externalCollectionPath.length > 0 ? '/' + externalCollectionPath : '')
        sandboxCollectionPathById.set(collections[i].id, sandboxCollectionPath)
        const relativeCollectionDir: string = isExternal ? externalCollectionPath : sandboxCollectionPath
        const collectionDir: string = rootPath + '/' + relativeCollectionDir
        if (!StorageService.ensureDirectory(collectionDir)) {
          return false
        }
        if (isExternal) {
          managedCollectionDirs.push(relativeCollectionDir)
          managedCollectionDirSet.add(relativeCollectionDir)
        }
        if ((i + 1) % 50 === 0) {
          await StorageService.yieldToUi()
        }
      }

      const unfiledRelativeDir: string = isExternal ? '未分类' : INTERNAL_LIBRARY_DIR + '/未分类'
      const unfiledRoot: string = rootPath + '/' + unfiledRelativeDir
      const itemPageSize: number = 200
      let beforeDateAdded: number = 0
      let beforeItemId: number = 0
      let itemPage: Array<LiteratureItem> =
        await DBHelper.queryLiteratureItemsKeysetPage(beforeDateAdded, beforeItemId, itemPageSize)
      while (itemPage.length > 0) {
        const pageItemIds: Array<number> = []
        for (let pageIndex: number = 0; pageIndex < itemPage.length; pageIndex++) {
          pageItemIds.push(itemPage[pageIndex].id)
        }
        // Fetch all relations for this page in four bounded queries. This
        // replaces the former four-query-per-item N+1 pattern on large stores.
        const attachmentsByItem: Map<number, Array<Attachment>> =
          await DBHelper.queryAttachmentsByItemIds(pageItemIds)
        const collectionIdsByItem: Map<number, Array<number>> =
          await DBHelper.queryCollectionIdsByArticleIds(pageItemIds)
        const tagsByItem: Map<number, Array<Tag>> = await DBHelper.queryTagsByArticleIds(pageItemIds)
        const notesByItem: Map<number, Array<Note>> = await DBHelper.queryNotesByArticleIds(pageItemIds)
        for (let i: number = 0; i < itemPage.length; i++) {
        const item: LiteratureItem = itemPage[i]
        processedItemCount++
        let attachments: Array<Attachment> | undefined = attachmentsByItem.get(item.id)
        if (attachments === undefined) attachments = []
        let attachment: Attachment | null = null
        for (let j: number = 0; j < attachments.length; j++) {
          if (attachments[j].isPrimary) {
            attachment = attachments[j]
            break
          }
        }
        if (attachment === null && attachments.length > 0) attachment = attachments[0]
        let collectionIds: Array<number> | undefined = collectionIdsByItem.get(item.id)
        if (collectionIds === undefined) collectionIds = []
        let tags: Array<Tag> | undefined = tagsByItem.get(item.id)
        if (tags === undefined) tags = []
        let notes: Array<Note> | undefined = notesByItem.get(item.id)
        if (notes === undefined) notes = []
        const linkedCollections: Array<Collection> = []
        for (let j: number = 0; j < collectionIds.length; j++) {
          const linked: Collection | undefined = collectionById.get(collectionIds[j])
          if (linked !== undefined) {
            linkedCollections.push(linked)
          }
        }

        const itemFolderName: string = StorageService.getItemFolderName(item, attachment)
        const canonicalRoot: string = isExternal ? context.filesDir : rootPath
        const canonicalDir: string = canonicalRoot + '/' + STORAGE_DIR + '/' + itemFolderName
        const sourcePdfPaths: Array<string> = []
        let itemSourcesAvailable: boolean = true
        for (let j: number = 0; j < attachments.length; j++) {
          const sourcePath: string = StorageService.resolveAttachmentPath(attachments[j], context)
          if (sourcePath.length === 0) {
            hilog.warn(DOMAIN, TAG,
              `syncLibraryStructure: missing source PDF for attachment ${attachments[j].id} ` +
              `(relativePath=${attachments[j].relativePath}, fileName=${attachments[j].fileName})`)
            recoverableErrors = true
            itemSourcesAvailable = false
            break
          }
          try {
            const sourceSize: number = fs.statSync(sourcePath).size
            if (sourceSize <= 0) {
              recoverableErrors = true
              itemSourcesAvailable = false
              break
            }
            if (attachments[j].fileSize !== sourceSize) {
              attachments[j].fileSize = sourceSize
              await DBHelper.updateAttachmentFileSize(attachments[j].id, sourceSize)
            }
          } catch (e) {
            hilog.warn(DOMAIN, TAG,
              `syncLibraryStructure: unreadable source ${attachments[j].id}: ${(e as Error).message}`)
            recoverableErrors = true
            itemSourcesAvailable = false
            break
          }
          sourcePdfPaths.push(sourcePath)
        }
        if (!itemSourcesAvailable) {
          if (processedItemCount % 20 === 0) {
            await StorageService.yieldToUi()
          }
          continue
        }
        if (!StorageService.writeMetadataFile(
          canonicalDir, item, attachment, attachments, linkedCollections, tags, notes)) {
          return false
        }
        const canonicalMetadataPath: string = canonicalDir + '/' + METADATA_FILE

        const targetCollectionDirs: Array<string> = []
        const targetRelativeDirs: Array<string> = []
        if (linkedCollections.length === 0) {
          targetCollectionDirs.push(unfiledRoot)
          targetRelativeDirs.push(unfiledRelativeDir)
          if (isExternal && !managedCollectionDirSet.has(unfiledRelativeDir)) {
            managedCollectionDirs.push(unfiledRelativeDir)
            managedCollectionDirSet.add(unfiledRelativeDir)
          }
        } else {
          // One physical location per item, matching OneDrive-style MOVE
          // semantics. All category memberships remain in metadata/the DB;
          // the first stable collection id is the primary filesystem path.
          let relativeCollectionDir: string | undefined = isExternal ?
            externalCollectionPathById.get(linkedCollections[0].id) :
            sandboxCollectionPathById.get(linkedCollections[0].id)
          if (relativeCollectionDir === undefined) relativeCollectionDir = unfiledRelativeDir
          targetCollectionDirs.push(rootPath + '/' + relativeCollectionDir)
          targetRelativeDirs.push(relativeCollectionDir)
        }

        let authoritativeMirrorDir: string = ''
        for (let j: number = 0; j < targetCollectionDirs.length; j++) {
          const mirrorDir: string = targetCollectionDirs[j] + '/' + itemFolderName
          if (!StorageService.ensureDirectory(mirrorDir)) {
            return false
          }
          if (!isExternal || authoritativeMirrorDir.length === 0) {
            for (let k: number = 0; k < attachments.length; k++) {
              if (sourcePdfPaths[k].length === 0) continue
              if (!await StorageService.copyPdfIfChanged(
                sourcePdfPaths[k], mirrorDir + '/' + attachments[k].fileName)) {
                return false
              }
            }
            if (isExternal) authoritativeMirrorDir = mirrorDir
          } else if (mirrorDir !== authoritativeMirrorDir) {
            // This directory may have been authoritative before a collection
            // change. Remove only known attachment files, never user content.
            for (let k: number = 0; k < attachments.length; k++) {
              if (!StorageService.removeFileIfExists(mirrorDir + '/' + attachments[k].fileName)) {
                return false
              }
            }
          }
          fs.copyFileSync(canonicalMetadataPath, mirrorDir + '/' + METADATA_FILE)
          if (isExternal) {
            const relativeItemDir: string = targetRelativeDirs[j] + '/' + itemFolderName
            if (!managedItemDirSet.has(relativeItemDir)) {
              managedItemDirs.push(relativeItemDir)
              managedItemDirSet.add(relativeItemDir)
            }
            itemIdByManagedDir.set(relativeItemDir, item.id)
            let publishedDirs: Array<string> | undefined = publishedDirsByItemId.get(item.id)
            if (publishedDirs === undefined) {
              publishedDirs = []
              publishedDirsByItemId.set(item.id, publishedDirs)
            }
            publishedDirs.push(relativeItemDir)
          }
        }
        if (isExternal) {
          for (let j: number = 0; j < attachments.length; j++) {
            publishedAttachmentIds.add(attachments[j].id)
          }
        }
        if (processedItemCount % 20 === 0) {
          await StorageService.yieldToUi()
        }
        }
        const lastItem: LiteratureItem = itemPage[itemPage.length - 1]
        beforeDateAdded = lastItem.dateAdded
        beforeItemId = lastItem.id
        itemPage = await DBHelper.queryLiteratureItemsKeysetPage(
          beforeDateAdded, beforeItemId, itemPageSize)
      }
      if (isExternal) {
        // Trashed PDFs must remain recoverable without creating a private
        // sandbox exception. Older private trash copies are migrated here.
        let trashOffset: number = 0
        let trashPage: Array<LiteratureItem> =
          await DBHelper.queryTrashedLiteratureItemsPage(trashOffset, itemPageSize)
        while (trashPage.length > 0) {
          for (let i: number = 0; i < trashPage.length; i++) {
          processedTrashCount++
          const attachments: Array<Attachment> =
            await DBHelper.queryAttachmentsByItemId(trashPage[i].id)
          for (let j: number = 0; j < attachments.length; j++) {
            const sourcePath: string = StorageService.resolveAttachmentPath(attachments[j], context)
            if (sourcePath.length === 0) {
              hilog.warn(DOMAIN, TAG,
                `syncLibraryStructure: missing trashed attachment ${attachments[j].id}`)
              recoverableErrors = true
              continue
            }
            const trashDir: string = rootPath + '/' + TRASH_DIR + '/' + attachments[j].id
            if (!StorageService.ensureDirectory(trashDir) ||
              !await StorageService.copyPdfIfChanged(
                sourcePath, trashDir + '/' + attachments[j].fileName)) return false
            const trashSize: number = fs.statSync(trashDir + '/' + attachments[j].fileName).size
            if (trashSize <= 0) return false
            if (attachments[j].fileSize !== trashSize) {
              attachments[j].fileSize = trashSize
              await DBHelper.updateAttachmentFileSize(attachments[j].id, trashSize)
            }
            recoverableTrashAttachmentIds.add(attachments[j].id)
          }
          if (processedTrashCount % 20 === 0) {
            await StorageService.yieldToUi()
          }
          }
          trashOffset += trashPage.length
          trashPage = await DBHelper.queryTrashedLiteratureItemsPage(trashOffset, itemPageSize)
        }
      }
      if (isExternal) {
        const staleItemDirs: Array<string> = []
        const staleCollectionDirs: Array<string> = []
        // When one item could not be rebuilt, retain its previously verified
        // managed paths. This prevents an unrelated missing PDF from deleting
        // the rest of a large library's usable view.
        if (recoverableErrors) {
          for (let i: number = 0; i < oldManagedItemDirs.length; i++) {
            if (!managedItemDirSet.has(oldManagedItemDirs[i])) {
              managedItemDirs.push(oldManagedItemDirs[i])
              managedItemDirSet.add(oldManagedItemDirs[i])
            }
            if (!itemIdByManagedDir.has(oldManagedItemDirs[i])) {
              itemIdByManagedDir.set(
                oldManagedItemDirs[i], StorageService.readManagedDirectoryItemId(rootPath, oldManagedItemDirs[i]))
            }
          }
          for (let i: number = 0; i < oldManagedCollectionDirs.length; i++) {
            if (!managedCollectionDirSet.has(oldManagedCollectionDirs[i])) {
              managedCollectionDirs.push(oldManagedCollectionDirs[i])
              managedCollectionDirSet.add(oldManagedCollectionDirs[i])
            }
          }
        }
        for (let i: number = 0; i < oldManagedItemDirs.length; i++) {
          if (!managedItemDirSet.has(oldManagedItemDirs[i])) {
            staleItemDirs.push(oldManagedItemDirs[i])
          }
        }
        for (let i: number = 0; i < oldManagedCollectionDirs.length; i++) {
          if (!managedCollectionDirSet.has(oldManagedCollectionDirs[i])) {
            staleCollectionDirs.push(oldManagedCollectionDirs[i])
          }
        }
        let verifyAfterId: string = ''
        let verifyPage: Array<Attachment> =
          await DBHelper.queryAllAttachmentsAfterId(verifyAfterId, itemPageSize)
        while (verifyPage.length > 0) {
          for (let i: number = 0; i < verifyPage.length; i++) {
            const published: Attachment = verifyPage[i]
            if (!publishedAttachmentIds.has(published.id)) continue
            let itemDirs: Array<string> | undefined = publishedDirsByItemId.get(published.itemId)
            if (itemDirs === undefined) itemDirs = []
            const externalPath: string = StorageService.findManagedAttachmentPathInDirectories(
              published, rootPath, itemDirs)
            if (externalPath.length === 0) return false
            try {
              if (fs.statSync(externalPath).size !== published.fileSize) return false
            } catch (_e) {
              return false
            }
          }
          verifyAfterId = verifyPage[verifyPage.length - 1].id
          verifyPage = await DBHelper.queryAllAttachmentsAfterId(verifyAfterId, itemPageSize)
          await StorageService.yieldToUi()
        }
        // Persist and verify the new path index before removing any fallback
        // source. If preferences are not ready, staging/private PDFs remain.
        await DBHelper.replaceExternalManagedPaths(
          rootUri, managedCollectionDirs, managedItemDirs, itemIdByManagedDir)
        // Preferences is limited to 8192 characters per value. Keep only a
        // bounded compatibility copy; the database is authoritative.
        await PreferencesUtil.setExternalManagedPathsAndWait(rootUri, [], [])
        const persistedCollectionDirs: Array<string> =
          DBHelper.queryExternalManagedPathsSync(rootUri, 'collection')
        const persistedItemDirs: Array<string> = DBHelper.queryExternalManagedPathsSync(rootUri, 'item')
        if (PreferencesUtil.getExternalViewRoot() !== rootUri ||
          persistedCollectionDirs.length !== managedCollectionDirs.length ||
          persistedItemDirs.length !== managedItemDirs.length) {
          hilog.error(DOMAIN, TAG, 'External managed-path index could not be persisted')
          return false
        }
        // Only after every category copy is verified may transient PDF copies
        // be removed. The private canonical directory keeps metadata.json.
        let cleanupAfterId: string = ''
        let cleanupPage: Array<Attachment> =
          await DBHelper.queryAllAttachmentsAfterId(cleanupAfterId, itemPageSize)
        while (cleanupPage.length > 0) {
          for (let i: number = 0; i < cleanupPage.length; i++) {
            const attachment: Attachment = cleanupPage[i]
            if (publishedAttachmentIds.has(attachment.id)) {
              const privateRemoved: boolean =
                await StorageService.removePrivateAttachmentCopy(attachment, context)
              const stagingRemoved: boolean =
                await StorageService.removeExternalStagingAttachmentCopy(attachment)
              const trashRemoved: boolean =
                await StorageService.removeExternalTrashAttachmentCopy(attachment)
              if (!privateRemoved || !stagingRemoved || !trashRemoved) {
                transientCleanupSucceeded = false
                hilog.warn(DOMAIN, TAG,
                  `Transient cleanup deferred for attachment ${attachment.id}`)
              }
            } else if (recoverableTrashAttachmentIds.has(attachment.id)) {
              const privateRemoved: boolean =
                await StorageService.removePrivateAttachmentCopy(attachment, context)
              const stagingRemoved: boolean =
                await StorageService.removeExternalStagingAttachmentCopy(attachment)
              if (!privateRemoved || !stagingRemoved) {
                transientCleanupSucceeded = false
                hilog.warn(DOMAIN, TAG,
                  `Trash cleanup deferred for attachment ${attachment.id}`)
              }
            }
          }
          cleanupAfterId = cleanupPage[cleanupPage.length - 1].id
          cleanupPage = await DBHelper.queryAllAttachmentsAfterId(cleanupAfterId, itemPageSize)
          await StorageService.yieldToUi()
        }
        // Remove mirrors created by the former sandbox-only layout. Active
        // PDFs now live exclusively in the verified external category view.
        if (!StorageService.removeDirectoryTree(context.filesDir + '/' + COLLECTIONS_DIR)) {
          hilog.warn(DOMAIN, TAG, 'Former sandbox collection mirrors could not be fully removed')
        }
        if (!StorageService.cleanupManagedExternalView(rootUri, staleItemDirs, staleCollectionDirs)) {
          hilog.warn(DOMAIN, TAG, 'Some stale managed external directories could not be removed')
        }
      } else if (INTERNAL_LIBRARY_DIR !== COLLECTIONS_DIR) {
        // The replacement Citeora/ projection has been fully generated, so
        // the former disposable Collections/ mirror can now be removed.
        if (!StorageService.removeDirectoryTree(context.filesDir + '/' + COLLECTIONS_DIR)) {
          hilog.warn(DOMAIN, TAG, 'Former internal Collections mirror could not be fully removed')
        }
      }
      hilog.info(DOMAIN, TAG,
        `syncLibraryStructure: directExternal=${isExternal}, ${collections.length} collections, ` +
        `${processedItemCount} items, ${processedTrashCount} trashed items, ` +
        `recoverableIssues=${recoverableErrors}`)
      // Missing attachment sources (or trashed copies) are recoverable: the
      // affected items keep their DB rows and re-sync once the files are
      // restored. Failing the whole sync here used to roll back completed
      // imports — an hour of work — for the sake of a handful of missing
      // files, so only hard structural failures return false now.
      return transientCleanupSucceeded
    } catch (e) {
      hilog.error(DOMAIN, TAG, `syncLibraryStructure failed: ${(e as Error).message}`)
      return false
    }
  }

  /** Return the preferred browsable collection copy for an item. */
  static async getBrowsableItemFolderUri(itemId: number, preferredCollectionId: number): Promise<string> {
    if (!StorageService.isExternalStorage()) {
      return ''
    }
    const rootUri: string = StorageService.normalizeFolderUri(PreferencesUtil.getStorageUri())
    if (rootUri.length === 0) {
      return ''
    }
    const item: LiteratureItem | null = await DBHelper.queryLiteratureItemById(itemId)
    if (item === null) {
      return ''
    }
    const attachment: Attachment | null = await DBHelper.queryPrimaryAttachment(itemId)
    const collections: Array<Collection> = await DBHelper.queryAllCollections()
    const collectionIds: Array<number> = await DBHelper.queryCollectionIdsByArticleId(itemId)
    let relativeCollectionDir: string = '未分类'
    let targetId: number = 0
    for (let i: number = 0; i < collectionIds.length; i++) {
      if (collectionIds[i] === preferredCollectionId) {
        targetId = preferredCollectionId
        break
      }
    }
    if (targetId === 0 && collectionIds.length > 0) {
      targetId = collectionIds[0]
    }
    if (targetId > 0) {
      relativeCollectionDir = StorageService.getCollectionRelativePath(targetId, collections)
    }
    const itemUri: string = rootUri + '/' + relativeCollectionDir + '/' +
      StorageService.getItemFolderName(item, attachment)
    try {
      const preferredPdfExists: boolean = attachment === null || fs.accessSync(
        StorageService.uriToPath(itemUri + '/' + attachment.fileName))
      if (preferredPdfExists && fs.accessSync(StorageService.uriToPath(itemUri))) {
        return itemUri
      }
    } catch (_e) {
      // Fall back to another category copy below.
    }
    return attachment !== null ? StorageService.getBrowsableAttachmentFolderUri(attachment) : ''
  }

  private static removeFileIfExists(filePath: string): boolean {
    try {
      if (fs.accessSync(filePath)) fs.unlinkSync(filePath)
      return !fs.accessSync(filePath)
    } catch (e) {
      hilog.warn(DOMAIN, TAG, `removeFileIfExists failed for ${filePath}: ${(e as Error).message}`)
      return false
    }
  }

  /**
   * Save a file to the HEXID-based storage location.
   * Works for both sandbox and external storage modes.
   * Returns the Attachment object on success, or null on failure.
   */
  static async saveFileToHexStorage(
    hexId: string,
    sourceFilePath: string,
    fileName: string,
    itemId: number,
    context: common.UIAbilityContext
  ): Promise<Attachment | null> {
    const hexDir: string = StorageService.ensureHexDirForImport(hexId, context)
    return StorageService.saveFileToHexDirectory(
      hexDir, hexId, sourceFilePath, fileName, itemId, 'saveFileToHexStorage')
  }

  /** Copy picker URIs as well as ordinary paths. */
  private static copySourceFile(sourceFilePath: string, destPath: string): void {
    try {
      fs.copyFileSync(sourceFilePath, destPath)
      return
    } catch (pathError) {
      hilog.warn(DOMAIN, TAG,
        `Direct source copy failed, retrying by fd: ${(pathError as Error).message}`)
    }
    let sourceFile: fs.File | null = null
    try {
      sourceFile = fs.openSync(sourceFilePath, fs.OpenMode.READ_ONLY)
      fs.copyFileSync(sourceFile.fd, destPath)
    } catch (fdError) {
      throw new Error(`File descriptor copy failed: ${(fdError as Error).message}`)
    } finally {
      if (sourceFile !== null) {
        try {
          fs.closeSync(sourceFile.fd)
        } catch (closeError) {
          hilog.warn(DOMAIN, TAG,
            `Source file close failed: ${(closeError as Error).message}`)
        }
      }
    }
  }

  private static saveFileToHexDirectory(
    hexDir: string,
    hexId: string,
    sourceFilePath: string,
    fileName: string,
    itemId: number,
    operation: string
  ): Attachment | null {
    let destPath: string = ''
    try {
      if (hexDir.length === 0 || fileName.length === 0 || fileName === '.' || fileName === '..' ||
        fileName.indexOf('/') >= 0 || fileName.indexOf('\\') >= 0) {
        return null
      }

      destPath = hexDir + '/' + fileName
      if (sourceFilePath !== destPath) StorageService.copySourceFile(sourceFilePath, destPath)

      // Get file size
      const stat: fs.Stat = fs.statSync(destPath)
      if (stat.size <= 0) throw new Error('Copied PDF is empty')

      const attachment: Attachment = new Attachment()
      attachment.id = hexId
      attachment.itemId = itemId
      attachment.fileName = fileName
      attachment.relativePath = STORAGE_DIR + '/' + hexId + '/' + fileName
      attachment.fileSize = stat.size
      attachment.mimeType = 'application/pdf'
      attachment.isPrimary = true
      attachment.createdTime = Date.now()

      hilog.info(DOMAIN, TAG, `${operation}: saved ${destPath}`)
      return attachment
    } catch (e) {
      hilog.error(DOMAIN, TAG, `${operation} failed: ${(e as BusinessError).message}`)
      try {
        if (destPath.length > 0 && destPath !== sourceFilePath && fs.accessSync(destPath)) {
          fs.unlinkSync(destPath)
        }
        if (hexDir.length > 0 && fs.accessSync(hexDir) && fs.listFileSync(hexDir).length === 0) {
          fs.rmdirSync(hexDir)
        }
      } catch (cleanupError) {
        hilog.warn(DOMAIN, TAG,
          `${operation} cleanup failed: ${(cleanupError as Error).message}`)
      }
      return null
    }
  }

  /**
   * Resolve the full file path for an attachment.
   * Works for both sandbox and external storage modes.
   * Returns the file path string, or '' on failure.
   */
  static resolveAttachmentPath(attachment: Attachment, context: common.UIAbilityContext): string {
    if (StorageService.isExternalStorage()) {
      // External mode is strict: never hide a missing external copy by opening
      // a stale PDF left in the application sandbox.
      return StorageService.resolveExternalAttachmentPath(attachment)
    }
    const sandboxPath: string = context.filesDir + '/' + STORAGE_DIR + '/' +
      attachment.id + '/' + attachment.fileName
    try {
      if (fs.accessSync(sandboxPath)) {
        return sandboxPath
      }
    } catch (_e) {
      // Missing sandbox attachment.
    }
    return ''
  }

  /** Resolve an attachment only from the user-selected external library. */
  static resolveExternalAttachmentPath(attachment: Attachment): string {
    if (!StorageService.isExternalStorage() || !StorageService.externalPermissionHealthy) return ''
    const directPath: string = StorageService.findManagedExternalAttachmentPath(attachment)
    if (directPath.length > 0) return directPath
    const folderUri: string = StorageService.normalizeFolderUri(PreferencesUtil.getStorageUri())
    if (folderUri.length === 0) return ''
    const incomingPath: string = StorageService.uriToPath(
      folderUri + '/' + INCOMING_DIR + '/' + attachment.id + '/' + attachment.fileName
    )
    try {
      if (fs.accessSync(incomingPath)) return incomingPath
    } catch (_e) {
    }
    const trashPath: string = StorageService.uriToPath(
      folderUri + '/' + TRASH_DIR + '/' + attachment.id + '/' + attachment.fileName
    )
    try {
      if (fs.accessSync(trashPath)) return trashPath
    } catch (_e) {
    }
    const legacyStandardPath: string = StorageService.uriToPath(
      folderUri + '/' + STORAGE_DIR + '/' + attachment.id + '/' + attachment.fileName
    )
    try {
      if (fs.accessSync(legacyStandardPath)) return legacyStandardPath
    } catch (_e) {
    }
    if (attachment.relativePath.length > 0) {
      const legacyRelativePath: string = StorageService.uriToPath(folderUri + '/' + attachment.relativePath)
      try {
        if (fs.accessSync(legacyRelativePath)) return legacyRelativePath
      } catch (_e) {
      }
    }
    return ''
  }

  /** Remove one verified import's PDF from private storage, leaving metadata intact. */
  static async removePrivateAttachmentCopy(
    attachment: Attachment,
    context: common.UIAbilityContext
  ): Promise<boolean> {
    const idPattern: RegExp = new RegExp('^[0-9a-fA-F]{8}$')
    if (!idPattern.test(attachment.id) || attachment.fileName.indexOf('/') >= 0 ||
      attachment.fileName.indexOf('\\') >= 0) return false
    const privateDir: string = context.filesDir + '/' + STORAGE_DIR + '/' + attachment.id
    const privatePath: string = privateDir + '/' + attachment.fileName
    try {
      if (fs.accessSync(privatePath)) {
        const authoritativePath: string = StorageService.resolveExternalAttachmentPath(attachment)
        if (authoritativePath.length === 0 || authoritativePath === privatePath ||
          !await StorageService.filesMatchBySha256(authoritativePath, privatePath)) {
          hilog.warn(DOMAIN, TAG,
            `Private PDF retained until an identical external copy is verified: ${attachment.id}`)
          return false
        }
        fs.unlinkSync(privatePath)
      }
      if (fs.accessSync(privatePath)) return false
      if (fs.accessSync(privateDir) && fs.listFileSync(privateDir).length === 0) fs.rmdirSync(privateDir)
      return true
    } catch (e) {
      hilog.warn(DOMAIN, TAG,
        `removePrivateAttachmentCopy failed for ${attachment.id}: ${(e as Error).message}`)
      return false
    }
  }

  /** Remove the app-owned external incoming staging copy after publish. */
  private static async removeExternalStagingAttachmentCopy(attachment: Attachment): Promise<boolean> {
    if (!StorageService.isExternalStorage() || !StorageService.isValidHexId(attachment.id) ||
      attachment.fileName.length === 0 || attachment.fileName.indexOf('/') >= 0 ||
      attachment.fileName.indexOf('\\') >= 0) return true
    const rootUri: string = StorageService.normalizeFolderUri(PreferencesUtil.getStorageUri())
    if (rootUri.length === 0) return false
    const storageDir: string = StorageService.uriToPath(rootUri) + '/' + INCOMING_DIR
    const stagingDir: string = storageDir + '/' + attachment.id
    const stagingPath: string = stagingDir + '/' + attachment.fileName
    try {
      if (fs.accessSync(stagingPath)) {
        const authoritativePath: string = StorageService.resolveExternalAttachmentPath(attachment)
        if (authoritativePath.length === 0 || authoritativePath === stagingPath ||
          !await StorageService.filesMatchBySha256(authoritativePath, stagingPath)) return false
        fs.unlinkSync(stagingPath)
      }
      if (fs.accessSync(stagingPath)) return false
      if (fs.accessSync(stagingDir) && fs.listFileSync(stagingDir).length === 0) fs.rmdirSync(stagingDir)
      if (fs.accessSync(storageDir) && fs.listFileSync(storageDir).length === 0) fs.rmdirSync(storageDir)
      return true
    } catch (e) {
      hilog.warn(DOMAIN, TAG,
        `removeExternalStagingAttachmentCopy failed for ${attachment.id}: ${(e as Error).message}`)
      return false
    }
  }

  /** Remove a restored item's verified PDF from the external trash area. */
  private static async removeExternalTrashAttachmentCopy(attachment: Attachment): Promise<boolean> {
    if (!StorageService.isExternalStorage() || !StorageService.isValidHexId(attachment.id) ||
      attachment.fileName.length === 0 || attachment.fileName.indexOf('/') >= 0 ||
      attachment.fileName.indexOf('\\') >= 0) return true
    const rootUri: string = StorageService.normalizeFolderUri(PreferencesUtil.getStorageUri())
    if (rootUri.length === 0) return false
    const trashRoot: string = StorageService.uriToPath(rootUri) + '/' + TRASH_DIR
    const trashDir: string = trashRoot + '/' + attachment.id
    const trashPath: string = trashDir + '/' + attachment.fileName
    try {
      if (fs.accessSync(trashPath)) {
        const authoritativePath: string = StorageService.resolveExternalAttachmentPath(attachment)
        if (authoritativePath.length === 0 || authoritativePath === trashPath ||
          !await StorageService.filesMatchBySha256(authoritativePath, trashPath)) return false
        fs.unlinkSync(trashPath)
      }
      if (fs.accessSync(trashPath)) return false
      if (fs.accessSync(trashDir) && fs.listFileSync(trashDir).length === 0) fs.rmdirSync(trashDir)
      if (fs.accessSync(trashRoot) && fs.listFileSync(trashRoot).length === 0) fs.rmdirSync(trashRoot)
      return true
    } catch (e) {
      hilog.warn(DOMAIN, TAG,
        `removeExternalTrashAttachmentCopy failed for ${attachment.id}: ${(e as Error).message}`)
      return false
    }
  }

  /** Keep all PDFs recoverable before an active item leaves the category view. */
  static async ensureRecoverableItemFiles(itemId: number, context: common.UIAbilityContext): Promise<boolean> {
    const attachments: Array<Attachment> = await DBHelper.queryAttachmentsByItemId(itemId)
    // Items with no attachments (pure metadata records) are always safe to trash.
    if (attachments.length === 0) {
      return true
    }
    for (let i: number = 0; i < attachments.length; i++) {
      const attachment: Attachment = attachments[i]
      const sourcePath: string = StorageService.resolveAttachmentPath(attachment, context)
      if (sourcePath.length === 0) {
        hilog.error(DOMAIN, TAG, `Cannot preserve missing attachment ${attachment.id} during trash move`)
        return false
      }
      let recoveryDir: string = ''
      if (StorageService.isExternalStorage()) {
        const rootUri: string = StorageService.normalizeFolderUri(PreferencesUtil.getStorageUri())
        recoveryDir = rootUri.length > 0 ? StorageService.uriToPath(rootUri) + '/' +
          TRASH_DIR + '/' + attachment.id : ''
        if (recoveryDir.length > 0 && !StorageService.ensureDirectory(recoveryDir)) recoveryDir = ''
      } else {
        recoveryDir = StorageService.ensureHexDirSandbox(attachment.id, context)
      }
      const recoveryPath: string = recoveryDir.length > 0 ?
        recoveryDir + '/' + attachment.fileName : ''
      if (recoveryPath.length === 0 ||
        !await StorageService.copyPdfIfChanged(sourcePath, recoveryPath)) {
        hilog.error(DOMAIN, TAG, `Could not preserve attachment ${attachment.id} for trash recovery`)
        return false
      }
    }
    return true
  }

  /**
   * Return a folder URI that the system file manager can browse. Private
   * sandbox paths intentionally return an empty string.
   */
  static getBrowsableAttachmentFolderUri(attachment: Attachment): string {
    if (!StorageService.isExternalStorage()) {
      return ''
    }
    const folderUri: string = StorageService.normalizeFolderUri(PreferencesUtil.getStorageUri())
    if (folderUri.length === 0) {
      return ''
    }

    if (PreferencesUtil.getExternalViewRoot() === folderUri) {
      const itemDirs: Array<string> = StorageService.getManagedItemDirectories(folderUri, attachment.itemId)
      const expectedSuffix: string = '/' + attachment.id
      const rootPath: string = StorageService.uriToPath(folderUri)
      for (let i: number = 0; i < itemDirs.length; i++) {
        const relativePath: string = itemDirs[i]
        if (!StorageService.isSafeManagedRelativePath(relativePath)) {
          continue
        }
        const matchesLegacyFolder: boolean = relativePath === attachment.id || relativePath.endsWith(expectedSuffix)
        if (!matchesLegacyFolder &&
          !StorageService.managedDirectoryBelongsToItem(rootPath, relativePath, attachment.itemId)) {
          continue
        }
        const candidateUri: string = folderUri + '/' + relativePath
        try {
          if (fs.accessSync(StorageService.uriToPath(candidateUri + '/' + attachment.fileName))) {
            return candidateUri
          }
        } catch (_e) {
          // Continue through category copies.
        }
      }
    }

    // Compatibility with external layouts created before direct category roots.
    const standardFolderUri: string = folderUri + '/' + STORAGE_DIR + '/' + attachment.id
    try {
      if (fs.accessSync(StorageService.uriToPath(standardFolderUri + '/' + attachment.fileName))) {
        return standardFolderUri
      }
    } catch (_e) {
      // Try the stored relative path below.
    }
    if (attachment.relativePath.length > 0) {
      const legacyFileUri: string = folderUri + '/' + attachment.relativePath
      try {
        if (fs.accessSync(StorageService.uriToPath(legacyFileUri))) {
          const lastSlash: number = legacyFileUri.lastIndexOf('/')
          return lastSlash > 0 ? legacyFileUri.substring(0, lastSlash) : ''
        }
      } catch (_e) {
        // No browsable external copy.
      }
    }
    return ''
  }

  /**
   * Move all live attachments to a new external root as one transaction:
   * stage and verify authoritative copies privately, commit preferences,
   * publish direct category folders, then clean the old managed view.
   */
  static async migrateStorageLocation(
    selectedFolderUri: string,
    context: common.UIAbilityContext
  ): Promise<StorageMigrationResult> {
    const result: StorageMigrationResult = new StorageMigrationResult()
    const newRootUri: string = StorageService.normalizeFolderUri(selectedFolderUri)
    const oldRootUri: string = StorageService.normalizeFolderUri(PreferencesUtil.getStorageUri())
    const oldMode: string = PreferencesUtil.getStorageMode()

    if (newRootUri.length === 0) {
      result.failed = 1
      result.message = ServiceMsg.format('ss_no_target_folder')
      return result
    }
    if (!StorageService.probeExternalRoot(newRootUri)) {
      result.failed = 1
      result.message = ServiceMsg.format('ss_target_permission_unavailable')
      return result
    }
    if (oldMode === 'external' && oldRootUri.length > 0 && newRootUri !== oldRootUri &&
      newRootUri.startsWith(oldRootUri + '/')) {
      result.failed = 1
      result.message = ServiceMsg.format('ss_target_inside_library')
      return result
    }

    const oldManagedRoot: string = PreferencesUtil.getExternalViewRoot()
    const oldManagedCollectionDirs: Array<string> = StorageService.getManagedCollectionDirectories(oldRootUri)
    const oldManagedItemDirs: Array<string> = StorageService.getManagedItemDirectories(oldRootUri)

    const ownerDeletionStates: Map<number, number> = await DBHelper.queryLiteratureItemDeletionStates()
    const staleAttachmentIds: Array<string> = []
    const createdCanonicalFiles: Array<string> = []
    const replacements: Array<MigrationReplacement> = []
    const attachmentSizes: Map<string, number> = new Map<string, number>()
    const originalAttachmentSizes: Map<string, number> = new Map<string, number>()
    const newRootPath: string = StorageService.uriToPath(newRootUri)
    const attachmentPageSize: number = 200
    let attachmentAfterId: string = ''
    let processedAttachments: number = 0
    let attachmentPage: Array<Attachment> =
      await DBHelper.queryAllAttachmentsAfterId(attachmentAfterId, attachmentPageSize)
    while (attachmentPage.length > 0) {
      for (let i: number = 0; i < attachmentPage.length; i++) {
      const attachment: Attachment = attachmentPage[i]
      const ownerDeletedAt: number | undefined = ownerDeletionStates.get(attachment.itemId)
      if (ownerDeletedAt === undefined) {
        staleAttachmentIds.push(attachment.id)
        result.skipped++
        processedAttachments++
        continue
      }
      const sourcePath: string = StorageService.resolveAttachmentPathForLocation(
        attachment, oldMode, oldRootUri, context
      )
      if (sourcePath.length === 0) {
        result.failed++
        hilog.error(DOMAIN, TAG, `migrateStorageLocation: source missing for ${attachment.id}`)
        continue
      }

      let sourceSize: number = -1
      try {
        sourceSize = fs.statSync(sourcePath).size
      } catch (e) {
        result.failed++
        hilog.error(DOMAIN, TAG, `migrateStorageLocation: stat failed for ${attachment.id}: ${(e as Error).message}`)
        continue
      }
      // External mode must never use the application sandbox as a migration
      // staging area. Active items stage below .citeora-incoming; trashed items
      // stage below .citeora-trash until the category view is verified.
      let canonicalDir: string = newRootPath + '/' +
        (ownerDeletedAt > 0 ? TRASH_DIR : INCOMING_DIR) + '/' + attachment.id
      if (!StorageService.ensureDirectory(canonicalDir)) canonicalDir = ''
      if (canonicalDir.length === 0) {
        result.failed++
        continue
      }
      const destinationPath: string = canonicalDir + '/' + attachment.fileName
      let destinationExisted: boolean = false
      try {
        destinationExisted = fs.accessSync(destinationPath)
      } catch (_e) {
        destinationExisted = false
      }

      let temporaryPath: string = ''
      let backupPath: string = ''
      try {
        if (sourcePath !== destinationPath) {
          const needsReplacement: boolean = destinationExisted &&
            !await StorageService.filesMatchBySha256(sourcePath, destinationPath)
          if (!destinationExisted || needsReplacement) {
            temporaryPath = StorageService.uniqueMigrationPath(destinationPath, '.citeora-migrate-')
            await fs.copyFile(sourcePath, temporaryPath)
            if (!await StorageService.filesMatchBySha256(sourcePath, temporaryPath)) {
              throw new Error(ServiceMsg.format('ss_temp_copy_sha_mismatch'))
            }

            if (destinationExisted) {
              backupPath = StorageService.uniqueMigrationPath(destinationPath, '.citeora-backup-')
              fs.moveFileSync(destinationPath, backupPath)
            }
            try {
              fs.moveFileSync(temporaryPath, destinationPath)
              temporaryPath = ''
            } catch (replaceError) {
              if (backupPath.length > 0 && fs.accessSync(backupPath)) {
                fs.moveFileSync(backupPath, destinationPath)
                backupPath = ''
              }
              throw new Error(ServiceMsg.format('ss_replace_target_failed', [(replaceError as Error).message]))
            }
          }
        }
        const copiedStat: fs.Stat = await fs.stat(destinationPath)
        if (!await StorageService.filesMatchBySha256(sourcePath, destinationPath)) {
          throw new Error(ServiceMsg.format('ss_target_file_sha_mismatch'))
        } else {
          if (!destinationExisted) createdCanonicalFiles.push(destinationPath)
          if (backupPath.length > 0) {
            const replacement: MigrationReplacement = new MigrationReplacement()
            replacement.destinationPath = destinationPath
            replacement.backupPath = backupPath
            replacements.push(replacement)
            backupPath = ''
          }
          originalAttachmentSizes.set(attachment.id, attachment.fileSize)
          attachmentSizes.set(attachment.id, copiedStat.size)
          result.migrated++
        }
      } catch (e) {
        StorageService.removeFileIfExists(temporaryPath)
        if (backupPath.length > 0) {
          StorageService.removeFileIfExists(destinationPath)
          try {
            if (fs.accessSync(backupPath)) fs.moveFileSync(backupPath, destinationPath)
          } catch (restoreError) {
            hilog.error(DOMAIN, TAG,
              `migrateStorageLocation: immediate restore failed for ${attachment.id}: ${(restoreError as Error).message}`)
          }
        } else if (!destinationExisted && sourcePath !== destinationPath) {
          StorageService.removeFileIfExists(destinationPath)
        }
        result.failed++
        hilog.error(DOMAIN, TAG, `migrateStorageLocation: copy failed for ${attachment.id}: ${(e as Error).message}`)
      }
      processedAttachments++
      if (processedAttachments % 20 === 0) await StorageService.yieldToUi()
      }
      attachmentAfterId = attachmentPage[attachmentPage.length - 1].id
      attachmentPage = await DBHelper.queryAllAttachmentsAfterId(attachmentAfterId, attachmentPageSize)
    }

    if (result.failed > 0) {
      StorageService.rollbackMigrationFiles(createdCanonicalFiles, replacements)
      result.migrated = 0
      result.message = ServiceMsg.format('ss_switch_copy_failed', [String(result.failed)])
      return result
    }

    const updatedSizeIds: Array<string> = []
    try {
      const sizeIds: Array<string> = Array.from(attachmentSizes.keys())
      for (let i: number = 0; i < sizeIds.length; i++) {
        const size: number | undefined = attachmentSizes.get(sizeIds[i])
        if (size === undefined) continue
        await DBHelper.updateAttachmentFileSize(sizeIds[i], size)
        updatedSizeIds.push(sizeIds[i])
      }
    } catch (e) {
      for (let i: number = updatedSizeIds.length - 1; i >= 0; i--) {
        const oldSize: number | undefined = originalAttachmentSizes.get(updatedSizeIds[i])
        if (oldSize !== undefined) {
          try {
            await DBHelper.updateAttachmentFileSize(updatedSizeIds[i], oldSize)
          } catch (_restoreError) {
          }
        }
      }
      StorageService.rollbackMigrationFiles(createdCanonicalFiles, replacements)
      result.migrated = 0
      result.failed = 1
      result.message = ServiceMsg.format('ss_switch_index_failed', [(e as Error).message])
      return result
    }

    // Commit only after every live attachment has been verified at the target.
    // These settings determine which physical copy is authoritative, so wait
    // for Preferences.flush instead of trusting only the in-memory value.
    let preferenceCommitFailed: boolean = false
    try {
      await PreferencesUtil.setStorageUriAndWait(newRootUri)
      await PreferencesUtil.setStorageModeAndWait('external')
    } catch (_preferenceError) {
      preferenceCommitFailed = true
    }
    const committedRootUri: string = StorageService.normalizeFolderUri(PreferencesUtil.getStorageUri())
    if (preferenceCommitFailed || committedRootUri !== newRootUri ||
      PreferencesUtil.getStorageMode() !== 'external') {
      for (let i: number = updatedSizeIds.length - 1; i >= 0; i--) {
        const oldSize: number | undefined = originalAttachmentSizes.get(updatedSizeIds[i])
        if (oldSize !== undefined) {
          try {
            await DBHelper.updateAttachmentFileSize(updatedSizeIds[i], oldSize)
          } catch (_restoreError) {
          }
        }
      }
      try {
        await PreferencesUtil.setStorageUriAndWait(oldRootUri)
        await PreferencesUtil.setStorageModeAndWait(oldMode)
      } catch (restorePreferenceError) {
        hilog.error(DOMAIN, TAG,
          `Storage preference rollback failed: ${(restorePreferenceError as Error).message}`)
      }
      StorageService.externalPermissionHealthy = oldMode === 'external' &&
        StorageService.probeExternalRoot(oldRootUri)
      StorageService.rollbackMigrationFiles(createdCanonicalFiles, replacements)
      result.migrated = 0
      result.failed = 1
      result.message = ServiceMsg.format('ss_switch_persist_failed')
      return result
    }
    StorageService.externalPermissionHealthy = true

    for (let i: number = 0; i < staleAttachmentIds.length; i++) {
      await DBHelper.deleteAttachment(staleAttachmentIds[i])
      if ((i + 1) % 50 === 0) await StorageService.yieldToUi()
    }

    const librarySynced: boolean = await StorageService.syncLibraryStructure(context)
    try {
      await DBHelper.refreshAllHasPrimaryAttachment()
    } catch (refreshError) {
      hilog.warn(DOMAIN, TAG,
        `migrateStorageLocation: hasPrimaryAttachment refresh failed: ${(refreshError as Error).message}`)
    }
    StorageService.discardMigrationBackups(replacements)
    if (!librarySynced) {
      // Every attachment was already copied and verified in the new external
      // incoming/trash area. Do not revert or delete those copies: structure
      // publication may have removed some old private fallbacks already.
      result.success = false
      result.failed = 1
      result.message = ServiceMsg.format('ss_switch_partial_sync')
      return result
    }

    let externalRemoved: boolean = true
    if (oldMode === 'external' && oldRootUri.length > 0 && oldRootUri !== newRootUri) {
      const oldManagedRemoved: boolean = oldManagedRoot === oldRootUri ?
        StorageService.cleanupManagedExternalView(
          oldRootUri,
          oldManagedItemDirs,
          oldManagedCollectionDirs
        ) : true
      // Do not recursively delete generic wrapper names at an old user-chosen
      // root. Those directories can contain unrelated user files. The indexed
      // category copies above are deleted only after their Citeora metadata is
      // verified; legacy wrapper remnants are deliberately retained.
      externalRemoved = oldManagedRemoved
      const oldWrapperPaths: Array<string> = [
        StorageService.uriToPath(oldRootUri + '/' + STORAGE_DIR),
        StorageService.uriToPath(oldRootUri + '/' + INCOMING_DIR),
        StorageService.uriToPath(oldRootUri + '/' + TRASH_DIR),
        StorageService.uriToPath(oldRootUri + '/' + COLLECTIONS_DIR)
      ]
      for (let i: number = 0; i < oldWrapperPaths.length; i++) {
        if (!StorageService.removeDirectoryIfEmpty(oldWrapperPaths[i])) {
          externalRemoved = false
        }
      }
      if (oldManagedRemoved) {
        try {
          await DBHelper.clearExternalManagedPaths(oldRootUri)
        } catch (e) {
          externalRemoved = false
          hilog.warn(DOMAIN, TAG, `Failed to clear old path index: ${(e as Error).message}`)
        }
      }
    }
    result.oldDataRemoved = externalRemoved
    result.success = true
    result.message = result.oldDataRemoved ?
      ServiceMsg.format('ss_switch_done', [String(result.migrated)]) :
      ServiceMsg.format('ss_switch_old_data_left', [String(result.migrated)])
    hilog.info(DOMAIN, TAG,
      `migrateStorageLocation: success=${result.success}, migrated=${result.migrated}, removed=${result.oldDataRemoved}`)
    return result
  }

  /**
   * Switch back to the application sandbox: copy every attachment from the
   * external library folder into sandbox hex storage, verify each copy with
   * SHA-256, commit storageMode='sandbox', then rewrite the DB relative paths.
   * Copies are staged so a failure before the commit leaves external data
   * untouched; DB path rewrites happen after the mode commit and are best-effort
   * with per-row logging.
   */
  static async migrateToSandbox(context: common.UIAbilityContext): Promise<StorageMigrationResult> {
    const result: StorageMigrationResult = new StorageMigrationResult()
    if (!StorageService.isExternalStorage()) {
      result.success = true
      return result
    }
    const oldRootUri: string = StorageService.normalizeFolderUri(PreferencesUtil.getStorageUri())
    const oldMode: string = PreferencesUtil.getStorageMode()
    const stagedPaths: Array<string> = []
    try {
      const sandboxBase: string = context.filesDir + '/' + STORAGE_DIR
      const attachments: Array<Attachment> = await DBHelper.queryAllAttachments()
      const pathUpdates: Array<Attachment> = []
      for (let i: number = 0; i < attachments.length; i++) {
        const attachment: Attachment = attachments[i]
        if (attachment.fileName.length === 0) {
          hilog.warn(DOMAIN, TAG, `migrateToSandbox: skipped attachment ${attachment.id} (empty fileName)`)
          continue
        }
        const sourcePath: string = StorageService.resolveAttachmentPathForLocation(
          attachment, 'external', oldRootUri, context)
        if (sourcePath.length === 0) {
          result.failed++
          hilog.error(DOMAIN, TAG, `migrateToSandbox: source missing for ${attachment.id} (item=${attachment.itemId}, relativePath=${attachment.relativePath})`)
          continue
        }
        const destDir: string = sandboxBase + '/' + attachment.id
        if (!StorageService.ensureDirectory(destDir)) {
          result.failed++
          continue
        }
        const destPath: string = destDir + '/' + attachment.fileName
        try {
          if (sourcePath !== destPath) {
            let destExisted: boolean = false
            try {
              destExisted = fs.accessSync(destPath)
            } catch (_e) {
              destExisted = false
            }
            if (!destExisted) {
              await fs.copyFile(sourcePath, destPath)
              stagedPaths.push(destPath)
            }
            if (!await StorageService.filesMatchBySha256(sourcePath, destPath)) {
              throw new Error(ServiceMsg.format('ss_target_file_sha_mismatch'))
            }
          }
          result.migrated++
          pathUpdates.push(attachment)
        } catch (e) {
          result.failed++
          hilog.error(DOMAIN, TAG,
            `migrateToSandbox: copy failed for ${attachment.id}: ${(e as Error).message}`)
        }
        if ((i + 1) % 20 === 0) await StorageService.yieldToUi()
      }

      if (result.failed > 0) {
        for (let i: number = 0; i < stagedPaths.length; i++) {
          StorageService.removeFileIfExists(stagedPaths[i])
        }
        result.migrated = 0
        result.message = ServiceMsg.format('ss_switch_copy_failed', [String(result.failed)])
        return result
      }

      // Commit the mode switch. Files are already verified inside the sandbox,
      // so a preference failure here is fatal-safe: rollback the staged copies.
      let preferenceCommitFailed: boolean = false
      try {
        await PreferencesUtil.setStorageModeAndWait('sandbox')
        await PreferencesUtil.setStorageUriAndWait('')
      } catch (_preferenceError) {
        preferenceCommitFailed = true
      }
      if (preferenceCommitFailed || PreferencesUtil.getStorageMode() !== 'sandbox') {
        try {
          await PreferencesUtil.setStorageModeAndWait(oldMode)
          await PreferencesUtil.setStorageUriAndWait(oldRootUri)
        } catch (restoreError) {
          hilog.error(DOMAIN, TAG,
            `migrateToSandbox: preference rollback failed: ${(restoreError as Error).message}`)
        }
        for (let i: number = 0; i < stagedPaths.length; i++) {
          StorageService.removeFileIfExists(stagedPaths[i])
        }
        result.migrated = 0
        result.failed = 1
        result.message = ServiceMsg.format('ss_switch_persist_failed')
        return result
      }

      // Rewrite DB paths to the sandbox layout after the commit.
      for (let i: number = 0; i < pathUpdates.length; i++) {
        const attachment: Attachment = pathUpdates[i]
        const relativePath: string = STORAGE_DIR + '/' + attachment.id + '/' + attachment.fileName
        try {
          await DBHelper.updateAttachmentRelativePath(attachment.id, relativePath)
        } catch (e) {
          hilog.error(DOMAIN, TAG,
            `migrateToSandbox: path update failed for ${attachment.id}: ${(e as Error).message}`)
        }
        try {
          await DBHelper.updateLocalArticleFilePath(attachment.itemId, relativePath)
        } catch (e) {
          hilog.warn(DOMAIN, TAG,
            `migrateToSandbox: article path update failed for item ${attachment.itemId}: ${(e as Error).message}`)
        }
        if ((i + 1) % 50 === 0) await StorageService.yieldToUi()
      }

      // Re-sync the cached hasPrimaryAttachment flag from the attachments
      // table so the library list reflects the migrated PDFs immediately.
      try {
        await DBHelper.refreshAllHasPrimaryAttachment()
      } catch (refreshError) {
        hilog.warn(DOMAIN, TAG,
          `migrateToSandbox: hasPrimaryAttachment refresh failed: ${(refreshError as Error).message}`)
      }

      // Best-effort cleanup of the external managed view. Generic user files
      // are never deleted; leftovers are reported by oldDataRemoved=false.
      let externalRemoved: boolean = true
      try {
        const managedItemDirs: Array<string> = StorageService.getManagedItemDirectories(oldRootUri)
        const managedCollectionDirs: Array<string> =
          StorageService.getManagedCollectionDirectories(oldRootUri)
        const managedRemoved: boolean = PreferencesUtil.getExternalViewRoot() === oldRootUri ?
          StorageService.cleanupManagedExternalView(oldRootUri, managedItemDirs, managedCollectionDirs) :
          true
        const oldWrapperPaths: Array<string> = [
          StorageService.uriToPath(oldRootUri + '/' + STORAGE_DIR),
          StorageService.uriToPath(oldRootUri + '/' + INCOMING_DIR),
          StorageService.uriToPath(oldRootUri + '/' + TRASH_DIR),
          StorageService.uriToPath(oldRootUri + '/' + COLLECTIONS_DIR)
        ]
        for (let i: number = 0; i < oldWrapperPaths.length; i++) {
          if (!StorageService.removeDirectoryIfEmpty(oldWrapperPaths[i])) {
            externalRemoved = false
          }
        }
        if (!managedRemoved) externalRemoved = false
        await DBHelper.clearExternalManagedPaths(oldRootUri)
      } catch (cleanupError) {
        hilog.warn(DOMAIN, TAG,
          `migrateToSandbox: external cleanup skipped: ${(cleanupError as Error).message}`)
        externalRemoved = false
      }

      PreferencesUtil.setStorageNoPersist(false)
      result.oldDataRemoved = externalRemoved
      result.success = true
      result.message = ServiceMsg.format('ss_switch_done', [String(result.migrated)])
      hilog.info(DOMAIN, TAG,
        `migrateToSandbox: success, migrated=${result.migrated}, removed=${externalRemoved}`)
      return result
    } catch (e) {
      for (let i: number = 0; i < stagedPaths.length; i++) {
        StorageService.removeFileIfExists(stagedPaths[i])
      }
      result.failed = 1
      result.message = ServiceMsg.format('ss_switch_persist_failed')
      hilog.error(DOMAIN, TAG, `migrateToSandbox failed: ${(e as Error).message}`)
      return result
    }
  }

  private static resolveAttachmentPathForLocation(
    attachment: Attachment,
    oldMode: string,
    oldRootUri: string,
    context: common.UIAbilityContext
  ): string {
    const candidates: Array<string> = []
    if (oldMode === 'external' && oldRootUri.length > 0) {
      if (PreferencesUtil.getExternalViewRoot() === oldRootUri) {
        const managedItemDirs: Array<string> =
          StorageService.getManagedItemDirectories(oldRootUri, attachment.itemId)
        const expectedSuffix: string = '/' + attachment.id
        const oldRootPath: string = StorageService.uriToPath(oldRootUri)
        for (let i: number = 0; i < managedItemDirs.length; i++) {
          const relativePath: string = managedItemDirs[i]
          if (StorageService.isSafeManagedRelativePath(relativePath) &&
            (relativePath === attachment.id || relativePath.endsWith(expectedSuffix) ||
              StorageService.managedDirectoryBelongsToItem(oldRootPath, relativePath, attachment.itemId))) {
            candidates.push(StorageService.uriToPath(
              oldRootUri + '/' + relativePath + '/' + attachment.fileName
            ))
          }
        }
      }
      candidates.push(StorageService.uriToPath(
        oldRootUri + '/' + INCOMING_DIR + '/' + attachment.id + '/' + attachment.fileName
      ))
      candidates.push(StorageService.uriToPath(
        oldRootUri + '/' + TRASH_DIR + '/' + attachment.id + '/' + attachment.fileName
      ))
      candidates.push(StorageService.uriToPath(
        oldRootUri + '/' + STORAGE_DIR + '/' + attachment.id + '/' + attachment.fileName
      ))
      if (attachment.relativePath.length > 0) {
        candidates.push(StorageService.uriToPath(oldRootUri + '/' + attachment.relativePath))
      }
    }
    if (oldMode !== 'external') {
      candidates.push(context.filesDir + '/' + STORAGE_DIR + '/' + attachment.id + '/' + attachment.fileName)
      if (attachment.relativePath.length > 0) {
        candidates.push(context.filesDir + '/' + attachment.relativePath)
      }
    }

    for (let i: number = 0; i < candidates.length; i++) {
      try {
        if (fs.accessSync(candidates[i])) {
          return candidates[i]
        }
      } catch (_e) {
        // Continue searching the fallback locations.
      }
    }
    return ''
  }

  private static uniqueMigrationPath(destinationPath: string, marker: string): string {
    for (let i: number = 0; i < 100; i++) {
      const candidate: string = destinationPath + marker + Date.now().toString() + '-' + i.toString()
      try {
        if (!fs.accessSync(candidate)) return candidate
      } catch (_e) {
        return candidate
      }
    }
    throw new Error(ServiceMsg.format('ss_unique_temp_failed'))
  }

  private static rollbackMigrationFiles(
    createdPaths: Array<string>,
    replacements: Array<MigrationReplacement>
  ): void {
    for (let i: number = replacements.length - 1; i >= 0; i--) {
      try {
        StorageService.removeFileIfExists(replacements[i].destinationPath)
        if (fs.accessSync(replacements[i].backupPath)) {
          fs.moveFileSync(replacements[i].backupPath, replacements[i].destinationPath)
        }
      } catch (e) {
        hilog.error(DOMAIN, TAG,
          `Could not restore migration backup ${replacements[i].backupPath}: ${(e as Error).message}`)
      }
    }
    for (let i: number = createdPaths.length - 1; i >= 0; i--) {
      StorageService.removeFileIfExists(createdPaths[i])
    }
  }

  private static discardMigrationBackups(replacements: Array<MigrationReplacement>): void {
    for (let i: number = 0; i < replacements.length; i++) {
      if (!StorageService.removeFileIfExists(replacements[i].backupPath)) {
        hilog.warn(DOMAIN, TAG, `Could not remove migration backup ${replacements[i].backupPath}`)
      }
    }
  }

  /** Remove a wrapper only when it has no content; never traverse user data. */
  private static removeDirectoryIfEmpty(directoryPath: string): boolean {
    try {
      if (!fs.accessSync(directoryPath)) return true
      if (fs.listFileSync(directoryPath).length > 0) return false
      fs.rmdirSync(directoryPath)
      return !fs.accessSync(directoryPath)
    } catch (_e) {
      return false
    }
  }

  /** Remove one app-owned Storage tree. The selected root itself is untouched. */
  private static removeDirectoryTree(directoryPath: string): boolean {
    return StorageService.removeDirectoryTreeAtDepth(directoryPath, 0)
  }

  private static removeDirectoryTreeAtDepth(directoryPath: string, depth: number): boolean {
    try {
      if (depth > 64) {
        hilog.warn(DOMAIN, TAG, `removeDirectoryTree refused excessive depth at ${directoryPath}`)
        return false
      }
      if (!fs.accessSync(directoryPath)) {
        return true
      }
      const rootStat: fs.Stat = fs.lstatSync(directoryPath)
      if (rootStat.isSymbolicLink()) {
        hilog.warn(DOMAIN, TAG, `removeDirectoryTree refused symbolic link ${directoryPath}`)
        return false
      }
      const entries: string[] = fs.listFileSync(directoryPath)
      for (let i: number = 0; i < entries.length; i++) {
        const entryPath: string = entries[i].startsWith(directoryPath) ? entries[i] : directoryPath + '/' + entries[i]
        const stat: fs.Stat = fs.lstatSync(entryPath)
        if (stat.isSymbolicLink()) {
          hilog.warn(DOMAIN, TAG, `removeDirectoryTree refused linked entry ${entryPath}`)
          return false
        }
        if (stat.isDirectory()) {
          if (!StorageService.removeDirectoryTreeAtDepth(entryPath, depth + 1)) {
            return false
          }
        } else {
          fs.unlinkSync(entryPath)
        }
      }
      fs.rmdirSync(directoryPath)
      return !fs.accessSync(directoryPath)
    } catch (e) {
      hilog.warn(DOMAIN, TAG, `removeDirectoryTree failed for ${directoryPath}: ${(e as Error).message}`)
      return false
    }
  }

  /** Remove only one known attachment file, then prune empty wrapper folders. */
  private static removeWrapperAttachment(
    rootPath: string,
    wrapperName: string,
    attachment: Attachment
  ): boolean {
    if (!StorageService.isValidHexId(attachment.id) || attachment.fileName.length === 0 ||
      attachment.fileName.indexOf('/') >= 0 || attachment.fileName.indexOf('\\') >= 0) return false
    const wrapperRoot: string = rootPath + '/' + wrapperName
    const attachmentDir: string = wrapperRoot + '/' + attachment.id
    const attachmentPath: string = attachmentDir + '/' + attachment.fileName
    if (!StorageService.removeFileIfExists(attachmentPath)) return false
    // Compatibility: old download staging used original.pdf before the final
    // readable name was known. Delete that exact app-owned name only.
    if (attachment.fileName !== 'original.pdf' &&
      !StorageService.removeFileIfExists(attachmentDir + '/original.pdf')) return false
    StorageService.removeDirectoryIfEmpty(attachmentDir)
    StorageService.removeDirectoryIfEmpty(wrapperRoot)
    return true
  }

  /**
   * Remove only app-generated private storage directories that no longer have
   * a database owner. This repairs interrupted imports/deletions without ever
   * touching the user-selected library root or unrelated directory names.
   */
  static async cleanupOrphanedPrivateStorage(context: common.UIAbilityContext): Promise<number> {
    const allowedNames: Set<string> = new Set<string>()
    const attachmentPageSize: number = 200
    let attachmentAfterId: string = ''
    let attachmentPage: Array<Attachment> =
      await DBHelper.queryAllAttachmentsAfterId(attachmentAfterId, attachmentPageSize)
    while (attachmentPage.length > 0) {
      for (let i: number = 0; i < attachmentPage.length; i++) {
        allowedNames.add(attachmentPage[i].id)
        if (StorageService.isExternalStorage()) {
          const externalPath: string = StorageService.resolveExternalAttachmentPath(attachmentPage[i])
          if (externalPath.length > 0) {
            try {
              const externalSize: number = fs.statSync(externalPath).size
              if (externalSize > 0 &&
                (attachmentPage[i].fileSize <= 0 || externalSize === attachmentPage[i].fileSize)) {
                await StorageService.removePrivateAttachmentCopy(attachmentPage[i], context)
              }
            } catch (_e) {
              // Preserve the private fallback unless the external copy is verified.
            }
          }
        }
      }
      attachmentAfterId = attachmentPage[attachmentPage.length - 1].id
      attachmentPage = await DBHelper.queryAllAttachmentsAfterId(attachmentAfterId, attachmentPageSize)
      await StorageService.yieldToUi()
    }
    const itemIds: Array<number> = await DBHelper.queryAllLiteratureItemIds()
    for (let i: number = 0; i < itemIds.length; i++) {
      allowedNames.add('item-' + itemIds[i].toString().padStart(8, '0'))
    }

    const storageDir: string = StorageService.getSandboxStorageDir(context)
    let removed: number = 0
    try {
      if (!fs.accessSync(storageDir)) {
        return 0
      }
      const names: Array<string> = fs.listFileSync(storageDir)
      for (let i: number = 0; i < names.length; i++) {
        const name: string = names[i].startsWith(storageDir) ?
          names[i].substring(storageDir.length + 1) : names[i]
        const isGeneratedName: boolean = /^[0-9a-fA-F]{8}$/.test(name) ||
          /^item-[0-9]{8}$/.test(name) || name.startsWith('temp_')
        if (isGeneratedName && !allowedNames.has(name) &&
          StorageService.removeDirectoryTree(storageDir + '/' + name)) {
          removed++
        }
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, `cleanupOrphanedPrivateStorage failed: ${(e as Error).message}`)
    }
    if (removed > 0) {
      hilog.info(DOMAIN, TAG, `Removed ${removed} orphaned private storage directories`)
    }
    return removed
  }

  /**
   * Resolve file path using hexId — queries DB for the primary attachment.
   * Returns the file path string, or '' on failure.
   */
  static async resolvePathByHexId(hexId: string, context: common.UIAbilityContext): Promise<string> {
    const attachment: Attachment | null = await DBHelper.queryAttachmentById(hexId)
    if (attachment === null) {
      return ''
    }
    return StorageService.resolveAttachmentPath(attachment, context)
  }

  /**
   * Resolve file path for an item's primary PDF attachment.
   * Returns the file path string, or '' if no attachment found.
   */
  static async resolvePathByItemId(itemId: number, context: common.UIAbilityContext): Promise<string> {
    const attachment: Attachment | null = await DBHelper.queryPrimaryAttachment(itemId)
    if (attachment === null) {
      return ''
    }
    return StorageService.resolveAttachmentPath(attachment, context)
  }

  /**
   * Delete all files for an item's attachments from storage.
   * Called before deleting the item from DB.
   */
  static async deleteItemFiles(itemId: number, context: common.UIAbilityContext): Promise<boolean> {
    if (StorageService.isExternalStorage() && !StorageService.externalPermissionHealthy) {
      hilog.warn(DOMAIN, TAG, `deleteItemFiles refused while external permission is unavailable: ${itemId}`)
      return false
    }
    const attachments: Array<Attachment> = await DBHelper.queryAttachmentsByItemId(itemId)
    let success: boolean = true
    for (let i: number = 0; i < attachments.length; i++) {
      const attachment: Attachment = attachments[i]
      if (!await StorageService.deleteAttachmentFiles(attachment, context)) success = false
    }
    if (!StorageService.deleteManagedExternalItemDirectories(itemId)) success = false
    const metadataOnlyDir: string = context.filesDir + '/' + STORAGE_DIR +
      '/item-' + itemId.toString().padStart(8, '0')
    if (!StorageService.removeDirectoryTree(metadataOnlyDir)) success = false
    return success
  }

  /**
   * Delete the file(s) for a single attachment from storage.
   */
  static async deleteAttachmentFiles(attachment: Attachment, context: common.UIAbilityContext): Promise<boolean> {
    if (StorageService.isExternalStorage() && !StorageService.externalPermissionHealthy) {
      hilog.warn(DOMAIN, TAG,
        `deleteAttachmentFiles refused while external permission is unavailable: ${attachment.id}`)
      return false
    }
    let success: boolean = true
    try {
      const siblingAttachments: Array<Attachment> = await DBHelper.queryAttachmentsByItemId(attachment.itemId)
      let sharesManagedFile: boolean = false
      for (let i: number = 0; i < siblingAttachments.length; i++) {
        const sibling: Attachment = siblingAttachments[i]
        if (sibling.id !== attachment.id && sibling.fileName === attachment.fileName) {
          sharesManagedFile = true
          break
        }
      }
      if (!sharesManagedFile && !StorageService.deleteManagedExternalAttachmentCopies(attachment)) {
        success = false
      }
      const folderUri: string = PreferencesUtil.getStorageUri()
      // Only operate on the configured external root while its permission is
      // known healthy. In sandbox mode a stale remembered URI must never make
      // an ordinary delete reach outside application-private storage.
      if (StorageService.isExternalStorage() && StorageService.externalPermissionHealthy &&
        folderUri.length > 0) {
        const externalRootPath: string = StorageService.uriToPath(
          StorageService.normalizeFolderUri(folderUri))
        if (!StorageService.externalWrapperCollidesWithManagedItem(
          folderUri, INCOMING_DIR, attachment) &&
          !StorageService.removeWrapperAttachment(externalRootPath, INCOMING_DIR, attachment)) success = false
        if (!StorageService.externalWrapperCollidesWithManagedItem(
          folderUri, TRASH_DIR, attachment) &&
          !StorageService.removeWrapperAttachment(externalRootPath, TRASH_DIR, attachment)) success = false
        // Compatibility cleanup for the previous external wrapper layout.
        const hexDirUri: string = folderUri + '/' + STORAGE_DIR + '/' + attachment.id
        const legacyWrapperCollidesWithCategory: boolean =
          StorageService.externalWrapperCollidesWithManagedItem(folderUri, STORAGE_DIR, attachment)
        if (!legacyWrapperCollidesWithCategory) {
          if (StorageService.removeWrapperAttachment(externalRootPath, STORAGE_DIR, attachment)) {
            hilog.info(DOMAIN, TAG, `deleteAttachmentFiles: removed external dir ${hexDirUri}`)
          } else {
            success = false
          }
        }
      }

      const hexDir: string = context.filesDir + '/' + STORAGE_DIR + '/' + attachment.id
      try {
        if (fs.accessSync(hexDir)) {
          const files: string[] = fs.listFileSync(hexDir)
          for (let i: number = 0; i < files.length; i++) {
            const entryPath: string = files[i].indexOf(hexDir) === 0 ? files[i] : hexDir + '/' + files[i]
            fs.unlinkSync(entryPath)
          }
          fs.rmdirSync(hexDir)
          hilog.info(DOMAIN, TAG, `deleteAttachmentFiles: removed sandbox dir ${hexDir}`)
        }
      } catch (_e) {
        success = false
      }
    } catch (e) {
      hilog.error(DOMAIN, TAG, `deleteAttachmentFiles failed: ${(e as BusinessError).message}`)
      return false
    }
    return success
  }

  /**
   * Open the containing folder of a file in system file manager.
   * If using external storage, opens the folder in system file manager.
   * If using sandbox, opens the file with system viewer.
   */
  static async openContainingFolder(filePath: string, context: common.UIAbilityContext): Promise<void> {
    const lastSlash: number = filePath.lastIndexOf('/')
    if (lastSlash > 0) {
      const parentUri: string = filePath.substring(0, lastSlash)
      StorageService.openFolderInFileManager(parentUri, context)
    }
  }

  /**
   * Open a folder URI through the system file manager's directory deep link.
   * Passing a bare file URI to startAbility is ambiguous and can be matched by
   * unrelated apps (for example Calendar).
   */
  static openFolderInFileManager(folderUri: string, context: common.UIAbilityContext): void {
    try {
      context.openLink('filemanager://openDirectory', {
        parameters: {
          'fileUri': folderUri
        }
      }).then(() => {
        hilog.info(DOMAIN, TAG, 'openFolderInFileManager: started')
      }).catch((err: BusinessError) => {
        hilog.error(DOMAIN, TAG, `openFolderInFileManager failed: ${err.message}`)
      })
    } catch (e) {
      hilog.error(DOMAIN, TAG, `openFolderInFileManager exception: ${(e as Error).message}`)
    }
  }

  /** Open a relative, absolute, or URI PDF path with the system viewer. */
  static openFileWithSystem(pathOrUri: string, context: common.UIAbilityContext): void {
    try {
      let uri: string = pathOrUri
      if (pathOrUri.indexOf('://') < 0) {
        const isAbsolute: boolean = pathOrUri.startsWith('/') ||
          (pathOrUri.length > 2 && pathOrUri.substring(1, 2) === ':')
        const fullPath: string = isAbsolute ? pathOrUri : context.filesDir + '/' + pathOrUri
        uri = fileUri.getUriFromPath(fullPath)
      }
      const want: Want = {
        uri: uri,
        type: 'application/pdf',
        flags: wantConstant.Flags.FLAG_AUTH_READ_URI_PERMISSION | wantConstant.Flags.FLAG_AUTH_WRITE_URI_PERMISSION
      }
      context.startAbility(want).then(() => {
        hilog.info(DOMAIN, TAG, 'openFileWithSystem: started')
      }).catch((err: BusinessError) => {
        hilog.error(DOMAIN, TAG, `openFileWithSystem failed: ${err.message}`)
      })
    } catch (e) {
      hilog.error(DOMAIN, TAG, `openFileWithSystem exception: ${(e as Error).message}`)
    }
  }

  /**
   * Extract file name from a URI path
   */
  static getFileNameFromUri(uri: string): string {
    const lastSlash: number = uri.lastIndexOf('/')
    if (lastSlash >= 0 && lastSlash < uri.length - 1) {
      return uri.substring(lastSlash + 1)
    }
    return uri
  }
}
