/** Geometry belongs to the Web viewport. Coordinates are scaled to vp only
 * when placing the overlay so split screens and zoom do not share offsets. */
export interface PdfSelectionBox {
  top: number
  bottom: number
  left: number
  right: number
}

export interface PdfSelectionInfo {
  anchorKey?: string
  text: string
  page: number
  selectionId: number
  selectionPage: number
  copy: string
  translate: boolean
  pointerActive: boolean
  suppress: boolean
  blocked: boolean
  copied: boolean
  truncated: boolean
  canAnnotate: boolean
  viewportW: number
  viewportH: number
  rect: PdfSelectionBox | null
  menuRect: PdfSelectionBox | null
}

interface TranslationDraft {
  text: string
  color: string
  highlight: boolean
}

export interface ReaderPassageDraft {
  key: string
  version: string
  page: number
  anchor: string
  source: string
  text: string
}

export class PdfTranslationPolicy {
  // The reader itself is recycled on tab switches. Keep unsaved edits out
  // of PDF annotations until Save, keyed by the actual passage, not its text alone.
  private static drafts: Map<string, TranslationDraft> = new Map<string, TranslationDraft>()
  static persist?: (id: number, key: string, payload: string) => Promise<void>
  private static pending: Map<string, string> = new Map<string, string>()
  private static failed: Map<string, string> = new Map<string, string>()
  private static writes: Map<string, Promise<void>> = new Map<string, Promise<void>>()
  private static removed: Set<string> = new Set<string>()
  static changed?: () => void

  static passages(article: number): ReaderPassageDraft[] {
    const rows: ReaderPassageDraft[] = []
    PdfTranslationPolicy.drafts.forEach((draft: TranslationDraft, key: string): void => {
      if (!key.startsWith('[' + article + ',')) return
      try {
        const parts = JSON.parse(key) as Object[]
        if (parts.length !== 5 || parts[0] !== article || typeof parts[1] !== 'string' ||
          !Number.isSafeInteger(Number(parts[2])) || Number(parts[2]) <= 0 ||
          typeof parts[3] !== 'string' || typeof parts[4] !== 'string') return
        rows.push({ key: key, version: parts[1] as string, page: Number(parts[2]),
          anchor: parts[3] as string, source: parts[4] as string, text: draft.text })
      } catch (_) {
        // A malformed passage cannot be associated with the current PDF.
      }
    })
    return rows
  }

  static owners(): Set<number> {
    const owners = new Set<number>()
    PdfTranslationPolicy.drafts.forEach((_draft: TranslationDraft, key: string): void => {
      const id = Number(key.substring(1, key.indexOf(',')))
      if (Number.isSafeInteger(id) && id > 0) owners.add(id)
    })
    return owners
  }

  static failedFor(key: string): boolean {
    return PdfTranslationPolicy.failed.has(key)
  }

  static retry(): void {
    PdfTranslationPolicy.failed.forEach((value: string, key: string): void => {
      if (!PdfTranslationPolicy.pending.has(key)) PdfTranslationPolicy.store(key, value)
    })
  }

  static restore(rows: Map<string, string>): void {
    rows.forEach((raw: string, key: string): void => {
      if (PdfTranslationPolicy.drafts.has(key) || PdfTranslationPolicy.pending.has(key) ||
        PdfTranslationPolicy.failed.has(key) || PdfTranslationPolicy.removed.has(key)) return
      try {
        const draft = JSON.parse(raw) as TranslationDraft
        if (typeof draft.text === 'string' && typeof draft.color === 'string' && typeof draft.highlight === 'boolean') {
          PdfTranslationPolicy.drafts.set(key, draft)
        }
      } catch (_) {
        // An unreadable draft must not make the document or other drafts inaccessible.
      }
    })
    PdfTranslationPolicy.changed?.()
  }

  // Coalesce keystrokes behind a pending write. Discard or Save always wins
  // over an older write even if the reader has already been destroyed.
  private static store(key: string, payload: string): Promise<void> {
    const save = PdfTranslationPolicy.persist
    if (!save) return Promise.resolve()
    PdfTranslationPolicy.pending.set(key, payload)
    const started = PdfTranslationPolicy.writes.get(key)
    if (started) return started
    const write = PdfTranslationPolicy.drain(key, save)
    PdfTranslationPolicy.writes.set(key, write)
    return write
  }

  private static async drain(key: string, save: (owner: number, key: string, data: string) => Promise<void>): Promise<void> {
    // Publish the write handle before accepting a synchronous adapter failure.
    await Promise.resolve()
    try {
      const owner = Number((JSON.parse(key) as Object[])[0])
      while (true) {
        const writing: string = PdfTranslationPolicy.pending.get(key) ?? ''
        try {
          await save(owner, key, writing)
          PdfTranslationPolicy.failed.delete(key)
        } catch (_) {
          // A deletion is a durable intent too. Keep the tombstone and retry it
          // independently of writes for other passages.
          PdfTranslationPolicy.failed.set(key, writing)
        }
        if (writing === PdfTranslationPolicy.pending.get(key)) break
      }
    } finally {
      PdfTranslationPolicy.pending.delete(key)
      PdfTranslationPolicy.writes.delete(key)
      PdfTranslationPolicy.changed?.()
    }
  }


  static draftKey(article: number, path: string, info: PdfSelectionInfo | null): string {
    if (!info || article <= 0 || !path || !info.anchorKey) return ''
    return JSON.stringify([article, path, info.selectionPage, info.anchorKey, info.text])
  }

  static draft(key: string): TranslationDraft | undefined {
    return PdfTranslationPolicy.drafts.get(key)
  }

