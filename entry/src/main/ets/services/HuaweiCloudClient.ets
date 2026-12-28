import { cloudSync, fileIo as fs, fileUri } from '@kit.CoreFileKit'
import { util } from '@kit.ArkTS'
import { BusinessError } from '@kit.BasicServicesKit'
import { hilog } from '@kit.PerformanceAnalysisKit'
import { StorageService } from './StorageService'
import {
  CloudStorageClient,
  WebDavEntry,
  WebDavListResult,
  WebDavResponse
} from './WebDavClient'

const TAG: string = 'HuaweiCloudClient'
const DOMAIN: number = 0xA000
/** Bounded wait for a lazily-materialized cloud file to finish downloading.
 * 15s (was 20s): with the 3×15s manual wait rounds the worst manual path
 * converges within the 90s budget while staying generous on slow links. */
const CACHE_WAIT_MS: number = 15000

interface RetiredFile {
  path: string
  digest: string
}
/**
 * Local-filesystem adapter for HarmonyOS application cloud file sync.
 * Every resolved path is confined to context.cloudFileDir; the operating
 * system transports these files between devices after FileSync.start().
 *
 * All file-system operations use the asynchronous fs APIs so that cloud-FUSE
 * latency never blocks the UI thread.
 */
export class HuaweiCloudClient implements CloudStorageClient {
  private readonly cloudRoot: string
  /** Paths whose download timed out recently, mapped to the timestamp of
   * the blacklisting. Entries expire after 60s — aligned with the first
   * gradient retry step (1min), so the scheduled retry genuinely retries.
   * A process-lifetime ban (the old boolean table) turned one transient
   * stall into "never readable again until the app restarts". ArkTS has no
   * `delete` operator, so cleared entries are overwritten with 0, which the
   * TTL check always treats as expired. */
  private static brokenPaths: Record<string, number> = {}
  private static retired: Map<string, RetiredFile> = new Map<string, RetiredFile>()

  constructor(cloudRoot: string) {
    this.cloudRoot = HuaweiCloudClient.trimTrailingSlash(cloudRoot)
  }

  /**
   * Race a promise against a timer: resolves with timeoutValue when ms
   * elapses first. Guards awaits that may never settle (e.g. a hung
   * CloudFileCache.start() while the daemon is unresponsive) so the sync
   * lock always returns to a runnable state instead of wedging forever.
   * Shared with CloudSyncService for its batch download queue.
   */
  static withTimeout<T>(p: Promise<T>, ms: number, timeoutValue: T): Promise<T> {
    let handle: number = -1
    const timer: Promise<T> = new Promise<T>((resolve: (v: T) => void) => {
      handle = setTimeout((): void => { resolve(timeoutValue) }, ms)
    })
    const racers: Array<Promise<T>> = [p, timer]
    return Promise.race<T>(racers).finally((): void => {
      if (handle !== -1) clearTimeout(handle)
    })
  }

  /** Async existence check for the cloud FUSE layer: accessSync false-negatives on
   * materialized files (a stat succeeds while access fails), so every gate
   * must use stat instead. */
  private async pathExists(path: string): Promise<boolean> {
    try {
      await fs.stat(path)
      return true
    } catch (e) {
      if (HuaweiCloudClient.isAbsent(e as BusinessError)) return false
      throw e as Error
    }
  }

  private static isAbsent(error: BusinessError): boolean {
    const message: string = error.message ?? ''
    return error.code === 13900002 || message.includes('ENOENT') || message.includes('No such file')
  }

  private static trimTrailingSlash(value: string): string {
    let result: string = value.trim().replace(new RegExp('\\\\', 'g'), '/')
    while (result.endsWith('/')) {
      result = result.substring(0, result.length - 1)
    }
    return result
  }

  private localPath(relativePath: string): string {
    const normalized: string = relativePath.replace(new RegExp('\\\\', 'g'), '/')
    const segments: Array<string> = normalized.split('/')
    let safeRelative: string = ''
    for (let i: number = 0; i < segments.length; i++) {
      const segment: string = segments[i].trim()
      if (segment.length === 0 || segment === '.') continue
      if (segment === '..') throw new Error('Invalid cloud path')
      safeRelative += (safeRelative.length > 0 ? '/' : '') + segment
    }
    return safeRelative.length > 0 ? this.cloudRoot + '/' + safeRelative : this.cloudRoot
  }

  /** Absolute sandbox path for a remote-relative path (batch download URIs). */
  pathFor(relativePath: string): string {
    return this.localPath(relativePath)
  }

