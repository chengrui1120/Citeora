import fs from '@ohos.file.fs'
import { common } from '@kit.AbilityKit'
import { hilog } from '@kit.PerformanceAnalysisKit'
import { DBHelper } from '../model/DBHelper'
import { PreferencesUtil } from './PreferencesUtil'

const DOMAIN: number = 0xA000
const TAG: string = 'PdfTextCache'
const DIR_NAME: string = 'citeora-pdf-text'

/**
 * Per-article extracted PDF text cache.
 *
 * Full papers are far too large for Preferences (which loads every key into
 * memory at startup), so the text lives in one file per article under
 * cacheDir. Reads fall back to the legacy `pdfText_<id>` preference key and
 * migrate it into a file, so upgrades lose no already-extracted text.
 */
export class PdfTextCache {
  private static epochs: Map<number, number> = new Map<number, number>()

  static epoch(articleId: number): number {
    return PdfTextCache.epochs.get(articleId) ?? 0
  }

  /** Invoked inside the primary-switch transaction. A failed switch can
   * cause a cache miss, but a successful one must never serve the old text. */
  static invalidateVersion(context: common.UIAbilityContext, articleId: number): void {
    PdfTextCache.epochs.set(articleId, PdfTextCache.epoch(articleId) + 1)
    const path = PdfTextCache.filePath(context, articleId)
    try {
      if (fs.accessSync(path)) fs.unlinkSync(path)
      PreferencesUtil.removePdfTextCache(articleId)
      PreferencesUtil.setPdfReadPage(articleId, 1)
      if (!fs.accessSync(path) && !PreferencesUtil.getPdfTextCache(articleId)) return
    } catch (_) {
      throw new Error('无法访问旧版全文缓存，已取消切换')
    }
    throw new Error('旧版全文缓存清理失败')
  }

  private static filePath(context: common.UIAbilityContext, articleId: number): string {
    return `${context.cacheDir}/${DIR_NAME}/${articleId}.txt`
  }

  private static ensureDir(context: common.UIAbilityContext): void {
    try {
      const dir: string = `${context.cacheDir}/${DIR_NAME}`
      if (!fs.accessSync(dir)) {
        fs.mkdirSync(dir, true)
      }
    } catch (e) {
      // A racing create or an unwritable cache dir surfaces on the write
      // itself; the caller's write path reports the real error.
      hilog.warn(DOMAIN, TAG, `ensureDir failed: ${(e as Error).message}`)
    }
  }

  static async read(context: common.UIAbilityContext, articleId: number): Promise<string> {
    if (articleId <= 0) return ''
    const path: string = PdfTextCache.filePath(context, articleId)
    try {
      if (fs.accessSync(path)) {
        return fs.readTextSync(path, { offset: 0, length: Number.MAX_SAFE_INTEGER })
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, `read failed for ${articleId}: ${(e as Error).message}`)
    }
    // Legacy location: migrate the preference value into a file once, then
    // stop carrying the full text inside Preferences.
    const legacy: string = PreferencesUtil.getPdfTextCache(articleId)
    if (legacy.length > 0) {
      await PdfTextCache.write(context, articleId, legacy)
      return legacy
    }
    return ''
  }

  /**
   * Synchronous read for call sites that cannot await: file hit reads
   * directly; a miss falls back to the legacy preference value without
   * migrating it (the next extraction write performs the migration).
   */
  static readSync(context: common.UIAbilityContext, articleId: number): string {
    if (articleId <= 0) return ''
    const path: string = PdfTextCache.filePath(context, articleId)
    try {
      if (fs.accessSync(path)) {
        return fs.readTextSync(path, { offset: 0, length: Number.MAX_SAFE_INTEGER })
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, `readSync failed for ${articleId}: ${(e as Error).message}`)
    }
    return PreferencesUtil.getPdfTextCache(articleId)
  }

  private static stamp(stat: fs.Stat): string {
    if (!stat.ino || !stat.mtimeNs || !stat.ctimeNs || !stat.size) return ''
    return [String(stat.ino), String(stat.size), String(stat.mtimeNs), String(stat.ctimeNs)].join(':')
  }

