import { common } from '@kit.AbilityKit'
import { fileIo as fs } from '@kit.CoreFileKit'
import { pdfService } from '@kit.PDFKit'
import { Attachment } from '../model/Attachment'
import { DBHelper, PdfAnnotationSnapshot, PdfVersionSwitch } from '../model/DBHelper'
import { StorageService } from './StorageService'
import { PdfTextCache } from '../utils/PdfTextCache'

interface VersionPosition {
  pageIndex: number
  rects: number[][]
}

export class PdfVersionPreview {
  title: string = ''
  previous: Attachment = new Attachment()
  incoming: Attachment = new Attachment()
  oldPages: number = 0
  pages: number = 0
  progress: number = 0
  highlights: number = 0
  marks: number = 0
  invalid: boolean = false
  path: string = ''
  baseline: PdfAnnotationSnapshot | null = null
  rows: Record<string, Object>[] = []
  moved: Record<string, Object>[] = []
  skipped: Map<string, string> = new Map<string, string>()
  cancelled: boolean = false
  scanned: boolean = false
  restoring: boolean = false
  cloud: boolean = false
  currentPage: number = 0
  otherPage: number = 0
  digest: string = ''
  previousDigest: string = ''
  otherMarks: Record<string, Object>[] = []
  otherBaseline: PdfAnnotationSnapshot | null = null
  otherInvalid: boolean = false
}

/** The attachment id identifies a concrete retained copy. Neither a file
 * name nor the article's title is a version key. */
export class PdfVersionService {
  private static pages(path: string): number {
    if (!path || !canIUse('SystemCapability.OfficeService.PDFService.Core')) return 0
    const doc = new pdfService.PdfDocument()
    try {
      if (doc.loadDocument(path) === pdfService.ParseResult.PARSE_SUCCESS) return doc.getPageCount()
    } catch (_unsupported) {
      return 0
    } finally {
      try { doc.releaseDocument() } catch (_empty) {}
    }
    return 0
  }

  // Prefer the registered identity. An externally replaced file must never
  // inherit the annotations of the file that occupied its path.
  private static async previousDigest(context: common.UIAbilityContext, file: Attachment): Promise<string> {
    if (file.promotionDigest) return file.promotionDigest
    let path: string = ''
    try {
      path = await StorageService.resolveReaderAttachmentPath(file, context, new Set<string>(), '')
    } catch (_) {
      // Offline and legacy attachments can be missing at replacement time.
      return ''
    }
    return path ? await StorageService.sha256File(path, true) : ''
  }

  static async preview(context: common.UIAbilityContext, title: string, previous: Attachment,
    next: Attachment, restoring: boolean = false): Promise<PdfVersionPreview> {
    const state = new PdfVersionPreview()
    state.title = title
    state.previous = previous
    state.incoming = next
    state.restoring = restoring
    state.previousDigest = await PdfVersionService.previousDigest(context, previous)
    if (restoring) {
      const data = await DBHelper.pdfVersionData(previous.itemId, next.id)
      if (!data || next.itemId !== previous.itemId || next.isPrimary) throw new Error('历史版本已变化')
      state.cloud = !!data.cloud
      state.otherPage = data.reading?.currentPage ?? 0
      state.otherBaseline = data.marks
      if (data.marks) {
        try {
          let raw = JSON.parse(data.marks.annotationsJson) as Object
          if (typeof raw === 'string') raw = JSON.parse(raw) as Object
          if (PdfAnnotationSnapshot.validPayload(raw)) state.otherMarks = raw as Record<string, Object>[]
          else state.otherInvalid = true
        } catch (_) { state.otherInvalid = true }
      }
      state.path = await StorageService.resolveReaderAttachmentPath(next, context, new Set<string>(), '')
      if (!state.path) throw new Error('历史版本文件不可用')
      state.digest = await StorageService.sha256File(state.path, true)
      if (!state.digest || (data.digest && state.digest !== data.digest) ||
        (next.promotionDigest && state.digest !== next.promotionDigest)) throw new Error('历史版本内容已变化')
    } else {
      state.path = StorageService.resolveIncomingFilePath(next.relativePath, context, true)
    }
    state.pages = PdfVersionService.pages(state.path)
    const reading = await DBHelper.queryPdfReadingState(previous.itemId)
    if (reading) {
      state.currentPage = reading.currentPage
      state.progress = Math.max(0, Math.min(100, reading.getProgressPercent()))
      state.oldPages = reading.totalPages
    }
    if (!state.oldPages) {
      state.oldPages = PdfVersionService.pages(StorageService.resolveAttachmentPath(previous, context))
    }
    state.baseline = await DBHelper.queryPdfAnnotationSnapshot(previous.itemId)
    if (state.baseline) {
      try {
        let raw = JSON.parse(state.baseline.annotationsJson) as Object
        if (typeof raw === 'string') raw = JSON.parse(raw) as Object
        if (PdfAnnotationSnapshot.validPayload(raw)) {
          state.rows = raw as Record<string, Object>[]
          state.marks = state.rows.length
          state.highlights = state.rows.filter((row: Record<string, Object>) => row['type'] === 'textHighlight').length
        } else state.invalid = true
      } catch (_invalid) { state.invalid = true }
    }
    return state
  }

