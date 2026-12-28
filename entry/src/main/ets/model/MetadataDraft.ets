import { LiteratureItem } from './LiteratureItem'
import { DBHelper } from './DBHelper'

type MetadataValues = Record<string, string>

export interface DoiChange {
  key: string
  before: string
  after: string
}

// A draft belongs to an article, never to the currently selected row. Only
// uncommitted drafts and in-flight saves survive closing the inspector.
@Observed
export class MetadataDraft {
  private static pending: Map<string, MetadataDraft> = new Map<string, MetadataDraft>()
  base: LiteratureItem
  values: MetadataValues
  dirty: boolean = false
  saving: boolean = false
  manual: boolean = false
  error: string = ''
  private expected: MetadataValues
  private conflicts: string[] = []
  private conflictPending: boolean = false
  private writing: Promise<boolean> | null = null

  constructor(item: LiteratureItem) {
    this.base = item.clone()
    this.expected = MetadataDraft.fields(item)
    this.values = MetadataDraft.fields(item)
  }

  static open(item: LiteratureItem): MetadataDraft {
    const existing = MetadataDraft.pending.get(MetadataDraft.identity(item))
    if (existing) {
      existing.refresh(item)
      return existing
    }
    return new MetadataDraft(item)
  }

  static async prepareExport(items: LiteratureItem[], collection: number,
    saved: (id: number) => void): Promise<LiteratureItem[]> {
    for (const item of items) {
      const draft = MetadataDraft.pending.get(MetadataDraft.identity(item))
      if (!draft) continue
      if (draft.manual || !await draft.flush(saved) || draft.dirty) {
        throw new Error(draft.error || 'metadata_pending')
      }
    }
    const snapshot = await DBHelper.citationSnapshot(items, collection)
    if (snapshot.some((item: LiteratureItem) => MetadataDraft.pending.has(MetadataDraft.identity(item)))) {
      throw new Error('metadata_pending')
    }
    return snapshot
  }

  private static identity(item: LiteratureItem): string {
    return item.id.toString() + ':' + item.dateAdded.toString()
  }

  private static fields(item: LiteratureItem): MetadataValues {
    const values: Record<string, string> = {
      'title': item.title, 'author': item.author, 'year': item.year > 0 ? item.year.toString() : '',
      'publication': item.publication, 'doi': item.doi, 'keywords': item.keywords, 'summary': item.summary,
      'link': item.link, 'itemType': item.itemType, 'volume': item.volume, 'issue': item.issue, 'pages': item.pages,
      'publisher': item.publisher, 'conference': item.conference,
      'place': item.place ?? '', 'edition': item.edition ?? '', 'accessDate': item.accessDate ?? '', 'starred': item.isStarred ? '1' : '0'
    }
    return values
  }

  private asItem(fields: MetadataValues): LiteratureItem {
    const item = this.base.clone()
    item.title = fields['title']
    item.author = fields['author']
    item.year = Number(fields['year'])
    item.publication = fields['publication']
    item.doi = fields['doi']
    item.keywords = fields['keywords']
    item.summary = fields['summary']
    item.link = fields['link']
    item.itemType = fields['itemType']
    item.volume = fields['volume']
    item.issue = fields['issue']
    item.pages = fields['pages']
    item.publisher = fields['publisher']
    item.conference = fields['conference']
    item.place = fields['place']
    item.edition = fields['edition']
    item.accessDate = fields['accessDate']
    item.isStarred = fields['starred'] === '1'
    return item
  }

  private track(): void {
    this.conflicts = this.conflicts.filter((key: string) => this.values[key] !== this.expected[key])
    if (this.conflicts.length > 0 || this.conflictPending) this.error = 'metadata_conflict'
    else if (this.error === 'metadata_conflict') this.error = ''
    this.dirty = this.conflictPending ||
      Object.keys(this.values).some((key: string) => this.values[key] !== this.expected[key])
    const id = MetadataDraft.identity(this.base)
    if (this.dirty || this.saving) MetadataDraft.pending.set(id, this)
    else {
      MetadataDraft.pending.delete(id)
      this.error = ''
    }
  }

  set(field: string, value: string): void {
    if (this.values[field] === value) return
    const next: MetadataValues = {}
    for (const key of Object.keys(this.values)) next[key] = this.values[key]
    next[field] = value
    this.values = next
    if (this.error !== 'metadata_conflict' && this.error !== 'metadata_missing') this.error = ''
    this.track()
  }

  // Manual edits require an explicit selection. Background enrichment may
  // only fill previously empty fields, never replace an existing value.
  mergeDoi(fetched: LiteratureItem, original: MetadataValues): DoiChange[] {
    const changes: DoiChange[] = []
    if (original['doi'] !== this.values['doi']) return changes
    const incoming = MetadataDraft.fields(fetched)
    for (const key of Object.keys(incoming)) {
      const before = original[key]
      const after = incoming[key].trim()
      if (key === 'doi' || key === 'starred' || !after || before === after || this.values[key] !== before) continue
      changes.push({ key: key, before: before, after: after })
      if (!this.manual && !before.trim()) this.set(key, after)
    }
    return changes
  }