  // Pair a reader's exact PDF version with the text file that it wrote.
  // A cache purge or overwrite is a miss, even at the same article path.
  static async matches(context: common.UIAbilityContext, articleId: number, epoch: number, stamp: string): Promise<boolean> {
    if (!stamp || epoch !== PdfTextCache.epoch(articleId)) return false
    try {
      const current = await fs.stat(PdfTextCache.filePath(context, articleId))
      return epoch === PdfTextCache.epoch(articleId) && PdfTextCache.stamp(current) === stamp
    } catch (_missing) {
      return false
    }
  }

  static async write(context: common.UIAbilityContext, articleId: number, text: string, epoch?: number): Promise<void> {
    PdfTextCache.writeStamped(context, articleId, text, epoch)
  }

  // writeSync counts UTF-8 bytes, while string.length counts UTF-16 units.
  private static utf8Length(text: string): number {
    let bytes = 0
    for (let i = 0; i < text.length; i++) {
      const code = text.charCodeAt(i)
      if (code < 0x80) bytes++
      else if (code < 0x800) bytes += 2
      else if (code >= 0xd800 && code <= 0xdbff &&
        text.charCodeAt(i + 1) >= 0xdc00 && text.charCodeAt(i + 1) <= 0xdfff) {
        bytes += 4
        i++
      } else bytes += 3
    }
    return bytes
  }

  static writeStamped(context: common.UIAbilityContext, articleId: number, text: string, epoch?: number): string {
    if (epoch !== undefined && epoch !== PdfTextCache.epoch(articleId)) return ''
    if (articleId <= 0 || text.length === 0) return ''
    let stamp = ''
    let pending = ''
    try {
      PdfTextCache.ensureDir(context)
      const path: string = PdfTextCache.filePath(context, articleId)
      // Preserve the previous complete text until a replacement has closed.
      const target = fs.accessSync(path) ? path + '.pending-' + Math.random().toString(36).slice(2) : path
      const file: fs.File = fs.openSync(target,
        fs.OpenMode.WRITE_ONLY | fs.OpenMode.CREATE | fs.OpenMode.TRUNC | fs.OpenMode.NOFOLLOW)
      pending = target
      try {
        const written = fs.writeSync(file.fd, text)
        if (written < PdfTextCache.utf8Length(text)) throw new Error('Incomplete PDF text cache write')
      } finally {
        fs.closeSync(file.fd)
      }
      if (target !== path) fs.renameSync(target, path)
      pending = ''
      try {
        // Rename can change ctime. Stamp the published file, not the temporary one.
        stamp = PdfTextCache.stamp(fs.statSync(path))
      } catch (_noStamp) {
      }
      PreferencesUtil.removePdfTextCache(articleId)
      return stamp
    } catch (e) {
      hilog.error(DOMAIN, TAG, `write failed for ${articleId}: ${(e as Error).message}`)
      return ''
    } finally {
      if (pending) {
        try { fs.unlinkSync(pending) } catch (_missing) {}
      }
    }
  }

  static async remove(context: common.UIAbilityContext, articleId: number): Promise<void> {
    if (articleId <= 0) return
    try {
      const path: string = PdfTextCache.filePath(context, articleId)
      if (fs.accessSync(path)) {
        fs.unlinkSync(path)
      }
    } catch (_e) {
    }
    PreferencesUtil.removePdfTextCache(articleId)
  }

  /**
   * Delete cache files whose article no longer exists. Wired into the trash
   * cleanup schedule so hard deletes outside TrashService (import rollbacks,
   * transfer overwrites) cannot leak cache files indefinitely.
   */
  static async pruneOrphans(context: common.UIAbilityContext): Promise<number> {
    const dir: string = `${context.cacheDir}/${DIR_NAME}`
    let removed: number = 0
    try {
      if (!fs.accessSync(dir)) return 0
      const validIds: Set<number> = new Set<number>(
        await DBHelper.queryAllLiteratureItemIds())
      const names: Array<string> = fs.listFileSync(dir)
      for (let i: number = 0; i < names.length; i++) {
        const name: string = names[i]
        if (!name.endsWith('.txt')) continue
        const id: number = parseInt(name.substring(0, name.length - 4), 10)
        if (isNaN(id) || validIds.has(id)) continue
        try {
          fs.unlinkSync(`${dir}/${name}`)
          removed++
        } catch (_e) {
        }
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, `pruneOrphans failed: ${(e as Error).message}`)
    }
    return removed
  }
}