  private static async uniqueMatch(doc: pdfService.PdfDocument, text: string,
    state: PdfVersionPreview, repeated: Set<string>): Promise<pdfService.SearchResultData | null> {
    const matches: pdfService.SearchResultData[] = []
    await doc.searchKey(text, (hits: pdfService.SearchResultData[]): boolean => {
      for (const hit of hits) {
        matches.push(hit)
        if (matches.length > 1) break
      }
      return state.cancelled || matches.length > 1
    }, { isMatchCase: true, contextStringLength: 200 })
    if (matches.length > 1) repeated.add(text)
    if (state.cancelled || matches.length !== 1 || !matches[0].rects.length ||
      !matches[0].contextString.includes(text)) return null
    return matches[0]
  }

  /** No interpolation from page numbers or old rectangles. Only a unique
   * literal hit with real document coordinates can become a new mark. */
  static async match(state: PdfVersionPreview): Promise<void> {
    if (!state.pages || state.cancelled || state.scanned) return
    const doc = new pdfService.PdfDocument()
    const result: Record<string, Object>[] = []
    const repeated = new Set<string>()
    state.skipped.clear()
    const cache: Map<string, pdfService.SearchResultData | null> = new Map<string, pdfService.SearchResultData | null>()
    try {
      if (doc.loadDocument(state.path) !== pdfService.ParseResult.PARSE_SUCCESS) throw new Error('PDF unavailable')
      const used = new Set<string>(state.otherMarks.map((entry: Record<string, Object>) => String(entry['id']).trim()))
      for (const item of state.rows) {
        const id = String(item['id']).trim()
        if (used.has(id)) {
          state.skipped.set(id, 'existing')
          continue
        }
        state.skipped.set(id, 'position')
        if (state.cancelled) return
        const note = item['type'] === 'note'
        if (!note && item['type'] !== 'textHighlight' && item['type'] !== 'underline') continue
        state.skipped.set(id, 'quote')
        const raw = note ? item['quote'] : item['text']
        if (typeof raw !== 'string') continue
        const text = raw.trim()
        if (text.length < 4 || text.length > 200) continue
        if (!cache.has(text)) cache.set(text, await PdfVersionService.uniqueMatch(doc, text, state, repeated))
        const hit = cache.get(text)
        if (!hit) {
          state.skipped.set(id, repeated.has(text) ? 'repeated' : 'missing')
          continue
        }
        state.skipped.set(id, 'position')
        if (hit.pageIndex < 0 || hit.pageIndex >= state.pages || state.cancelled) continue
        const rects: number[][] = hit.rects.map((r: pdfService.PdfRect): number[] =>
          [Math.min(r.left, r.right), Math.min(r.top, r.bottom), Math.max(r.left, r.right), Math.max(r.top, r.bottom)])
        if (rects.some((r: number[]): boolean => !r.every((n: number): boolean => Number.isFinite(n)) ||
          r[0] === r[2] || r[1] === r[3])) continue
        const position: VersionPosition = { pageIndex: hit.pageIndex, rects: rects }
        const row: Record<string, Object> = {}
        for (const k of Object.keys(item)) {
          if (!['rects', 'selection', 'position', 'positions', 'page'].includes(k)) row[k] = item[k]
        }
        row['page'] = hit.pageIndex + 1
        if (note) {
          const page = doc.getPage(hit.pageIndex)
          try {
            if (Number(page.getRotation()) !== 0) continue
            row['x'] = rects[0][0] / page.getWidth()
            row['y'] = 1 - rects[0][3] / page.getHeight()
          } finally { page.release() }
        } else {
          row['position'] = position
        }
        if (PdfAnnotationSnapshot.validPayload([row])) {
          result.push(row)
          used.add(id)
          state.skipped.delete(id)
        }
      }
      state.moved = result
      state.scanned = true
    } finally {
      try { doc.releaseDocument() } catch (_empty) {}
    }
  }