  /**
   * True when the file exists locally with real bytes. Cloud-view listings
   * include 0-byte placeholders for undelivered content, so existence alone
   * is not "ready" — only a non-empty stat proves the content arrived.
   */
  async isMaterialized(relativePath: string): Promise<boolean> {
    try {
      return (await fs.stat(this.localPath(relativePath))).size > 0
    } catch (_e) {
      return false
    }
  }

  /**
   * The single .pdf file inside a mirror content folder, under whatever name
   * the daemon actually delivered it. Long file names get TRUNCATED by the
   * delivery layer, so probing the full recorded name 404s even when the
   * content is right there — the sha16 folder is content-addressed, so any
   * .pdf inside it is the file.
   */
  async findPdfInFolder(folderRelativePath: string): Promise<string> {
    try {
      const names: Array<string> = await fs.listFile(this.localPath(folderRelativePath))
      hilog.info(DOMAIN, TAG, `findPdfInFolder '${folderRelativePath}': ` +
        `${names.length.toString()} entries`)
      for (let i: number = 0; i < names.length; i++) {
        if (names[i].toLowerCase().endsWith('.pdf')) {
          hilog.info(DOMAIN, TAG, `findPdfInFolder hit: ${names[i].substring(0, 60)}`)
          return folderRelativePath + '/' + names[i]
        }
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG,
        `findPdfInFolder '${folderRelativePath}' failed: ${(e as Error).message}`)
    }
    return ''
  }

  private response(status: number, ok: boolean): WebDavResponse {
    const result: WebDavResponse = new WebDavResponse()
    result.status = status
    result.ok = ok
    return result
  }

  /** Include the inode and sub-second modification time when the mount
   * exposes them. Two daemon revisions can have the same size and second. */
  private static async etagOf(path: string | number): Promise<string> {
    try {
      const stat: fs.Stat = await fs.stat(path)
      const modified: string = stat.mtimeNs?.toString() ?? stat.mtime.toString()
      const inode: string = stat.ino !== undefined ? '-' + stat.ino.toString() : ''
      return '"' + stat.size.toString() + '-' + modified + inode + '"'
    } catch (e) {
      // Only an absent file can satisfy a conditional create.
      if (HuaweiCloudClient.isAbsent(e as BusinessError)) return ''
      throw e as Error
    }
  }

  private parentPath(path: string): string {
    const slash: number = path.lastIndexOf('/')
    return slash > 0 ? path.substring(0, slash) : this.cloudRoot
  }

  /**
   * Create every missing directory level below the cloud root. The daemon
   * sometimes materializes a directory name as a file placeholder; such an
   * entry is removed so the real directory can exist.
   */
  private async ensureDirRecursive(dir: string): Promise<void> {
    if (dir.length <= this.cloudRoot.length) return
    const relative: string = dir.substring(this.cloudRoot.length + 1)
    const segments: Array<string> = relative.split('/')
    let cumulative: string = this.cloudRoot
    for (let i: number = 0; i < segments.length; i++) {
      const segment: string = segments[i].trim()
      if (segment.length === 0) continue
      cumulative = cumulative + '/' + segment
      let isDir: boolean = false
      try {
        isDir = (await fs.stat(cumulative)).isDirectory()
      } catch (_e) {
        isDir = false
      }
      if (isDir) continue
      // Before mkdir, check if the daemon is still reconciling this path
      // (stat succeeded but isDirectory=false means a file placeholder from
      // the daemon).  Remove the placeholder so mkdir can succeed, but do
      // NOT mkdir if the entry vanished mid-reconciliation — wait briefly
      // and re-check to avoid creating a Citeora(1) conflict directory.
      let placeholder: boolean = false
      try {
        placeholder = !(await fs.stat(cumulative)).isDirectory()
      } catch (_statErr) {
        placeholder = false
      }
      if (placeholder) {
        try {
          await fs.unlink(cumulative)
        } catch (_unlinkError) {
        }
      } else {
        // Entry does not exist yet.  On a cloud FUSE mount the daemon may
        // be delivering this directory right now — writing to it before the
        // daemon finishes creates conflict copies (Citeora alongside Citeora(1)).
        // Brief pause then re-check: if the daemon created it, skip mkdir.
        await HuaweiCloudClient.sleep(500)
        try {
          if ((await fs.stat(cumulative)).isDirectory()) continue
        } catch (_recheckErr) {
        }
      }
      try {
        await fs.mkdir(cumulative, false)
      } catch (_mkdirError) {
        // mkdir can fail when the daemon just created this directory;
        // re-verify before giving up.
        try {
          if ((await fs.stat(cumulative)).isDirectory()) continue
        } catch (_recheckErr2) {
        }
      }
    }
  }

