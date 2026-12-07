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

  static async write(context: common.UIAbilityContext, articleId: number, text: string): Promise<void> {
    if (articleId <= 0 || text.length === 0) return
    try {
      PdfTextCache.ensureDir(context)
      const path: string = PdfTextCache.filePath(context, articleId)
      const file: fs.File = fs.openSync(path,
        fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC)
      try {
        fs.writeSync(file.fd, text)
      } finally {
        fs.closeSync(file.fd)
      }
      PreferencesUtil.removePdfTextCache(articleId)
    } catch (e) {
      hilog.error(DOMAIN, TAG, `write failed for ${articleId}: ${(e as Error).message}`)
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