  static decide(context: common.UIAbilityContext, state: PdfVersionPreview, option: number): PdfVersionSwitch {
    if (state.otherInvalid || (option !== 0 && option !== 1 && option !== 2) ||
      (option === 1 && (!state.scanned || !state.moved.length || state.invalid))) {
      throw new Error('请先预览可迁移的批注')
    }
    const plan: PdfVersionSwitch = {
      baseline: state.baseline,
      archive: option === 2,
      migrated: option === 1 ? JSON.stringify(state.otherMarks.concat(state.moved)) : '[]',
      mergeHistory: state.restoring && option === 1,
      historyBaseline: state.otherBaseline,
      reviewedDigest: state.restoring ? state.digest : undefined,
      previousDigest: state.previousDigest,
      invalidate: (): void => { PdfTextCache.invalidateVersion(context, state.previous.itemId) }
    }
    return plan
  }

  static async restore(context: common.UIAbilityContext, old: Attachment, file: Attachment,
    reviewed?: PdfVersionPreview, migrate: boolean = false): Promise<boolean> {
    const path = await StorageService.resolveReaderAttachmentPath(file, context, new Set<string>(), '')
    if (!path || file.mimeType !== 'application/pdf') throw new Error('历史版本不在本设备')
    let stamp: fs.Stat
    try {
      stamp = fs.statSync(path)
    } catch (_) {
      throw new Error('无法访问历史文件，已取消恢复')
    }
    if (stamp.size <= 100 || (file.fileSize > 0 && stamp.size !== file.fileSize) ||
      !StorageService.hasPdfEnvelope(path)) throw new Error('历史文件不可用')
    const history = reviewed ? null : await DBHelper.pdfVersionData(old.itemId, file.id)
    const digest = await StorageService.sha256File(path, true)
    if (!digest || (file.promotionDigest && file.promotionDigest !== digest) ||
      (history?.digest && history.digest !== digest) ||
      (reviewed && (!reviewed.restoring || reviewed.previous.id !== old.id ||
        reviewed.incoming.id !== file.id || reviewed.digest !== digest))) throw new Error('请重新核对版本')
    const plan: PdfVersionSwitch = reviewed ? PdfVersionService.decide(context, reviewed, migrate ? 1 : 0) : {
      baseline: await DBHelper.queryPdfAnnotationSnapshot(old.itemId), archive: false, migrated: '[]',
      reviewedDigest: digest, historyBaseline: history?.marks ?? null,
      previousDigest: await PdfVersionService.previousDigest(context, old),
      invalidate: (): void => { PdfTextCache.invalidateVersion(context, old.itemId) }
    }
    await DBHelper.restorePdfVersion(old, file, plan, (): boolean => {
      try {
        const now = fs.statSync(path)
        return now.ino === stamp.ino && now.mtime === stamp.mtime && now.size === stamp.size && now.ctime === stamp.ctime
      } catch (_) {
        return false
      }
    })
    return StorageService.syncLibraryStructure(context).catch((): boolean => false)
  }
}