  applyDoi(expectedDoi: string, changes: DoiChange[], selected: string[]): boolean {
    const approved = changes.filter((change: DoiChange) => selected.includes(change.key))
    if (this.saving || this.values['doi'] !== expectedDoi ||
      approved.some((change: DoiChange) => this.values[change.key] !== change.before)) return false
    for (const change of approved) this.set(change.key, change.after)
    return true
  }

  refresh(item: LiteratureItem, authoritative: boolean = false): void {
    if (this.saving || item.id !== this.base.id || item.dateAdded !== this.base.dateAdded ||
      (!authoritative && item.dateModified < this.base.dateModified)) return
    this.merge(item, this.expected, false)
  }

  // The baseline always represents the actual row. Keep conflicts separately:
  // typing the old value must not mark a locally divergent draft as saved.
  private merge(item: LiteratureItem, submitted: MetadataValues, overwrite: boolean,
    failed?: MetadataValues): void {
    const stored = MetadataDraft.fields(item)
    const next = MetadataDraft.fields(item)
    const conflicts: string[] = []
    for (const field of Object.keys(next)) {
      if (submitted[field] === this.values[field] && (!failed || failed[field] === submitted[field])) continue
      next[field] = this.values[field]
      if (!overwrite && (this.conflicts.includes(field) ||
        (this.expected[field] === submitted[field] && stored[field] !== this.expected[field]))) {
        conflicts.push(field)
      }
    }
    this.base = item.clone()
    this.expected = stored
    this.conflicts = conflicts
    this.conflictPending = false
    this.values = next
    this.track()
  }

  discard(): void {
    if (this.saving) return
    this.conflictPending = false
    this.expected = MetadataDraft.fields(this.base)
    this.values = MetadataDraft.fields(this.base)
    this.error = ''
    this.track()
  }

  // A click can cause the current input to blur first. The action should
  // await that save rather than requiring a second click or exporting stale data.
  async flush(onSaved: (id: number) => void): Promise<boolean> {
    if (this.writing) return this.writing
    if (!this.dirty) return !this.saving
    this.writing = this.save(onSaved)
    try {
      return await this.writing
    } finally {
      this.writing = null
    }
  }

  async save(onSaved: (id: number) => void, overwrite: boolean = false): Promise<boolean> {
    if (this.saving) return false
    if (this.error === 'metadata_conflict' && !overwrite) return false
    this.saving = true
    this.error = ''
    let changed: boolean = false
    let attempted = this.values
    try {
      if (overwrite) {
        const latest = await DBHelper.queryActiveLiteratureItemById(this.base.id)
        if (!latest || latest.dateAdded !== this.base.dateAdded) throw new Error('metadata_missing')
        this.merge(latest, this.expected, true)
      }
      while (this.dirty) {
        if (this.conflicts.length > 0) return false
        const submitted = this.values
        attempted = submitted
        const year: string = submitted['year'].trim()
        if (!submitted['title'].trim()) throw new Error('metadata_title')
        if (year && (!/^\d{1,4}$/.test(year) || Number(year) === 0)) throw new Error('metadata_year')
        const clean: MetadataValues = {}
        for (const key of Object.keys(submitted)) {
          clean[key] = submitted[key] === this.expected[key] ? submitted[key] : submitted[key].trim()
        }
        const updated = await DBHelper.saveArticleMetadata(this.asItem(this.expected), this.asItem(clean))
        changed = true
        this.merge(updated, submitted, false)
      }
      return true
    } catch (e) {
      this.error = (e as Error).message || 'metadata_failed'
      if (this.error === 'metadata_conflict') {
        // An external writer may have committed before a refresh arrived.
        // Re-read under the original identity so discard shows the real row.
        this.conflictPending = true
        try {
          const latest = await DBHelper.queryActiveLiteratureItemById(this.base.id)
          if (latest && latest.dateAdded === this.base.dateAdded) {
            this.merge(latest, this.expected, false, attempted)
          }
        } catch (_) {
          // Keep the draft blocked until a successful refresh or explicit decision.
        }
      }
      return false
    } finally {
      this.saving = false
      this.track()
      if (changed) onSaved(this.base.id)
    }
  }

  message(): Resource {
    if (this.error === 'metadata_title') return $r('app.string.err_title_required')
    if (this.error === 'metadata_year') return $r('app.string.err_year_format')
    if (this.error === 'metadata_conflict') return $r('app.string.metadata_conflict')
    if (this.error === 'metadata_missing') return $r('app.string.metadata_missing')
    return $r('app.string.metadata_failed')
  }
}