  static retain(key: string, text: string, color: string, highlight: boolean): void {
    if (!key) return
    const draft: TranslationDraft = { text: text, color: color, highlight: highlight }
    PdfTranslationPolicy.removed.delete(key)
    PdfTranslationPolicy.drafts.set(key, draft)
    if (!PdfTranslationPolicy.pending.has(key)) PdfTranslationPolicy.changed?.()
    PdfTranslationPolicy.store(key, JSON.stringify(draft))
  }

  static async accepted(key: string, text: string, expected?: TranslationDraft | null): Promise<boolean> {
    const draft = PdfTranslationPolicy.drafts.get(key)
    // retain() replaces the object on every edit, including a style-only change
    // or a new editor that happens to have exactly the same text.
    if (!key || draft?.text !== text || (expected !== undefined && draft !== expected)) return true
    PdfTranslationPolicy.drafts.delete(key)
    PdfTranslationPolicy.changed?.()
    // Even a successful delete can race a restore that started before the write.
    PdfTranslationPolicy.removed.add(key)
    await PdfTranslationPolicy.store(key, '')
    // Another editor may have started a fresh draft during the cleanup callback.
    if (PdfTranslationPolicy.failed.get(key) === '' && PdfTranslationPolicy.removed.has(key) &&
      !PdfTranslationPolicy.pending.has(key)) await PdfTranslationPolicy.store(key, '')
    return !PdfTranslationPolicy.removed.has(key) || PdfTranslationPolicy.failed.get(key) !== ''
  }


  static sheetHeight(height: number, control: number, large: boolean, compact: boolean): number {
    const strip = Math.min(36, Math.ceil(height * 0.22))
    if (compact) return Math.max(0, Math.min(control + 8, height - strip))
    const desired: number = Math.max(large ? 400 : 292, Math.round(height * (large ? 0.80 : 0.42)))
    // In landscape leave space above the sheet even on a short outer display.
    const reserve: number = Math.min(large ? 92 : 112, Math.max(0, height - control * 2 - 98))
    return Math.max(0, Math.min(desired, height - Math.max(strip, reserve)))
  }

  // The Web reader uses up to 320 CSS pixels for marks and 312 for
  // outline/thumbnails. Below 720 its marks become a bottom sheet.
  static readonly sidebarReserve: number = 320
  static readonly sidebarBreakpoint: number = 720
  private id: number = -1
  private text: string = ''
  private since: number = -1
  private consumed: boolean = false

  suppress(): void {
    this.consumed = true
  }

  /** Explicit actions may replace a suppressed automatic action, but never
   * override a gesture, read/edit conflict, or the user's off switch. */
  shouldStart(info: PdfSelectionInfo, mode: string, blocked: boolean, delay: number,
    minChars: number, words: boolean, now: number): boolean {
    const raw: string = info.text.trim()
    if (this.id !== info.selectionId || this.text !== raw) {
      this.id = info.selectionId
      this.text = raw
      this.since = -1
      this.consumed = false
    }
    if (!raw || info.pointerActive) {
      this.since = -1
      return false
    }
    if (blocked || info.blocked || mode === 'off' || info.copy || info.copied) {
      this.suppress()
      return false
    }
    if (info.translate) {
      this.suppress()
      return true
    }
    if (info.suppress || mode !== 'auto') this.suppress()
    if (this.consumed || (raw.length < minChars && !(words && /^[a-zA-Z]+(?:[-'][a-zA-Z]+)*$/.test(raw)))) return false
    if (this.since < 0) this.since = now
    if (now - this.since < delay) return false
    this.suppress()
    return true
  }

  static splitAtFold(width: number, expanded: boolean, sidebar: boolean, preference: string, editing: boolean): boolean {
    // A narrower web viewport switches the outline/marks into a sheet. Avoid
    // doing that under an already open sidebar, and honour explicit layouts.
    return expanded && width >= (sidebar ? PdfTranslationPolicy.sidebarBreakpoint * 2 : 700) &&
      preference !== 'bottom' && (preference !== 'float' || editing)
  }

  static layout(width: number, height: number, preference: string, sidebar: boolean, editing: boolean): string {
    if (width < 600 || preference === 'bottom') return 'bottom'
    const room: number = width - (sidebar ? PdfTranslationPolicy.sidebarReserve : 0)
    if (room >= 740 && (editing || preference === 'side' || (preference === 'auto' && width >= 1000))) return 'side'
    return editing || height < 380 || sidebar ? 'bottom' : 'float'
  }

  /** Try below, above, then either side of the union of the text and menu.
   * Use the bottom sheet if no rectangle can fit without overlapping them. */
  static anchor(info: PdfSelectionInfo, w: number, h: number, pw: number, ph: number): number[] {
    if (!info.rect || !info.viewportW || !info.viewportH) return []
    const box: PdfSelectionBox = info.rect
    const menu: PdfSelectionBox = info.menuRect ?? box
    const left: number = Math.min(box.left, menu.left) * w / info.viewportW
    const top: number = Math.min(box.top, menu.top) * h / info.viewportH
    const bottom: number = Math.max(box.bottom, menu.bottom) * h / info.viewportH
    const right: number = Math.max(box.right, menu.right) * w / info.viewportW
    const x: number = Math.max(8, Math.min(right - pw, w - pw - 8))
    const y: number = Math.max(8, Math.min(top, h - ph - 8))
    if (bottom + 12 + ph <= h - 8) return [x, Math.max(8, bottom + 12)]
    if (top - ph >= 20) return [x, Math.min(top - ph - 12, h - ph - 8)]
    if (right + 12 + pw <= w - 8) return [right + 12, y]
    if (left - pw >= 20) return [left - pw - 12, y]
    return []
  }
}
