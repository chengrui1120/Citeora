import { common } from '@kit.AbilityKit'
import { fileIo as fs, picker } from '@kit.CoreFileKit'
import { Attachment } from '../model/Attachment'
import { DBHelper } from '../model/DBHelper'
import { LiteratureItem } from '../model/LiteratureItem'
import { ManualPdfImportService } from './ManualPdfImportService'
import { StorageService } from './StorageService'

export type PdfExportResult = 'saved' | 'cancelled' | 'missing' | 'invalid' | 'changed' | 'exists' | 'failed'

/** Save an independent copy of the clicked paper's local primary PDF. */
export class PdfExportService {
  private static suggestedName(title: string, id: number): string {
    // Leave space for a suffix added by the picker, even on a UTF-8 volume.
    const stem = title.replace(/[\x00-\x1f\x7f\u202a-\u202e\u2066-\u2069]/g, ' ')
      .replace(/(?:\.pdf)+[ .]*$/i, '').replace(/^[ .]+|[ .]+$/g, '')
      .substring(0, 78).replace(/[\uD800-\uDBFF]$/, '')
    const name = StorageService.buildPdfFileName(stem || 'Citeora-' + id)
    return /^(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])\./i.test(name) ? '_' + name : name
  }

  private static async locate(item: LiteratureItem, primary: Attachment | null,
    context: common.UIAbilityContext): Promise<string> {
    if (primary) {
      if (primary.itemId !== item.id || !primary.isPrimary || !primary.id || !primary.fileName ||
        /[\\/]/.test(primary.id + primary.fileName) || primary.id === '.' || primary.id === '..' ||
        primary.fileName === '.' || primary.fileName === '..') return ''
      const path = await StorageService.resolveReaderAttachmentPath(primary, context, new Set<string>(), item.filePath)
      if (path) return path
    }
    // A legacy path may still be the only copy. Resolve it with the owner
    // and primary ID so a supplemental file cannot stand in for the PDF.
    return StorageService.resolveLegacyFilePath(item.filePath, context, primary?.id ?? '', false, item.id)
  }

  static async save(id: number, added: number, context: common.UIAbilityContext, canPick: () => boolean,
    onCopy: () => void): Promise<PdfExportResult> {
    try {
      const item = await DBHelper.queryActiveLiteratureItemById(id)
      if (!item || item.dateAdded !== added) return 'changed'
      const primary = await DBHelper.queryPrimaryAttachment(id)
      const source = await PdfExportService.locate(item, primary, context)
      if (!source) return 'missing'
      const before = await fs.stat(source)
      if (!before.isFile() || !StorageService.hasPdfEnvelope(source)) return 'invalid'
      // Check fragments without promoting one or clearing its recovery flag.
      if (!primary && (item.fileType === 'pdf-fragment-known' || (item.fileType === 'pdf-fragment' &&
        !ManualPdfImportService.isValidPdfFile(source, true, true)))) return 'invalid'
      if (!canPick()) return 'cancelled'
      const options = new picker.DocumentSaveOptions()
      options.newFileNames = [PdfExportService.suggestedName(item.title, id)]
      options.fileSuffixChoices = ['PDF (*.pdf)|.pdf']
      const files = await new picker.DocumentViewPicker(context).save(options)
      if (!files.length || !files[0]) return 'cancelled'
      const uri = files[0]
      if (StorageService.uriToPath(uri) === StorageService.uriToPath(source)) return 'exists'

      // The picker can stay open while sync, trash or PDF replacement runs.
      onCopy()
      const current = await DBHelper.queryActiveLiteratureItemById(id)
      const active = await DBHelper.queryPrimaryAttachment(id)
      if (!current || current.dateAdded !== added || active?.id !== primary?.id ||
        await PdfExportService.locate(current, active, context) !== source) return 'changed'
      const input = await fs.open(source, fs.OpenMode.READ_ONLY)
      try {
        if (!PdfExportService.sameSource(before, await fs.stat(input.fd))) return 'changed'
        // Use the granted URI directly. Never truncate an existing file, even
        // if the picker returns the original PDF through another URI.
        const out = await fs.open(uri, fs.OpenMode.READ_WRITE)
        try {
          const target = await fs.stat(out.fd)
          if (!target.isFile() || target.size !== 0 || (target.ino && target.ino === before.ino)) return 'exists'
          return await PdfExportService.copy(input.fd, out.fd, before)
        } finally {
          await fs.close(out.fd)
        }
      } finally {
        await fs.close(input.fd)
      }
    } catch (_unavailable) {
      return 'failed'
    }
  }

  private static sameSource(before: fs.Stat, current: fs.Stat): boolean {
    // A cloud edit may replace bytes in place within one clock second.
    try {
      return ManualPdfImportService.sameSnapshot(before, current) &&
        before.mtimeNs === current.mtimeNs && before.ctimeNs === current.ctimeNs
    } catch (_cannotVerify) {
      return false
    }
  }

  private static async copy(input: number, out: number, before: fs.Stat): Promise<PdfExportResult> {
    const buffer = new ArrayBuffer(Math.min(512 * 1024, before.size))
    let total = 0
    let complete = false
    try {
      while (total < before.size) {
        const count = await fs.read(input, buffer)
        if (count <= 0 || count > buffer.byteLength || total + count > before.size) return 'changed'
        let offset = 0
        while (offset < count) {
          const bytes = offset === 0 && count === buffer.byteLength ? buffer : buffer.slice(offset, count)
          const written = await fs.write(out, bytes)
          if (written <= 0 || written > bytes.byteLength) return 'failed'
          offset += written
          total += written
        }
      }
      await fs.fsync(out)
      if (!PdfExportService.sameSource(before, await fs.stat(input))) return 'changed'
      if ((await fs.stat(out)).size !== before.size) return 'failed'
      complete = true
      return 'saved'
    } catch (_ioError) {
      return 'failed'
    } finally {
      // Only discard our own partial write on the initially empty open
      // descriptor. Do not unlink a path that may now name another file.
      if (!complete && total > 0) {
        try {
          if ((await fs.stat(out)).size === total) await fs.truncate(out, 0)
        } catch (_unavailable) {}
      }
    }
  }
}