  private async ensureParent(path: string): Promise<void> {
    await this.ensureDirRecursive(this.parentPath(path))
  }

  /**
   * True when the file holds real, readable bytes. The cloud mount materializes
   * entries lazily after a reinstall: a placeholder passes access/stat but
   * cannot be opened (or reads as empty), so existence alone proves nothing.
   */
  private async materialized(path: string): Promise<boolean> {
    let file: fs.File | undefined = undefined
    try {
      if ((await fs.stat(path)).size <= 0) return false
      file = await fs.open(path, fs.OpenMode.READ_ONLY)
      return true
    } catch (_e) {
      return false
    } finally {
      if (file !== undefined) {
        try {
          await fs.close(file)
        } catch (_closeError) {
        }
      }
    }
  }

  /**
   * Make sure the bytes of a cloud file are really on this device before a
   * read. CloudFileCache.start() only ENQUEUES the download — completion is
   * reported later — so wait (bounded) for the file to materialize instead of
   * reading an empty placeholder. Every app file is non-empty by design, so a
   * still-empty file after the wait means the download failed.
   */
  private async ensureCached(path: string): Promise<void> {
    try {
      if ((await fs.stat(path)).isDirectory()) return
    } catch (_e) {
      // The sync daemon removes and re-creates placeholder entries while it
      // reconciles; treat a vanished entry as "nothing to download" and let
      // the caller's next existence check decide absence.
      return
    }
    if (await this.materialized(path)) {
      // Recovered (or the daemon fixed it) — allow future download attempts.
      // 0 is "always expired" under the TTL check below (no delete in ArkTS).
      HuaweiCloudClient.brokenPaths[path] = 0
      return
    }
    // 60s TTL blacklist: fast-fail while the entry is fresh (one 20s-class
    // wait per path per window), but never ban a path for the process
    // lifetime — the 1-minute gradient retry must find it eligible again.
    const blacklistedAt: number | undefined = HuaweiCloudClient.brokenPaths[path]
    if (blacklistedAt !== undefined && blacklistedAt > 0 &&
      Date.now() - blacklistedAt < 60000) {
      throw new Error('cloud file not materialized: ' +
        path.substring(this.cloudRoot.length + 1))
    }
    const cache: cloudSync.CloudFileCache = new cloudSync.CloudFileCache()
    const uri: string = fileUri.getUriFromPath(path)
    let queued: boolean = false
    try {
      // start() only ENQUEUES and normally settles in milliseconds; a hung
      // call used to hold the sync lock forever. Race it against a hard 10s
      // timeout and treat a timeout like a refused enqueue (grace window).
      queued = await HuaweiCloudClient.withTimeout<boolean>(
        cache.start(uri).then((): boolean => true), 10000, false)
      if (!queued) {
        hilog.warn(DOMAIN, TAG, `cache start timed out after 10s: ${path}`)
      }
    } catch (startError) {
      // The daemon refused the download outright (unknown entry, service
      // hiccup): a long wait is pointless. Leave a short grace window in case
      // the entry materializes anyway.
      hilog.info(DOMAIN, TAG, `cache start deferred: ${(startError as Error).message}`)
    }
    const deadline: number = Date.now() + (queued ? CACHE_WAIT_MS : 3000)
    while (Date.now() < deadline) {
      if (await this.materialized(path)) return
      await HuaweiCloudClient.sleep(250)
    }
    hilog.warn(DOMAIN, TAG, `cloud file did not materialize: ${path}`)
    HuaweiCloudClient.brokenPaths[path] = Date.now()
    throw new Error('cloud file not materialized: ' +
      path.substring(this.cloudRoot.length + 1))
  }

  /**
   * Second chance for entries that have no local placeholder at all: the
   * sync daemon may still know the remote file and can fetch it on demand.
   * Cheap when the daemon is unaware of the path (immediate rejection);
   * bounded wait when it accepts the download.
   */
  private async tryForceMaterialize(target: string): Promise<boolean> {
    const lastSlash: number = target.lastIndexOf('/')
    const lastSegment: string = lastSlash >= 0 ? target.substring(lastSlash + 1) : target
    if (lastSegment.indexOf('.') <= 0) return false
    const cache: cloudSync.CloudFileCache = new cloudSync.CloudFileCache()
    try {
      const queued: boolean = await HuaweiCloudClient.withTimeout<boolean>(
        cache.start(fileUri.getUriFromPath(target)).then((): boolean => true), 10000, false)
      if (!queued) throw new Error('Cloud cache start timed out')
    } catch (e) {
      if ((e as Error).message === 'Cloud cache start timed out') throw e as Error
      hilog.info(DOMAIN, TAG, `force materialize rejected: ${(e as Error).message}`)
      return false
    }
    const deadline: number = Date.now() + CACHE_WAIT_MS
    while (Date.now() < deadline) {
      if (await this.materialized(target)) return true
      await HuaweiCloudClient.sleep(250)
    }
    return await this.materialized(target)
  }

  private async readBuffer(path: string): Promise<ArrayBuffer> {
    try {
      const size: number = (await fs.stat(path)).size
      const buffer: ArrayBuffer = new ArrayBuffer(size)
      const file: fs.File = await fs.open(path, fs.OpenMode.READ_ONLY)
      try {
        if (size > 0 && await fs.read(file.fd, buffer) !== size) throw new Error('Incomplete cloud read')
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

  private static sleep(ms: number): Promise<void> {
    return new Promise<void>((resolve: () => void) => setTimeout(resolve, ms))
  }

  /**
   * Write bytes so the file either fully replaces the previous revision or
   * leaves it untouched: write a temp sibling, then rename over the target.
   * The cloud FUSE mount occasionally refuses the replace-rename while the
   * system sync daemon still holds the previous revision for upload (EINVAL),
   * rejects fsync outright, and during reconciliation rounds may even remove
   * the parent directory for a moment — so every phase is retried with a
   * guaranteed parent, ending in an in-place create-write.
   */
  private async writeAtomic(path: string, data: ArrayBuffer, expectedEtag?: string,
    expectedDigest?: string): Promise<string> {
    await this.ensureParent(path)
    // Keep sibling names short even for a filename close to NAME_MAX.
    const tempPath: string = path.substring(0, path.lastIndexOf('/') + 1) + '.' +
      Date.now().toString() + '-' + Math.floor(Math.random() * 1000000000).toString() + '.citeora-tmp'
    let lastError: Error = new Error('write not attempted')
    for (let round: number = 0; round < 3; round++) {
      try {
        await this.ensureParent(tempPath)
        try {
          if (await this.pathExists(tempPath)) await fs.unlink(tempPath)
        } catch (cleanupError) {
          hilog.warn(DOMAIN, TAG, `writeAtomic: temp cleanup failed: ${(cleanupError as Error).message}`)
        }
        let file: fs.File | undefined = undefined
        for (let openAttempt: number = 0; file === undefined && openAttempt < 3; openAttempt++) {
          try {
            file = await fs.open(tempPath,
              fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC)
          } catch (openError) {
            hilog.warn(DOMAIN, TAG,
              `writeAtomic: temp open attempt ${openAttempt} failed: ${(openError as Error).message}`)
            // A stale entry — sometimes materialized by the daemon as a
            // directory placeholder — blocks the create. Remove either kind.
            try {
              if (await this.pathExists(tempPath)) {
                try {
                  await fs.unlink(tempPath)
                } catch (_unlinkError) {
                  try {
                    await fs.rmdir(tempPath)
                  } catch (_rmdirError) {
                  }
                }
              }
            } catch (_cleanupError) {
            }
            await HuaweiCloudClient.sleep(300)
          }
        }
        if (file === undefined) {
          throw new Error('cloud temp write failed: ' +
            tempPath.substring(this.cloudRoot.length + 1))
        }
        try {
          if (data.byteLength > 0 && await fs.write(file.fd, data) !== data.byteLength) {
            throw new Error('Incomplete cloud write')
          }
          try {
            await fs.fsync(file.fd)
          } catch (syncError) {
            // Durability on the cloud mount is owned by the sync daemon, so a
            // rejected fsync must not fail the whole write.
            hilog.warn(DOMAIN, TAG, `writeAtomic: fsync skipped: ${(syncError as Error).message}`)
          }
        } finally {
          try {
            await fs.close(file)
          } catch (_closeError) {
          }
        }
        // Keep the staged revision for the receipt. Reading the target tag
        // after rename could acknowledge a newer daemon revision unseen.
        const staged: string = await HuaweiCloudClient.etagOf(tempPath)
        if (!staged) throw new Error('Cloud ZIP revision changed')
        if (expectedDigest !== undefined && expectedEtag !== undefined) {
          await this.commitGuardedFile(path, tempPath, expectedEtag, expectedDigest)
          return staged
        }
        for (let attempt: number = 0; ; attempt++) {
          // The daemon may deliver a different ZIP while the temp file is being
          // written. Recheck before every rename and never unlink a guarded target.
          if (expectedEtag !== undefined && await HuaweiCloudClient.etagOf(path) !== expectedEtag) {
            throw new Error('Cloud ZIP revision changed')
          }
          try {
            await fs.rename(tempPath, path)
            return staged
          } catch (renameError) {
            hilog.warn(DOMAIN, TAG,
              `writeAtomic: rename attempt ${attempt} on ${path} failed: ${(renameError as Error).message}`)
            if (attempt >= 1) {
              if (expectedEtag !== undefined) throw renameError as Error
              // The cloud mount refuses rename-over and refuses rewrite-opens
              // on cloud-managed entries it is still reconciling. Replace by
              // deletion instead: drop the old entry, recreate from the temp
              // file, and fall back to a direct create-write.
              try {
                if (await this.pathExists(path)) await fs.unlink(path)
              } catch (unlinkError) {
                hilog.warn(DOMAIN, TAG,
                  `writeAtomic: unlink stale entry failed: ${(unlinkError as Error).message}`)
              }
              await this.ensureParent(path)
              try {
                await fs.rename(tempPath, path)
                return staged
              } catch (recreateError) {
                hilog.warn(DOMAIN, TAG,
                  `writeAtomic: rename after unlink failed: ${(recreateError as Error).message}`)
              }
              let direct: fs.File | undefined = undefined
              for (let openAttempt: number = 0; direct === undefined && openAttempt < 3; openAttempt++) {
                try {
                  direct = await fs.open(path,
                    fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC)
                } catch (openError) {
                  hilog.warn(DOMAIN, TAG,
                    `writeAtomic: direct open attempt ${openAttempt} failed: ${(openError as Error).message}`)
                  await HuaweiCloudClient.sleep(500)
                  await this.ensureParent(path)
                }
              }
              if (direct === undefined) {
                throw new Error('cloud write failed: ' + path.substring(this.cloudRoot.length + 1))
              }
              let directTag: string = ''
              try {
                if (data.byteLength > 0 && await fs.write(direct.fd, data) !== data.byteLength) {
                  throw new Error('Incomplete cloud write')
                }
                // The path can already refer to a daemon replacement.
                // Use the open descriptor of the bytes we wrote.
                directTag = await HuaweiCloudClient.etagOf(direct.fd)
                if (!directTag) throw new Error('Cloud ZIP revision changed')
              } finally {
                try {
                  await fs.close(direct)
                } catch (_closeError) {
                }
              }
              try {
                await fs.unlink(tempPath)
              } catch (_cleanupError) {
              }
              return directTag
            }
            await HuaweiCloudClient.sleep(200)
          }
        }
      } catch (roundError) {
        lastError = roundError as Error
        // The temporary name is unique per operation. The next upload
        // cannot reclaim it if the final write attempt fails.
        if (lastError.message === 'Cloud ZIP revision changed' || round === 2) {
          try {
            await fs.unlink(tempPath)
          } catch (cleanupError) {
            if (!HuaweiCloudClient.isAbsent(cleanupError as BusinessError)) {
              hilog.warn(DOMAIN, TAG, 'Failed to remove an incomplete cloud upload')
            }
          }
          throw lastError
        }
        hilog.warn(DOMAIN, TAG,
          `writeAtomic: round ${round} on ${path} failed: ${lastError.message}`)
        await HuaweiCloudClient.sleep(600)
      }
    }
    throw lastError
  }

  /** True for transient fs errors caused by the daemon reshuffling entries,
   * or for paths that cannot exist under the current tree shape (a parent
   * materialized as a file) — both mean "not readable right now". */
  private static isFlappingError(message: string): boolean {
    return message.indexOf('No such file') >= 0 ||
      message.indexOf('ENOENT') >= 0 ||
      message.indexOf('Not a directory') >= 0 ||
      message.indexOf('ENOTDIR') >= 0
  }

  async getText(path: string): Promise<WebDavResponse | null> {
    const target: string = this.localPath(path)
    for (let attempt: number = 0; ; attempt++) {
      try {
        if (!(await this.pathExists(target))) {
          if (attempt < 1 && await this.tryForceMaterialize(target)) {
            continue
          }
          return null
        }
      } catch (e) {
        if (HuaweiCloudClient.isFlappingError((e as Error).message)) {
          return null
        }
        throw e as Error
      }
      try {
        if ((await fs.stat(target)).isDirectory()) return this.response(200, true)
        await this.ensureCached(target)
        if (!(await this.pathExists(target))) return null
        if ((await fs.stat(target)).size <= 0) {
          const empty: WebDavResponse = this.response(500, false)
          empty.errorMessage = 'cloud file is empty (download failed)'
          return empty
        }
        const result: WebDavResponse = this.response(200, true)
        result.bodyText = util.TextDecoder.create().decodeToString(new Uint8Array(await this.readBuffer(target)))
        return result
      } catch (e) {
        const message: string = (e as Error).message
        if (attempt < 1 && HuaweiCloudClient.isFlappingError(message)) {
          await HuaweiCloudClient.sleep(1500)
          continue
        }
        const result: WebDavResponse = this.response(500, false)
        result.errorMessage = message
        return result
      }
    }
  }

  async getBuffer(path: string): Promise<WebDavResponse | null> {
    const target: string = this.localPath(path)
    for (let attempt: number = 0; ; attempt++) {
      try {
        if (!(await this.pathExists(target))) {
          if (attempt < 1 && await this.tryForceMaterialize(target)) {
            continue
          }
          return null
        }
      } catch (e) {
        if (HuaweiCloudClient.isFlappingError((e as Error).message)) {
          return null
        }
        throw e as Error
      }
      try {
        await this.ensureCached(target)
        if (!(await this.pathExists(target))) return null
        if ((await fs.stat(target)).size <= 0) {
          const empty: WebDavResponse = this.response(500, false)
          empty.errorMessage = 'cloud file is empty (download failed)'
          return empty
        }
        const before: string = await HuaweiCloudClient.etagOf(target)
        const body: ArrayBuffer = await this.readBuffer(target)
        if (!before || body.byteLength === 0 || before !== await HuaweiCloudClient.etagOf(target)) {
          const conflict: WebDavResponse = this.response(412, false)
          conflict.errorMessage = 'Cloud ZIP revision changed'
          return conflict
        }
        const result: WebDavResponse = this.response(200, true)
        result.body = body
        result.headers['etag'] = before
        return result
      } catch (e) {
        const message: string = (e as Error).message
        if (attempt < 1 && HuaweiCloudClient.isFlappingError(message)) {
          await HuaweiCloudClient.sleep(1500)
          continue
        }
        const result: WebDavResponse = this.response(500, false)
        result.errorMessage = message
        return result
      }
    }
  }

  private async retryRetirement(target: string): Promise<void> {
    const pending: RetiredFile | undefined = HuaweiCloudClient.retired.get(target)
    if (!pending) return
    if (await this.pathExists(pending.path)) {
      if (await StorageService.sha256File(pending.path, true, '', false, false, { digestOnly: true }) !== pending.digest) {
        throw new Error('Cloud ZIP revision changed')
      }
      try {
        await fs.unlink(pending.path)
      } catch (e) {
        if (!HuaweiCloudClient.isAbsent(e as BusinessError)) throw e as Error
      }
    }
    HuaweiCloudClient.retired.delete(target)
  }

  // Checking the pathname and then unlinking or overwriting it races a
  // daemon replacement, even with nanosecond stat fields. Move the actual
  // predecessor aside without overwriting anything and verify its bytes.
  // Mode 1 also protects a second delivery during publication or rollback.
  private async commitGuardedFile(target: string, staged: string, etag: string, digest: string): Promise<void> {
    const previous: string = target.substring(0, target.lastIndexOf('/') + 1) + '.citeora-held-' + Date.now().toString() + '-' +
      Math.floor(Math.random() * 1000000000).toString()
    let displaced: boolean = false
    let verified: boolean = false
    try {
      await this.retryRetirement(target)
      if (await HuaweiCloudClient.etagOf(target) !== etag) throw new Error('Cloud ZIP revision changed')
      if (etag) {
        if (!digest || (await fs.stat(target)).isDirectory()) throw new Error('Cloud ZIP revision changed')
        await fs.moveFile(target, previous, 1)
        displaced = true
        if (await StorageService.sha256File(previous, true, '', false, false, { digestOnly: true }) !== digest) throw new Error('Cloud ZIP revision changed')
        verified = true
      }
      if (staged) {
        await fs.moveFile(staged, target, 1)
      } else {
        if (!displaced || await this.pathExists(target)) throw new Error('Cloud ZIP revision changed')
        // Deletion is incomplete until the displaced file is gone. Restore
        // the tracked pathname on failure so even a restart can retry.
        await fs.unlink(previous)
        return
      }
    } catch (_conflict) {
      if (displaced) {
        try {
          await fs.moveFile(previous, target, 1)
        } catch (_race) {
          if (!staged && verified) HuaweiCloudClient.retired.set(target, { path: previous, digest: digest })
          // Both versions survive if another file already owns the target.
          hilog.warn(DOMAIN, TAG, 'Concurrent delivery retained a displaced cloud file for recovery')
        }
      }
      throw new Error('Cloud ZIP revision changed')
    }
    if (displaced) {
      try {
        await fs.unlink(previous)
      } catch (_cleanupError) {
        // Never roll back over a published replacement. A later HEAD can
        // safely retry cleanup of the verified predecessor alone.
        HuaweiCloudClient.retired.set(target, { path: previous, digest: digest })
      }
    }
  }

  async putBuffer(path: string, data: ArrayBuffer, expectedEtag?: string, expectedDigest?: string): Promise<WebDavResponse> {
    try {
      const target: string = this.localPath(path)
      const staged: string = await this.writeAtomic(target, data, expectedEtag, expectedDigest)
      const cleanup: boolean = HuaweiCloudClient.retired.has(target)
      const result: WebDavResponse = this.response(cleanup ? 500 : 201, !cleanup)
      result.retirementPending = cleanup
      if (cleanup) result.errorMessage = 'Previous cloud file cleanup pending'
      result.headers['etag'] = staged
      return result
    } catch (e) {
      const result: WebDavResponse = this.response((e as Error).message === 'Cloud ZIP revision changed' ? 412 : 500, false)
      result.errorMessage = (e as Error).message
      return result
    }
  }

  async putText(path: string, text: string, expectedEtag?: string, expectedDigest?: string): Promise<WebDavResponse> {
    const bytes: Uint8Array = new util.TextEncoder().encodeInto(text)
    return this.putBuffer(path, bytes.buffer as ArrayBuffer, expectedEtag, expectedDigest)
  }

  async head(path: string): Promise<WebDavResponse | null> {
    // Only a genuine missing entry means there is no cloud backup.
    const target: string = this.localPath(path)
    await this.retryRetirement(target)
    const tag: string = await HuaweiCloudClient.etagOf(target)
    if (!tag) return null
    const result: WebDavResponse = this.response(200, true)
    result.headers['etag'] = tag
    return result
  }

  async makeCollection(path: string): Promise<WebDavResponse> {
    try {
      const target: string = this.localPath(path)
      let isDir: boolean = false
      try {
        isDir = (await fs.stat(target)).isDirectory()
      } catch (_statError) {
        isDir = false
      }
      if (isDir) return this.response(405, false)
      // The daemon may hold the name as a file placeholder (or a parent of
      // the path may be one); ensureDirRecursive clears those and creates the
      // real directory chain.
      await this.ensureDirRecursive(target)
      return this.response(201, true)
    } catch (e) {
      const result: WebDavResponse = this.response(500, false)
      result.errorMessage = (e as Error).message
      return result
    }
  }

  async listCollection(path: string): Promise<WebDavListResult> {
    const result: WebDavListResult = new WebDavListResult()
    const target: string = this.localPath(path)
    try {
      if (!(await this.pathExists(target))) {
        result.status = 404
        return result
      }
    } catch (e) {
      throw e as Error
    }
    try {
      const names: Array<string> = await fs.listFile(target)
      for (let i: number = 0; i < names.length; i++) {
        if (names[i].endsWith('.citeora-tmp')) continue
        const entry: WebDavEntry = new WebDavEntry()
        entry.name = names[i]
        try {
          entry.isCollection = (await fs.stat(target + '/' + names[i])).isDirectory()
        } catch (_statError) {
          // A child that flapped away mid-listing: surface it as a file so
          // the caller's existence checks decide what to do with it.
          entry.isCollection = false
        }
        result.entries.push(entry)
      }
      result.status = 200
      result.ok = true
    } catch (e) {
      const message: string = (e as Error).message
      if (message.indexOf('Not a directory') >= 0) {
        // The daemon materialized this "folder" as a file placeholder —
        // treat it as an empty folder instead of failing the whole scan.
        result.status = 200
        result.ok = true
        return result
      }
      result.status = 500
      result.errorMessage = message
    }
    return result
  }

  private async removeTree(path: string): Promise<void> {
    try {
      if (!path.startsWith(this.cloudRoot + '/') || !(await this.pathExists(path))) return
      if (!(await fs.stat(path)).isDirectory()) {
        await fs.unlink(path)
        return
      }
      const names: Array<string> = await fs.listFile(path)
      for (let i: number = 0; i < names.length; i++) {
        await this.removeTree(path + '/' + names[i])
      }
      await fs.rmdir(path)
    } catch (e) {
      throw e as Error
    }
  }

  /** Mirror cleanup owns only a previously verified file, never a folder. */
  async deleteFileIfMatch(path: string, etag: string, digest: string): Promise<WebDavResponse> {
    try {
      const target: string = this.localPath(path)
      if (!etag || !target.startsWith(this.cloudRoot + '/') || (await fs.stat(target)).isDirectory() ||
        await HuaweiCloudClient.etagOf(target) !== etag) return this.response(412, false)
      await this.commitGuardedFile(target, '', etag, digest)
      return this.response(204, true)
    } catch (e) {
      if ((e as Error).message === 'Cloud ZIP revision changed') return this.response(412, false)
      return this.response(HuaweiCloudClient.isAbsent(e as BusinessError) ? 404 : 500, false)
    }
  }

  async delete(path: string): Promise<WebDavResponse> {
    try {
      const target: string = this.localPath(path)
      if (!(await this.pathExists(target))) return this.response(404, false)
      await this.removeTree(target)
      return this.response(204, true)
    } catch (e) {
      hilog.warn(DOMAIN, TAG, `delete ${path} failed: ${(e as Error).message}`)
      const result: WebDavResponse = this.response(500, false)
      result.errorMessage = (e as Error).message
      return result
    }
  }

  /**
   * Maintenance: remove EVERYTHING inside the app cloud directory (the
   * directory itself is kept). The system sync daemon propagates the
   * deletions to Huawei Drive, which resets the app's cloud usage to zero —
   * the next sync then publishes one clean copy of the current library.
   * Reports progress periodically and yields between batches so the UI and
   * the sync daemon stay responsive during the (potentially long) cleanup.
   */
  async deleteAllContents(onProgress: (removed: number) => void = (_n: number): void => {}):
    Promise<void> {
    let names: Array<string> = []
    try {
      names = await fs.listFile(this.cloudRoot)
    } catch (e) {
      hilog.warn(DOMAIN, TAG, `deleteAllContents: list failed: ${(e as Error).message}`)
      return
    }
    let removed: number = 0
    for (let i: number = 0; i < names.length; i++) {
      const child: string = this.cloudRoot + '/' + names[i]
      try {
        await this.removeTree(child)
        removed++
      } catch (e) {
        hilog.warn(DOMAIN, TAG,
          `deleteAllContents: remove ${names[i]} failed: ${(e as Error).message}`)
      }
      if (i % 20 === 19) {
        onProgress(removed)
        await HuaweiCloudClient.sleep(50)
      }
    }
    onProgress(removed)
  }

  /** Names like "Study (2)" can be genuine categories. Never sweep a tree
   * or remove a differently-versioned backup merely because of its name.
   * Only an exact duplicate of a known, materialized internal object can
   * be retired, with the same conditional operation as a mirror cleanup. */
  async removeConflictCopies(): Promise<number> {
    let removed: number = 0
    for (const dir of ['Citeora/.citeora-sync', 'Citeora/attachments']) {
      let names: string[]
      try {
        names = await fs.listFile(this.localPath(dir))
      } catch (_missing) {
        continue
      }
      for (const name of names) {
        const archive = dir === 'Citeora/.citeora-sync'
        if (archive ? !/^library(?:\(\d+\))+\.citeora$/.test(name) :
          !/^[a-f0-9]{16}(?:\(\d+\))+\.zip$/.test(name)) continue
        const duplicate = dir + '/' + name
        const canonical = dir + '/' + name.replace(/\(\d+\)/g, '')
        try {
          const copy = this.localPath(duplicate)
          const source = this.localPath(canonical)
          const tag = await HuaweiCloudClient.etagOf(copy)
          const original = await HuaweiCloudClient.etagOf(source)
          if (!tag || !original) continue
          const from = await fs.stat(source)
          const to = await fs.stat(copy)
          if (!from.isFile() || !to.isFile() || from.size <= 0 || from.size !== to.size) continue
          const digest = await StorageService.sha256File(copy, true, '', false, false, { digestOnly: true })
          if (!digest || digest !== await StorageService.sha256File(source, true, '', false, false, { digestOnly: true }) ||
            original !== await HuaweiCloudClient.etagOf(source)) continue
          if ((await this.deleteFileIfMatch(duplicate, tag, digest)).ok) removed++
        } catch (_unverified) {
          // Absent, unavailable or changing files are retained.
        }
      }
    }
    return removed
  }
}
