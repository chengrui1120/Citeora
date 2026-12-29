import { fileIo as fs } from '@kit.CoreFileKit'
import { webview } from '@kit.ArkWeb'
import { util } from '@kit.ArkTS'
import common from '@ohos.app.ability.common'
import { LiteratureItem } from '../model/LiteratureItem'
import { Attachment } from '../model/Attachment'
import { PdfReadingState } from '../model/PdfReadingState'
import { DBHelper, PdfAnnotationSnapshot } from '../model/DBHelper'
import { StorageService } from '../services/StorageService'
import { ManualPdfImportService } from '../services/ManualPdfImportService'
import { CloudSyncService } from '../services/CloudSyncService'
import { hilog } from '@kit.PerformanceAnalysisKit'
import { pasteboard } from '@kit.BasicServicesKit'
import { display } from '@kit.ArkUI'
import { PreferencesUtil } from '../utils/PreferencesUtil'
import { ReaderThemeDialog } from './ReaderThemeDialog'
import { I18nUtil } from '../utils/I18nUtil'
import { FoldInsets, LayoutMetrics } from '../utils/LayoutMetrics'
import { MarkdownLite } from '../utils/MarkdownLite'
import { PdfTextCache } from '../utils/PdfTextCache'
import { PdfSelectionInfo, PdfTranslationPolicy, ReaderPassageDraft } from './PdfTranslationPolicy'
import { ReaderVersionPanel } from './ReaderVersionPanel'
import { TranslateManager } from '../services/translate/TranslateManager'
import { TranslateServiceDef, translateLangName } from '../services/translate/TranslateTypes'

const DOMAIN: number = 0xA000
const TAG: string = 'PdfReaderView'
// Keep ArkTS memory bounded while crossing the ArkWeb JavaScript bridge. The
// chunk is divisible by three so full reads do not add intermediate Base64
// padding, while partial reads are still supported by the viewer decoder.
// Two Base64 chunks plus the JS call fit below one MiB.
const PDF_TRANSFER_CHUNK_SIZE: number = 360 * 1024

/** Keep only complete, rendered, private primary PDFs. No Web controllers,
 * DB rows, passwords, annotations or scroll state are retained. */
class ReaderPdfChunks {
  private static entries: Map<number, ReaderPdfChunks> = new Map<number, ReaderPdfChunks>()
  private static characters: number = 0
  private static readonly budget: number = 24 * 1024 * 1024
  private static readonly limit: number = 9 * 1024 * 1024
  private static readonly order: number[] = []
  private count: number = 0
  readonly parts: string[] = []
  textStamp: string = ''
  emptyText: boolean = false
  private readonly owner: number
  private readonly key: string

  private constructor(owner: number, key: string) {
    this.owner = owner
    this.key = key
  }

  private static drop(owner: number): void {
    const old = ReaderPdfChunks.entries.get(owner)
    if (!old) return
    ReaderPdfChunks.characters -= old.count
    ReaderPdfChunks.entries.delete(owner)
    const index = ReaderPdfChunks.order.indexOf(owner)
    if (index >= 0) ReaderPdfChunks.order.splice(index, 1)
  }

  private static stamp(stat: fs.Stat): string {
    try {
      if (!stat.isFile() || !stat.ino || !stat.mtimeNs || !stat.ctimeNs) return ''
      return [String(stat.ino), String(stat.size), String(stat.mtime), String(stat.mtimeNs),
        String(stat.ctime), String(stat.ctimeNs)].join(':')
    } catch (_unavailable) {
      return ''
    }
  }

  static identity(row: Attachment | undefined, owner: number, epoch: number, path: string,
    root: string, size: number, fd: number): string {
    if (!row || owner <= 0 || !row.isPrimary || row.itemId !== owner || !row.id || !row.fileName ||
      size !== row.fileSize || size > ReaderPdfChunks.limit || size <= 100 || !root ||
      /[\\/]/.test(row.id + row.fileName) || row.id === '.' || row.id === '..' ||
      path !== root + '/Storage/' + row.id + '/' + row.fileName) return ''
    try {
      if (StorageService.isExternalStorage() || epoch !== PdfTextCache.epoch(owner)) return ''
      const source = fs.lstatSync(path)
      const stamp = ReaderPdfChunks.stamp(source)
      if (!stamp || source.size !== size || ReaderPdfChunks.stamp(fs.statSync(fd)) !== stamp) return ''
      return JSON.stringify([path, row.id, String(row.createdTime), row.promotionDigest ?? '', String(epoch), stamp])
    } catch (_uncertain) {
      return ''
    }
  }

  static acquire(owner: number, key: string): ReaderPdfChunks | undefined {
    const old = ReaderPdfChunks.entries.get(owner)
    if (old && old.key === key) {
      ReaderPdfChunks.order.splice(ReaderPdfChunks.order.indexOf(owner), 1)
      ReaderPdfChunks.order.push(owner)
      return old
    }
    ReaderPdfChunks.drop(owner)
    return key ? new ReaderPdfChunks(owner, key) : undefined
  }

  add(value: string): void {
    this.count += value.length
    this.parts.push(value)
  }

  publish(): void {
    if (this.count === 0 || this.count > ReaderPdfChunks.budget ||
      ReaderPdfChunks.entries.get(this.owner) === this) return
    ReaderPdfChunks.drop(this.owner)
    while (ReaderPdfChunks.order.length >= 3 || ReaderPdfChunks.characters + this.count > ReaderPdfChunks.budget) {
      ReaderPdfChunks.drop(ReaderPdfChunks.order[0])
    }
    ReaderPdfChunks.entries.set(this.owner, this)
    ReaderPdfChunks.order.push(this.owner)
    ReaderPdfChunks.characters += this.count
  }
}

const PDF_TOOLBAR_COMPACT_WIDTH: number = 720
const PDF_TOOLBAR_HIDE_ZOOM_WIDTH: number = 560
const ANNOTATION_COLORS: string[] = [
  '#ffd400', '#ff6666', '#5fb236', '#2ea8e5',
  '#a28ae5', '#e56eee', '#f19837', '#aaaaaa'
]
const SELECTION_COLOR: string = 'rgba(113,173,253,0.42)'

interface ReaderThemePreset {
  id: string
  background: string
  foreground: string
}

const READER_THEMES: ReaderThemePreset[] = [
  { id: 'original', background: '#FFFFFF', foreground: '#000000' },
  { id: 'snow', background: '#ECEFF4', foreground: '#3B4252' },
  { id: 'sepia', background: '#F4ECD8', foreground: '#5B4636' }
]

interface PopupStateEvent {
  isVisible: boolean
}

/** Own snapshots independently of the Web component that produced them. */
class ReaderAnnotationSession {
  private static sequence: number = 0
  static closing: Map<number, Promise<void>> = new Map<number, Promise<void>>()
  // A cancelled recovery can be followed by another failed save. Keep
  // independent drafts in newest-first order until each is resolved.
  static unsaved: Map<number, ReaderAnnotationSession[]> = new Map<number, ReaderAnnotationSession[]>()
  private static pending: Map<number, number> = new Map<number, number>()
  private static retired: Set<string> = new Set<string>()
  static publish?: (ids: Set<number>) => void
  static restore?: (owner: number) => Promise<Map<string, string>>
  static changed(): void {
    if (!ReaderAnnotationSession.publish) return
    const ids = new Set<number>()
    ReaderAnnotationSession.unsaved.forEach((_list: ReaderAnnotationSession[], id: number): void => { ids.add(id) })
    ReaderAnnotationSession.pending.forEach((id: number): void => { ids.add(id) })
    ReaderAnnotationSession.publish(ids)
  }

  private storageKey: string = ''
  private storageWrite: Promise<void> = Promise.resolve()

  adoptRecovery(previous: ReaderAnnotationSession): void {
    this.storageKey = previous.storageKey
    this.storageWrite = previous.storageWrite
  }

  updateStatus(closed: boolean = false): void {
    const dirty = !closed && this.needsSave()
    if (dirty === ReaderAnnotationSession.pending.has(this.id)) return
    if (dirty) ReaderAnnotationSession.pending.set(this.id, this.articleId)
    else ReaderAnnotationSession.pending.delete(this.id)
    ReaderAnnotationSession.changed()
  }

  // One local outbox row per failed snapshot. Never replace an earlier draft
  // or apply it to another primary, even when two PDFs have the same name.
  private async storeRecovery(key: string, payload: string): Promise<void> {
    try {
      await DBHelper.saveTranslationDraft(this.articleId, key, payload)
    } catch (_) {
      hilog.warn(DOMAIN, TAG, 'Annotation recovery copy remains in memory')
    }
  }

  static async loadRecovery(owner: number): Promise<boolean> {
    try {
      const records = ReaderAnnotationSession.restore ? await ReaderAnnotationSession.restore(owner) :
        await DBHelper.queryTranslationDrafts(owner)
      if (!ReaderAnnotationSession.restore) PdfTranslationPolicy.restore(records)
      const drafts: ReaderAnnotationSession[] = ReaderAnnotationSession.unsaved.get(owner) ?? []
      records.forEach((raw: string, key: string): void => {
        if (!key.startsWith('marks:') || ReaderAnnotationSession.retired.has(key) ||
          drafts.some((item: ReaderAnnotationSession) => item.storageKey === key)) return
        try {
          const row = JSON.parse(raw) as Record<string, Object>
          if (row['article'] !== owner || typeof row['version'] !== 'string' ||
            typeof row['content'] !== 'string' || typeof row['saved'] !== 'string' ||
            !PdfAnnotationSnapshot.validPayload(JSON.parse(row['content'] as string) as Object)) return
          const baseline = new PdfAnnotationSnapshot()
          baseline.modifiedTime = Number(row['time'])
          baseline.annotationsJson = row['saved'] as string
          const draft = new ReaderAnnotationSession(owner, baseline.modifiedTime ? baseline : null, baseline.annotationsJson)
          draft.json = row['content'] as string
          draft.attachmentId = row['version'] as string
          draft.storageKey = key
          drafts.push(draft)
        } catch (_) {
          // Leave unknown rows alone for later recovery.
        }
      })
      if (drafts.length > 0) {
        drafts.sort((a: ReaderAnnotationSession, b: ReaderAnnotationSession) => b.storageKey.localeCompare(a.storageKey))
        ReaderAnnotationSession.unsaved.set(owner, drafts)
      }
      ReaderAnnotationSession.changed()
      return true
    } catch (_) {
      hilog.warn(DOMAIN, TAG, 'Unable to load local annotation recovery copies')
      return false
    }
  }

  retireRecovery(): void {
    if (!this.storageKey) return
    const key = this.storageKey
    this.storageKey = ''
    ReaderAnnotationSession.retired.add(key)
    this.storageWrite = this.storageWrite.then((): Promise<void> => this.storeRecovery(key, ''))
  }
  readonly id: number = ++ReaderAnnotationSession.sequence
  readonly articleId: number
  attachmentId?: string
  cacheEpoch: number = 0
  readonly readOnly: boolean
  revision: number = 0
  json: string
  private baseline: PdfAnnotationSnapshot | null
  private savedJson: string
  private conflict: boolean = false
  private uncertainJson: string = ''
  private writeFailed: boolean = false
  private committedRevision: number = 0
  private timer: number = -1
  private writes: Promise<void> = Promise.resolve()

  constructor(articleId: number, stored: PdfAnnotationSnapshot | null, content: string = '[]', readOnly: boolean = false) {
    this.articleId = articleId
    this.readOnly = readOnly
    this.baseline = stored
    // The viewer serializes arrays without whitespace. Keep the exact DB
    // representation for CAS and compare edits with the viewer's encoding.
    this.json = content
    this.savedJson = this.json
  }

  static async read(articleId: number): Promise<ReaderAnnotationSession> {
    for (let attempt: number = 0; attempt < 2; attempt++) {
      const stored: PdfAnnotationSnapshot | null = await DBHelper.queryPdfAnnotationSnapshot(articleId)
      if (stored === null) return new ReaderAnnotationSession(articleId, null)
      let raw: string = PdfAnnotationSnapshot.recoverLocalBounds(stored.annotationsJson)
      let content: string = ''
      try {
        const parsed: Object = JSON.parse(raw) as Object
        if (PdfAnnotationSnapshot.validPayload(parsed)) return new ReaderAnnotationSession(articleId, stored, JSON.stringify(parsed))
        if (typeof parsed !== 'string') throw new Error('Invalid PDF annotation data')
        raw = parsed
        const unwrapped: Object = JSON.parse(raw) as Object
        if (!PdfAnnotationSnapshot.validPayload(unwrapped)) throw new Error('Invalid PDF annotation data')
        content = JSON.stringify(unwrapped)
      } catch (_invalid) {
        // An unreadable snapshot is not an empty document. Keep the raw
        // baseline and allow reading only, without consuming recovery drafts.
        return new ReaderAnnotationSession(articleId, stored, '[]', true)
      }
      // Older ArkWeb versions saved a JSON string around the array. Unwrap
      // it without minting a new edit or advancing the sync timestamp.
      const decoded: PdfAnnotationSnapshot = new PdfAnnotationSnapshot()
      decoded.annotationsJson = raw
      decoded.modifiedTime = stored.modifiedTime
      try {
        if (await DBHelper.replacePdfAnnotationSnapshot(articleId, stored, decoded)) {
          return new ReaderAnnotationSession(articleId, decoded, content)
        }
      } catch (_migrationFailed) {
        // A read-only store should not prevent opening a valid file. Retain
        // the raw baseline for CAS but compare edits against decoded content.
        return new ReaderAnnotationSession(articleId, stored, content)
      }
      // A concurrent edit won. Read that version before enabling the viewer.
    }
    throw new Error('PDF annotation migration interrupted')
  }

  sameContent(pending: ReaderAnnotationSession): boolean {
    return this.json === pending.json ||
      PdfAnnotationSnapshot.annotationKey(this.json) === PdfAnnotationSnapshot.annotationKey(pending.json)
  }

  canRecover(pending: ReaderAnnotationSession): boolean {
    return this.sameContent(pending) || (pending.baseline?.modifiedTime === this.baseline?.modifiedTime &&
      PdfAnnotationSnapshot.annotationKey(pending.savedJson) === PdfAnnotationSnapshot.annotationKey(this.savedJson))
  }

  retainDraft(): void {
    const drafts: ReaderAnnotationSession[] = ReaderAnnotationSession.unsaved.get(this.articleId) ?? []
    if (drafts.length === 0 || drafts[0].attachmentId !== this.attachmentId || !this.sameContent(drafts[0])) {
      drafts.unshift(this)
      if (ReaderAnnotationSession.restore && this.attachmentId !== undefined) {
        if (!this.storageKey) this.storageKey = 'marks:' + Date.now() + ':' + this.articleId + ':' + this.id
        const key = this.storageKey
        const payload = JSON.stringify({ article: this.articleId, version: this.attachmentId, content: this.json,
          saved: this.savedJson, time: this.baseline?.modifiedTime ?? 0 })
        this.storageWrite = this.storageWrite.then((): Promise<void> => this.storeRecovery(key, payload))
      }
    }
    ReaderAnnotationSession.unsaved.set(this.articleId, drafts)
    ReaderAnnotationSession.changed()
  }

  needsSave(): boolean {
    return !this.readOnly && (this.uncertainJson.length > 0 || this.json !== this.savedJson)
  }

  accept(revision: number, json: string): void {
    if (this.readOnly || !Number.isSafeInteger(revision) || revision <= this.revision) return
    try {
      if (!PdfAnnotationSnapshot.validPayload(JSON.parse(json) as Object)) return
    } catch (_invalid) {
      return
    }
    this.revision = revision
    this.json = json
    this.updateStatus()
    // Coalesce handwriting and text input without depending on a live WebView.
    if (this.timer === -1) {
      this.timer = setTimeout((): void => { this.flush() }, 250)
    }
  }

  private matchesAttempt(stored: string): boolean {
    // Older ArkWeb versions wrapped the array in a JSON string.
    let raw: string = PdfAnnotationSnapshot.recoverLocalBounds(stored)
    if (raw.trim().startsWith('"')) {
      try {
        raw = JSON.parse(raw) as string
      } catch (_invalid) {
        return false
      }
    }
    return PdfAnnotationSnapshot.annotationKey(raw) === PdfAnnotationSnapshot.annotationKey(this.uncertainJson)
  }

  // A commit and its confirmation can both fail from the caller's point
  // of view. Resolve the attempted value, even if the user has since undone
  // the edit. Never adopt a different writer's value as the next baseline.
  private async confirmWrite(): Promise<boolean> {
    if (this.uncertainJson.length === 0) return true
    try {
      if (this.attachmentId !== undefined &&
        ((await DBHelper.queryPrimaryAttachment(this.articleId))?.id ?? '') !== this.attachmentId) return false
      const actual = await DBHelper.queryPdfAnnotationSnapshot(this.articleId)
      if (this.attachmentId !== undefined &&
        ((await DBHelper.queryPrimaryAttachment(this.articleId))?.id ?? '') !== this.attachmentId) return false
      if (actual !== null && this.committedRevision > 0 && actual.modifiedTime === this.committedRevision &&
        actual.annotationsJson === this.uncertainJson) {
        this.baseline = actual
        this.savedJson = this.uncertainJson
      } else if (actual !== null && this.matchesAttempt(actual.annotationsJson)) {
        // The attempted annotations are present but we cannot prove who wrote
        // them. Never overwrite that revision. Keep a subsequent undo or
        // edit as a draft for the recovery dialog, even if it matches the
        // pre-attempt baseline.
        this.conflict = true
        // Compare an undo against the attempted viewer bytes, without
        // adopting the competing writer's representation for later writes.
        this.savedJson = this.uncertainJson
      }
      this.uncertainJson = ''
      this.committedRevision = 0
      return true
    } catch (_unavailable) {
      return false
    }
  }

  cancelScheduledSave(): void {
    if (this.timer !== -1) clearTimeout(this.timer)
    this.timer = -1
  }

  saveStatus(): string {
    if (this.conflict) return 'conflict'
    if (this.uncertainJson.length > 0 || (this.writeFailed && this.needsSave())) return 'failed'
    return this.needsSave() ? 'pending' : 'saved'
  }

  flush(): Promise<void> {
    this.cancelScheduledSave()
    this.writes = this.writes.then(async (): Promise<void> => {
      if (this.conflict || !await this.confirmWrite() || !this.needsSave()) return
      const snapshot: string = this.json
      const receipt: PdfAnnotationSnapshot = new PdfAnnotationSnapshot()
      try {
        const saved = await DBHelper.savePdfAnnotationsJson(this.articleId, snapshot, this.baseline, receipt, this.attachmentId)
        if (saved === null) {
          // Do not adopt the competing writer as a baseline. The next open
          // lets the user choose whether to apply this draft to that version.
          this.conflict = true
          return
        }
        this.baseline = saved
        this.savedJson = saved.annotationsJson
        this.writeFailed = false
        this.updateStatus()
      } catch (e) {
        this.writeFailed = true
        this.uncertainJson = snapshot
        this.committedRevision = receipt.modifiedTime
        hilog.error(DOMAIN, TAG, 'save annotations failed: ' + (e as Error).message)
        await this.confirmWrite()
      }
    }).then((): void => {
      this.updateStatus()
      if (!this.needsSave()) this.retireRecovery()
    })
    return this.writes
  }
}

/** The local viewer can supply a snapshot only for its assigned session. */
class ReaderAnnotationBridge {
  session: ReaderAnnotationSession | null = null
  onSelectionCleared: ((epoch: number) => void) | null = null
  onEditorChanged: ((open: boolean) => void) | null = null
  onDocumentReady: ((sessionId: number, transferId: number) => void) | null = null
  onReaderEvent: ((kind: string) => void) | null = null
  onShortcut: ((action: string) => void) | null = null
  private pendingViewer: number = -1
  private pendingSelection: number = -1

  documentReady(sessionId: number, transferId: number): void {
    if (this.session?.id === sessionId && Number.isSafeInteger(transferId)) {
      this.onDocumentReady?.(sessionId, transferId)
    }
  }

  shortcut(id: number, action: string): void {
    if (this.session?.id !== id || !this.onShortcut) return
    setTimeout((): void => {
      if (this.session?.id === id) this.onShortcut?.(action)
    }, 0)
  }

  // The local WebView supplies a wake-up only. The guarded read paths below
  // still validate and consume each click or selection exactly once. Leave the
  // synchronous proxy call before running JavaScript back in the same WebView.
  readerEvent(id: number, kind: string): void {
    if (this.session?.id !== id || !this.onReaderEvent) return
    if (kind === 'selection') {
      if (this.pendingSelection === id) return
      this.pendingSelection = id
    } else if (kind === 'viewer') {
      if (this.pendingViewer === id) return
      this.pendingViewer = id
    } else return
    setTimeout((): void => {
      if (kind === 'selection' && this.pendingSelection === id) this.pendingSelection = -1
      if (kind === 'viewer' && this.pendingViewer === id) this.pendingViewer = -1
      if (this.session?.id === id) this.onReaderEvent?.(kind)
    }, 0)
  }

  editorChanged(id: number, open: boolean): void {
    if (this.session?.id === id) this.onEditorChanged?.(open)
  }

  selectionCleared(id: number, epoch: number): void {
    if (this.session?.id === id && Number.isSafeInteger(epoch) && epoch > 0) {
      this.onSelectionCleared?.(epoch)
    }
  }

  changed(id: number, revision: number, json: string): void {
    const session: ReaderAnnotationSession | null = this.session
    if (session !== null && id === session.id) session.accept(revision, json)
  }
}

/** Embedded PDF reader with Zotero-style navigation, view modes and non-destructive annotations. */
@Component
export struct PdfReaderView {
  @Prop @Watch('onArticleIdChanged') articleId: number = 0
  @Prop @Watch('onActiveChanged') isActive: boolean = true
  @Prop showBackButton: boolean = false
  @Prop @Watch('applyReaderFocus') focusMode: boolean = false
  onFocusMode?: (enabled: boolean) => void
  onBack: () => void = () => {}
  @Prop assistantEnabled: boolean = false
  @Prop @Watch('onPageRequest') pageRequest: number = 0
  @Prop pageSource: string = ''
  onRestoreVersion?: (current: Attachment, history: Attachment) => void
  onDownloadVersion?: (id: number, digest: string) => void
  @State @Watch('publishLayer') versionsOpen: boolean = false
  @State versionIndex: number = 0
  private resumeEpoch: number = 0
  private resumingDraft: boolean = false
  private static resumeKeys: Map<number, string> = new Map<number, string>()
  private static savedPanels: Map<string, number> = new Map<string, number>()
  onAssistant: () => void = () => {}
  private appliedPageRequest: number = 0

  @StorageProp('currentColorMode') @Watch('onColorModeChanged') currentColorMode: number = 1

  @State currentPage: number = 1
  @State totalPages: number = 0
  @State isLoading: boolean = true
  @State annotationLoadFailed: boolean = false
  @State pdfUnavailable: boolean = false
  @State annotationsReadOnly: boolean = false
  @State @Watch('onViewerReadyChanged') viewerReady: boolean = false
  @State loadedArticleId: number = 0
  @State zoomScale: number = 1.0
  @State viewMode: string = 'continuous'
  @State fitMode: string = 'width'
  @State pageInput: string = '1'
  @State isEditingPage: boolean = false
  @State highlightColor: string = '#ffd400'
  @State @Watch('publishLayer') annotationMode: string = 'select'
  @State @Watch('jumpChanged') jumpOpen: boolean = false
  @State readerThemeId: string = 'original'
  @State readerThemeName: string = ''
  @State readerThemeBackground: string = '#ECEFF4'
  @State readerThemeForeground: string = '#3B4252'
  @State hasCustomReaderTheme: boolean = false
  @State readerToolbarWidth: number = 1000
  @StorageProp('layoutMetrics') ui: LayoutMetrics = new LayoutMetrics()
  @StorageProp('foldInsets') @Watch('onReaderSidebarChanged') fold: FoldInsets = new FoldInsets()
  @Prop @Watch('onReaderSidebarChanged') readerInsetLeft: number = 0
  @Prop @Watch('onReaderSidebarChanged') workspaceWidth: number = 0
  @StorageProp('pdfReaderLayerBack') @Watch('readerBack') layerBack: number = 0
  private layerRegistered: boolean = false
  @State @Watch('publishLayer') webEditorOpen: boolean = false
  @State readerHeight: number = 0
  // Title changes must not reload the WebView or discard the annotation session.
  @Prop inspectorTitle: string = ''
  @State readerTitle: string = ''
  @State saveStatus: string = ''
  @State penOnly: boolean = false
  @State inkWidth: number = 5
  @State inkOpacity: number = 1
  private toolCommand: number = 0
  // Reader-area height (US2 change 5, SC-012): tracked via the reader-area
  // Stack's onAreaChange (the Web parent container) — feeds the translation
  // panel's callback-style Y clamp. Width keeps flowing through the existing
  // readerToolbarWidth tracker; both trackers measure the same Stack and stay
  // consistent.
  @State readerAreaHeight: number = 0
  @State @Watch('publishLayer') showAnnotationColorPicker: boolean = false
  @State @Watch('publishLayer') showReaderThemePicker: boolean = false
  @State isDarkMode: boolean = false
  @State @Watch('publishLayer') popupMode: string = ''
  @State contextMenuX: number = 0
  @State contextMenuY: number = 0
  @State contextMenuMode: string = ''
  @State contextAnnotationId: string = ''
  @State contextAnnotationColor: string = ''
  @State contextAnnotationText: string = ''
  @State annotationPopupVisible: boolean = false
  private annotationPopupIdJson: string = ''
  private annotationPopupEpoch: number = 0
  @State annotationPopupColor: string = ''
  @State annotationPopupText: string = ''
  @State annotationPopupX: number = 0
  @State annotationPopupY: number = 0
  @State annotationPopupWidth: number = 288
  private popupAnchorX: number = 0
  private popupAnchorY: number = 0
  private popupBodyHeight: number = 152
  @State @Watch('publishLayer') pdfSearchActive: boolean = false
  @State pdfSearchQuery: string = ''
  @State pdfSearchTotal: number = 0
  @State pdfSearchCurrent: number = 0
  @State pdfSearchScanning: boolean = false
  @State @Watch('onReaderSidebarChanged') sidebarMode: string = ''

  @StorageLink('themeComponentBackground') componentBackground: string = ''
  @StorageLink('themeInputBackground') inputBackground: string = ''
  @StorageLink('themeDividerColor') dividerColor: string = ''
  @StorageLink('themeBrandPrimary') brandPrimary: string = ''
  @StorageLink('themeBrandShadow') brandShadow: string = ''
  @StorageLink('themeFontPrimary') fontPrimary: string = ''
  @StorageLink('themeFontSecondary') fontSecondary: string = ''
  @StorageLink('themeFontOnBrand') fontOnBrand: string = ''
  @StorageLink('themeFontError') fontError: string = ''
  @StorageLink('themeRowSelected') rowSelected: string = ''
  @StorageLink('themeRowHover') rowHover: string = ''
  @StorageLink('themeErrorBackground') errorBackground: string = ''
  @StorageLink('themeShadowLight') shadowLight: string = ''
  @StorageLink('themeShadowMedium') shadowMedium: string = ''
  @StorageLink('themeTransparent') transparent: string = ''

  @Prop @Watch('onSearchFocusRequested') searchFocusTrigger: number = 0
  // @SuppressWarnings syscap
  private pdfSearchInputController: TextInputController = new TextInputController()

  private controller: webview.WebviewController = new webview.WebviewController()
  private pdfPath: string = ''
  private pdfFileSize: number = 0
  private activeTransferToken: number = 0
  private transferRetryUsed: boolean = false
  @StorageLink('translateEnabled') @Watch('translationSettingsChanged') translateEnabled: boolean = false
  @StorageProp('translationRevision') @Watch('translationSettingsChanged') translationRevision: number = 0
  @State @Watch('publishLayer') trPanelOpen: boolean = false
  @State trRaw: string = ''
  @State trResult: string = ''
  @State trBusy: boolean = false
  @State trError: string = ''
  @State trPanelX: number = 0
  @State trPanelY: number = 0
  @State trWidth: number = 0
  @State trHeight: number = 0
  @State trLayout: string = 'bottom'
  @State trExpanded: boolean = false
  @State trCollapsed: boolean = false
  @State trOriginal: boolean = false
  @State trPage: number = 1
  @State trService: string = ''
  @State trCanAnnotate: boolean = false
  @State trTruncated: boolean = false
  @State trEditing: boolean = false
  @State trDraft: string = ''
  @State trDraftSaved: boolean = false
  @StorageProp('pdfDraftStatusVersion') draftStatusVersion: number = 0
  @State trHighlight: boolean = true
  @State trColor: string = '#ffd400'
  @State trSaving: boolean = false
  private trServices: TranslateServiceDef[] = TranslateManager.getAllServices()
  private trChoices: SelectOption[] = []
  private trZh: boolean = true
  @State trSeq: number = 0
  private trRequested: string = ''
  private trPolicy: PdfTranslationPolicy = new PdfTranslationPolicy()
  private trSelection: PdfSelectionInfo | null = null
  private trPreference: string = 'auto'
  private trMode: string = 'off'
  private trDelay: number = 800
  private trMin: number = 8
  private trWords: boolean = false
  private trSideSize: number = 360
  private trSideStart: number = 0
  private trDragX: number = 0
  private trDragY: number = 0
  private trMoved: boolean = false
  private trInset: number = 0
  private selTimerId: number = -1
  private selectionPollToken: number = -1
  private selectionPollPending: boolean = false
  private lastSavedPage: number = -1
  private retryReadingAt: number = 0
  private savedZoomScale: number = -1
  private savedFitMode: string = ''
  private savedViewMode: string = ''
  private lastSearchQuery: string = ''
  private uiTrPanelTitle: string = 'Translation'
  private uiTrCopy: string = 'Copy'
  private uiTrRetry: string = 'Retry'
  private uiTrClose: string = 'Close'
  private uiTrTranslating: string = 'Translating…'
  private uiTrCopied: string = 'Copied'
  private uiTrFailed: string = 'Translation failed'
  private annotationBridge: ReaderAnnotationBridge = new ReaderAnnotationBridge()
  private syncTimerId: number = -1
  private syncingSession: ReaderAnnotationSession | null = null
  private viewerPollPending: boolean = false
  private transferRetryTimer: number = -1
  private transferAttachment?: Attachment
  private transferSequence: number = 0
  @State transferFailed: boolean = false
  private loadToken: number = 0
  private fitModeCommandAt: number = 0
  private viewModeCommandAt: number = 0
  private webPageReady: boolean = false
  private static instanceSeq: number = 0
  private readonly instanceId: number = ++PdfReaderView.instanceSeq
  private searchFocusTimerId: number = -1
  private annotationFlushPromise: Promise<void> | null = null
  private contextMenuResult: WebContextMenuResult | undefined = undefined
  private themeDialogController: CustomDialogController = new CustomDialogController({
    builder: ReaderThemeDialog({
      getThemeName: (): string => this.readerThemeName,
      getBackgroundColor: (): string => this.readerThemeBackground,
      getForegroundColor: (): string => this.readerThemeForeground,
      onSave: (name: string, background: string, foreground: string): void => {
        this.hasCustomReaderTheme = true
        this.readerThemeName = name
        this.readerThemeBackground = background
        this.readerThemeForeground = foreground
        this.applyReaderTheme('custom', name, background, foreground)
      }
    }),
    alignment: DialogAlignment.Center,
    customStyle: true
  })

  private loadTranslatePanelLabels(): void {
    const context: common.UIAbilityContext | undefined =
      this.getUIContext()?.getHostContext() as common.UIAbilityContext | undefined
    if (!context) {
      return
    }
    this.trZh = PreferencesUtil.isAppLanguageZh()
    this.trChoices = this.trServices.map((service: TranslateServiceDef): SelectOption => ({
      value: I18nUtil.getStringByName(context, service.nameKey) || service.id
    }))
    this.uiTrPanelTitle = I18nUtil.getString(context, $r('app.string.translate_result_title').id)
    this.uiTrCopy = I18nUtil.getString(context, $r('app.string.translate_result_copy').id)
    this.uiTrRetry = I18nUtil.getString(context, $r('app.string.translate_result_retry').id)
    this.uiTrClose = I18nUtil.getString(context, $r('app.string.btn_close').id)
    this.uiTrTranslating = I18nUtil.getString(context, $r('app.string.translate_result_translating').id)
    this.uiTrCopied = I18nUtil.getString(context, $r('app.string.translate_result_copied').id)
    this.uiTrFailed = I18nUtil.getString(context, $r('app.string.translate_result_failed').id)
  }

  aboutToAppear(): void {
    this.layerRegistered = true
    this.annotationBridge.onShortcut = (action: string): void => { this.readerShortcut(action) }
    ReaderAnnotationSession.publish = (ids: Set<number>): void => {
      PdfTranslationPolicy.owners().forEach((id: number): void => { ids.add(id) })
      const next = ',' + Array.from(ids).join(',') + ','
      if (AppStorage.get<string>('workspaceDraftIds') !== next) AppStorage.setOrCreate<string>('workspaceDraftIds', next)
    }
    ReaderAnnotationSession.restore = async (owner: number): Promise<Map<string, string>> => {
      const all = await DBHelper.queryTranslationDrafts(owner)
      PdfTranslationPolicy.restore(all)
      return all
    }
    PdfTranslationPolicy.persist = DBHelper.saveTranslationDraft
    PdfTranslationPolicy.changed = (): void => {
      ReaderAnnotationSession.changed()
      AppStorage.setOrCreate<number>('pdfDraftStatusVersion', (AppStorage.get<number>('pdfDraftStatusVersion') ?? 0) + 1)
    }
    PdfTranslationPolicy.retry()
    this.loadReaderThemePreferences()
    this.restoreReaderViewPrefs()
    this.publishLayer()
    this.loadTranslatePanelLabels()
    this.translationSettingsChanged()
    this.loadedArticleId = this.articleId
    if (this.isActive) {
      this.initializeReader(++this.loadToken)
    } else {
      this.isLoading = false
    }
    this.syncTimerId = setInterval(() => {
      if (this.isActive) {
        this.syncViewerState()
      }
    }, 800)
    this.selTimerId = setInterval(() => {
      if (this.isActive) {
        this.pollSelection()
      }
    }, 300)
  }

  private onColorModeChanged(): void {
    // ColorMode: 0 = DARK, 1 = LIGHT, -1 = NOT_SET
    const isDark: boolean = this.currentColorMode === 0
    this.isDarkMode = isDark
    this.runViewerScript("window.setThemeBlendMode(" + (isDark ? 'true' : 'false') + ')')
  }

  private loadReaderThemePreferences(): void {
    const savedId: string = PreferencesUtil.getReaderThemeId()
    this.readerThemeId = savedId === 'snow' || savedId === 'sepia' || savedId === 'custom' ?
      savedId : 'original'
    this.readerThemeName = PreferencesUtil.getReaderThemeName()
    this.readerThemeBackground = PreferencesUtil.getReaderThemeBackground()
    this.readerThemeForeground = PreferencesUtil.getReaderThemeForeground()
    this.hasCustomReaderTheme = PreferencesUtil.hasReaderCustomTheme() || savedId === 'custom'
  }

  /** Restore the last reading view (zoom / fit / page mode / sidebar) across sessions. */
  private restoreReaderViewPrefs(): void {
    this.zoomScale = Math.max(0.25, Math.min(4, PreferencesUtil.getReaderZoomScale()))
    const fit: string = PreferencesUtil.getReaderFitMode()
    this.fitMode = fit === 'custom' ? 'custom' : 'width'
    const mode: string = PreferencesUtil.getReaderViewMode()
    this.viewMode = mode === 'spread' ? 'spread' : 'continuous'
    const sidebar: string = PreferencesUtil.getReaderSidebarMode()
    this.sidebarMode = sidebar === 'outline' || sidebar === 'thumbs' || sidebar === 'marks' ? sidebar : ''
    this.savedZoomScale = -1
    this.savedFitMode = ''
    this.savedViewMode = ''
  }

  private activeReaderTheme(): ReaderThemePreset {
    if (this.readerThemeId === 'custom') {
      return {
        id: 'custom',
        background: this.readerThemeBackground,
        foreground: this.readerThemeForeground
      }
    }
    for (let i: number = 0; i < READER_THEMES.length; i++) {
      if (READER_THEMES[i].id === this.readerThemeId) {
        return READER_THEMES[i]
      }
    }
    return READER_THEMES[0]
  }

  private readerThemeScript(theme: ReaderThemePreset): string {
    return 'window.setReaderTheme(' + JSON.stringify(theme.id) + ', ' +
      JSON.stringify(theme.background) + ', ' + JSON.stringify(theme.foreground) + ')'
  }

  private applyReaderTheme(id: string, label: string, background: string, foreground: string): void {
    this.readerThemeId = id
    if (id === 'custom') {
      this.hasCustomReaderTheme = true
      this.readerThemeName = label
      this.readerThemeBackground = background
      this.readerThemeForeground = foreground
    }
    PreferencesUtil.setReaderTheme(id, this.readerThemeName,
      this.readerThemeBackground, this.readerThemeForeground)
    const theme: ReaderThemePreset = {
      id: id,
      background: background,
      foreground: foreground
    }
    this.runViewerScript(this.readerThemeScript(theme))
  }

  private selectPresetTheme(theme: ReaderThemePreset): void {
    this.showReaderThemePicker = false
    this.applyReaderTheme(theme.id, '', theme.background, theme.foreground)
  }

  private deleteCustomReaderTheme(): void {
    if (this.readerThemeId === 'custom') {
      this.selectPresetTheme(READER_THEMES[0])
    } else {
      this.showReaderThemePicker = false
    }
    PreferencesUtil.deleteReaderCustomTheme()
    this.hasCustomReaderTheme = false
    this.readerThemeName = ''
    this.readerThemeBackground = '#ECEFF4'
    this.readerThemeForeground = '#3B4252'
  }

  private onArticleIdChanged(): void {
    this.readerTitle = ''
    this.saveStatus = ''
    if (this.articleId === this.loadedArticleId) {
      return
    }
    this.loadToken++
    this.activeTransferToken = 0
    this.releaseViewerDocument()
    this.loadedArticleId = this.articleId
    this.currentPage = 1
    this.totalPages = 0
    this.pageInput = '1'
    this.restoreReaderViewPrefs()
    // Editing affordances belong to the active document UI, not reading state.
    // Start every PDF in normal selection mode while loading its own saved annotations.
    this.highlightColor = '#ffd400'
    this.annotationMode = 'select'
    this.popupMode = ''
    // sidebarMode comes from the persisted preference via restoreReaderViewPrefs
    // and intentionally survives document switches.
    this.viewerReady = false
    this.lastSavedPage = -1
    this.pdfPath = ''
    this.pdfFileSize = 0
    this.activeTransferToken = 0
    this.cancelSearchRequests()
    this.pdfSearchActive = false
    this.pdfSearchQuery = ''
    if (this.isActive) {
      this.initializeReader(++this.loadToken)
    } else {
      this.isLoading = false
    }
  }

  private onActiveChanged(): void {
    if (this.layerRegistered) this.publishLayer()
    this.loadToken++
    this.activeTransferToken = 0
    if (!this.isActive) {
      this.cancelSearchRequests()
      this.releaseViewerDocument()
      return
    }
    this.currentPage = 1
    this.totalPages = 0
    this.pageInput = '1'
    this.restoreReaderViewPrefs()
    this.initializeReader(++this.loadToken)
  }

  // Invalidate both queued callbacks and already-dispatched ArkWeb commands.
  // Preserve the actual query across tab switches, but not stale hit counts.
  private cancelSearchRequests(): void {
    this.pdfSearchRequestToken++
    if (this.pdfSearchTimerId !== -1) clearTimeout(this.pdfSearchTimerId)
    if (this.pdfSearchPollTimerId !== -1) clearTimeout(this.pdfSearchPollTimerId)
    if (this.searchFocusTimerId !== -1) clearTimeout(this.searchFocusTimerId)
    this.pdfSearchTimerId = -1
    this.pdfSearchPollTimerId = -1
    this.searchFocusTimerId = -1
    this.pdfSearchScanning = false
    this.pdfSearchTotal = 0
    this.pdfSearchCurrent = 0
    this.lastSearchQuery = ''
  }

  private applyReaderFocus(): void {
    if (!this.isActive || !this.layerRegistered) return
    this.publishLayer()
    if (!this.viewerReady) return
    if (this.focusMode && (this.webEditorOpen || this.trEditing)) {
      this.onFocusMode?.(false)
      this.showToastMessage(this.trLabel('请先完成当前批注', 'Finish the current note first'))
      return
    }
    if (this.focusMode) {
      this.jumpOpen = false
      this.showAnnotationColorPicker = false
      this.showReaderThemePicker = false
      this.versionsOpen = false
      this.dismissReaderPopup()
      if (this.pdfSearchActive) {
        this.pdfSearchActive = false
        this.clearPdfSearch()
      }
      if (this.annotationMode !== 'select') this.selectAnnotationTool('select')
      if (this.trPanelOpen) this.closeTranslation()
    }
    this.runViewerScript('window.setReaderFocus(' + this.focusMode.toString() + ')')
  }

  private readerShortcut(action: string): void {
    if (!this.isActive || !this.layerRegistered || !this.viewerReady || this.webEditorOpen ||
      this.trEditing || this.isEditingPage) return
    if (action === 'escape') {
      this.readerBack()
      return
    }
    if (this.pdfSearchActive || this.versionsOpen || this.jumpOpen || this.popupMode) return
    if (action === 'focus') {
      this.onFocusMode?.(!this.focusMode)
    } else if (['highlight', 'underline', 'ink', 'area', 'text', 'note', 'eraser', 'select'].includes(action)) {
      this.selectAnnotationTool(action)
    }
  }

  private publishLayer(): void {
    if (!this.layerRegistered) return
    AppStorage.setOrCreate<boolean>('pdfReaderLayerOpen', this.isActive && (this.versionsOpen || this.pdfSearchActive || this.trPanelOpen ||
      this.webEditorOpen || this.showAnnotationColorPicker || this.showReaderThemePicker || !!this.popupMode ||
      this.jumpOpen || this.annotationMode !== 'select' || this.focusMode || !!this.sidebarMode))
  }

  private readerBack(): void {
    if (!this.isActive || !this.layerRegistered) return
    if (this.versionsOpen) this.versionsOpen = false
    else if (this.showAnnotationColorPicker) this.showAnnotationColorPicker = false
    else if (this.showReaderThemePicker) this.showReaderThemePicker = false
    else if (this.popupMode) this.dismissReaderPopup()
    else if (this.webEditorOpen) this.runViewerScript('window.finishReaderEditor()')
    else if (this.trEditing) this.leaveTranslationNote()
    else if (this.trPanelOpen) this.closeTranslation()
    else if (this.pdfSearchActive) {
      this.pdfSearchActive = false
      this.clearPdfSearch()
    } else if (this.jumpOpen) this.jumpOpen = false
    else if (this.annotationMode && this.annotationMode !== 'select') this.selectAnnotationTool('select')
    else if (this.focusMode) this.onFocusMode?.(false)
    else if (this.sidebarMode) this.toggleSidebar()
  }

  private focusPdfSearch(): void {
    if (!this.isActive || this.webEditorOpen || this.trEditing) return
    this.jumpOpen = false
    this.versionsOpen = false
    this.pdfSearchActive = true
    if (this.searchFocusTimerId !== -1) clearTimeout(this.searchFocusTimerId)
    this.searchFocusTimerId = setTimeout(() => {
      this.searchFocusTimerId = -1
      if (!this.isActive || !this.pdfSearchActive || this.webEditorOpen || this.trEditing) return
      this.getUIContext().getFocusController().requestFocus('pdfSearchInput')
      this.pdfSearchInputController.caretPosition(0)
    }, 100)
  }

  private onSearchFocusRequested(): void {
    if (this.searchFocusTrigger > 0) this.focusPdfSearch()
  }

  private pdfSearchTimerId: number = -1
  private pdfSearchPollTimerId: number = -1
  private pdfSearchRequestToken: number = 0

  private queuePdfSearch(value: string): void {
    this.cancelSearchRequests()
    this.pdfSearchQuery = value
    const token = this.pdfSearchRequestToken
    this.pdfSearchTimerId = setTimeout((): void => {
      if (token !== this.pdfSearchRequestToken || !this.pdfSearchActive) return
      this.pdfSearchTimerId = -1
      this.performPdfSearch(value)
    }, 300)
  }

  private updatePdfSearchResult(matchResult: Record<string, number>): void {
    this.pdfSearchTotal = Number(matchResult['total'] ?? 0)
    this.pdfSearchCurrent = Number(matchResult['current'] ?? 0)
    this.pdfSearchScanning = Number(matchResult['searching'] ?? 0) > 0
  }

  private schedulePdfSearchPoll(token: number): void {
    if (token !== this.pdfSearchRequestToken || !this.pdfSearchScanning || !this.viewerReady) return
    if (this.pdfSearchPollTimerId !== -1) clearTimeout(this.pdfSearchPollTimerId)
    this.pdfSearchPollTimerId = setTimeout((): void => {
      this.pdfSearchPollTimerId = -1
      this.pollPdfSearch(token)
    }, 150)
  }

  private async pollPdfSearch(token: number): Promise<void> {
    if (token !== this.pdfSearchRequestToken || !this.viewerReady || this.pdfSearchQuery.trim().length === 0) return
    try {
      const result: string = await this.controller.runJavaScript('window.getFindStatus()')
      if (token !== this.pdfSearchRequestToken) return
      const parsed: string = this.normalizeJavaScriptResult(result)
      const matchResult = JSON.parse(parsed) as Record<string, number>
      this.updatePdfSearchResult(matchResult)
      if (this.pdfSearchScanning) this.schedulePdfSearchPoll(token)
    } catch (e) {
      if (token === this.pdfSearchRequestToken) {
        this.pdfSearchScanning = false
        hilog.warn(DOMAIN, TAG, `PDF search status failed: ${(e as Error).message}`)
      }
    }
  }

  private async performPdfSearch(query: string): Promise<void> {
    if (!this.viewerReady) return
    if (this.pdfSearchTimerId !== -1) {
      clearTimeout(this.pdfSearchTimerId)
      this.pdfSearchTimerId = -1
    }
    if (query.trim().length === 0) {
      this.clearPdfSearch()
      return
    }
    const token: number = ++this.pdfSearchRequestToken
    this.lastSearchQuery = query.trim()
    if (this.pdfSearchPollTimerId !== -1) {
      clearTimeout(this.pdfSearchPollTimerId)
      this.pdfSearchPollTimerId = -1
    }
    this.pdfSearchScanning = true
    try {
      const escapedQuery: string = query.trim().replace(/\\/g, '\\\\').replace(/'/g, "\\'").replace(/\n/g, '\\n').replace(/\r/g, '\\r')
      const result: string = await this.controller.runJavaScript(`window.findText('${escapedQuery}')`)
      const parsed: string = this.normalizeJavaScriptResult(result)
      const matchResult = JSON.parse(parsed) as Record<string, number>
      if (token !== this.pdfSearchRequestToken) return
      this.updatePdfSearchResult(matchResult)
      if (this.pdfSearchScanning) this.schedulePdfSearchPoll(token)
    } catch (e) {
      if (token !== this.pdfSearchRequestToken) return
      hilog.error(DOMAIN, TAG, `PDF search failed: ${(e as Error).message}`)
      this.pdfSearchTotal = 0
      this.pdfSearchCurrent = 0
      this.pdfSearchScanning = false
    }
  }

  private async findNext(): Promise<void> {
    if (!this.viewerReady || this.pdfSearchScanning || this.pdfSearchTotal === 0) return
    const token: number = ++this.pdfSearchRequestToken
    try {
      const result: string = await this.controller.runJavaScript('window.findNext()')
      if (token !== this.pdfSearchRequestToken) return
      const parsed: string = this.normalizeJavaScriptResult(result)
      const matchResult = JSON.parse(parsed) as Record<string, number>
      this.pdfSearchCurrent = matchResult['current'] as number
    } catch (e) {
      hilog.error(DOMAIN, TAG, `PDF findNext failed: ${(e as Error).message}`)
    }
  }

  private async findPrev(): Promise<void> {
    if (!this.viewerReady || this.pdfSearchScanning || this.pdfSearchTotal === 0) return
    const token: number = ++this.pdfSearchRequestToken
    try {
      const result: string = await this.controller.runJavaScript('window.findPrevious()')
      if (token !== this.pdfSearchRequestToken) return
      const parsed: string = this.normalizeJavaScriptResult(result)
      const matchResult = JSON.parse(parsed) as Record<string, number>
      this.pdfSearchCurrent = matchResult['current'] as number
    } catch (e) {
      hilog.error(DOMAIN, TAG, `PDF findPrev failed: ${(e as Error).message}`)
    }
  }

  private async clearPdfSearch(): Promise<void> {
    this.cancelSearchRequests()
    this.pdfSearchQuery = ''
    if (!this.viewerReady) return
    try {
      await this.controller.runJavaScript('window.clearFindText()')
    } catch (e) {
      // ignore
    }
  }

  aboutToDisappear(): void {
    if (this.layerRegistered) {
      this.layerRegistered = false
      AppStorage.setOrCreate<boolean>('pdfReaderLayerOpen', false)
    }
    // Invalidate an in-flight file-to-WebView transfer before this component
    // releases its controller or is reused for another document.
    this.loadToken++
    this.activeTransferToken = 0
    this.releaseViewerDocument()
    this.cancelSearchRequests()
    if (this.syncTimerId !== -1) {
      clearInterval(this.syncTimerId)
      this.syncTimerId = -1
    }
    if (this.selTimerId !== -1) {
      clearInterval(this.selTimerId)
      this.selTimerId = -1
    }
  }

  private async initializeReader(token: number, allowVersionRefresh: boolean = true): Promise<void> {
    this.isLoading = true
    this.pdfUnavailable = false
    this.pdfPath = ''
    this.pdfFileSize = 0
    this.annotationLoadFailed = false
    this.annotationsReadOnly = false
    this.viewerReady = false
    this.transferRetryUsed = false
    this.transferFailed = false
    const pendingFlush: Promise<void> | null = this.annotationFlushPromise
    if (pendingFlush !== null) {
      await pendingFlush
      if (this.annotationFlushPromise === pendingFlush) {
        this.annotationFlushPromise = null
      }
    }
    if (token !== this.loadToken) {
      return
    }
    // Index mounts a fresh reader on tab switches. Its predecessor may still
    // be writing the same article even though this instance has no pending work.
    const closing = ReaderAnnotationSession.closing.get(this.loadedArticleId)
    if (closing !== undefined) await closing
    if (token !== this.loadToken) return
    await this.loadPdfAnnotations(token)
    if (token !== this.loadToken || (this.annotationLoadFailed && !this.annotationsReadOnly)) {
      return
    }
    await this.loadArticleInfo(token, allowVersionRefresh)
  }

  private retryReader(): void {
    if (!this.isActive || this.isLoading) return
    if (this.pdfUnavailable && this.annotationBridge.session !== null) {
      // File recovery must keep the current annotation session, including
      // a recovered draft that the database has not yet accepted.
      this.pdfUnavailable = false
      this.transferRetryUsed = false
      this.transferFailed = false
      this.pdfPath = ''
      this.isLoading = true
      this.loadArticleInfo(++this.loadToken)
      return
    }
    this.initializeReader(++this.loadToken)
  }

  private async loadArticleInfo(token: number, allowVersionRefresh: boolean = true): Promise<void> {
    this.transferAttachment = undefined
    try {
      if (this.loadedArticleId <= 0) return
      const item: LiteratureItem | null = await DBHelper.queryActiveLiteratureItemById(this.loadedArticleId)
      if (item === null || token !== this.loadToken) return
      this.readerTitle = item.title ?? ''
      const context: common.UIAbilityContext | undefined = this.getUIContext()?.getHostContext() as common.UIAbilityContext | undefined
      if (!context) return
      // Restored tabs bypass the library's double-click handler. Resolve the
      // primary again and only hand a usable file to the viewer.
      const attachment: Attachment | null = await DBHelper.queryPrimaryAttachment(item.id)
      if (token !== this.loadToken) return
      const session = this.annotationBridge?.session
      if (session) {
        if (session.attachmentId !== undefined && session.attachmentId !== (attachment?.id ?? '')) {
          await this.refreshChangedPdf(token, allowVersionRefresh)
          return
        }
        session.attachmentId = attachment?.id ?? ''
        session.cacheEpoch = PdfTextCache.epoch(item.id)
      }
      const expectedSize: number = attachment?.fileSize ?? 0
      const rejected: Set<string> = new Set<string>()
      let pdfPath: string = attachment === null ? '' :
        await StorageService.resolveReaderAttachmentPath(attachment, context, rejected, item.filePath)
      if (token !== this.loadToken) return
      if (item.filePath && this.readablePdfSize(pdfPath, expectedSize) === 0) {
        pdfPath = StorageService.resolveLegacyFilePath(item.filePath, context, attachment?.id ?? '', false, item.id)
        if (rejected.has(pdfPath)) pdfPath = ''
        if (pdfPath && !attachment && (item.fileType === 'pdf-fragment' || item.fileType === 'pdf-fragment-known' ||
          /^Storage[\\/]/i.test(item.filePath) || item.title?.startsWith('待恢复 - '))) {
          try {
            if (await ManualPdfImportService.isUnverifiedRecovery(item, pdfPath)) pdfPath = ''
          } catch (_unavailable) {
            pdfPath = ''
          }
        }
      }
      if (token !== this.loadToken) return
      if (this.readablePdfSize(pdfPath, expectedSize) === 0 && PreferencesUtil.isCloudSyncConfigured()) {
        pdfPath = await CloudSyncService.ensureItemPdfReady(item, context)
        if (token !== this.loadToken) return
      }
      // A download can finish after another version became the primary.
      if (session) {
        const current = await DBHelper.queryPrimaryAttachment(item.id)
        if (token !== this.loadToken || session !== this.annotationBridge.session) return
        if (session.attachmentId !== (current?.id ?? '')) {
          await this.refreshChangedPdf(token, allowVersionRefresh)
          return
        }
        this.transferAttachment = current ?? undefined
      }
      await this.openPdf(pdfPath, token, expectedSize)
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'loadArticleInfo failed: ' + (e as Error).message)
    } finally {
      if (token === this.loadToken) {
        this.pdfUnavailable = !this.pdfPath
        this.isLoading = false
      }
    }
  }

  private async refreshChangedPdf(token: number, allowed: boolean): Promise<void> {
    if (token !== this.loadToken || !this.isActive || !this.layerRegistered) return
    if (!allowed) {
      // Continuous changes require a new explicit retry.
      this.transferFailed = true
      return
    }
    // Never relabel the old session. initializeReader waits for its pending
    // writes and draft retention, then loads the new version's annotations.
    this.releaseViewerDocument()
    await this.initializeReader(++this.loadToken, false)
  }

  private readablePdfSize(path: string, expectedSize: number): number {
    try {
      const size: number = path && fs.accessSync(path) ? fs.statSync(path).size : 0
      return size > 100 && (size >= expectedSize || StorageService.hasPdfEnvelope(path)) ? size : 0
    } catch (_missing) {
      return 0
    }
  }

  private async openPdf(fullPath: string, token: number, expectedSize: number): Promise<void> {
    try {
      const fileSize: number = this.readablePdfSize(fullPath, expectedSize)
      if (fileSize === 0) return
      // PDF.js returns the authoritative page count after parsing. Scanning the
      // entire file for /Type /Page markers blocks ArkUI and is unreliable for
      // compressed object streams. Only retain the path and stream on demand.
      this.totalPages = 1
      const attachmentId = this.annotationBridge?.session?.attachmentId
      const savedPage: number = PreferencesUtil.getPdfReadPage(this.loadedArticleId, attachmentId)
      this.currentPage = savedPage > 1 ? savedPage : 1
      this.pageInput = this.currentPage.toString()
      // The DB reading record is authoritative (it also carries lastReadTime
      // for the 最近阅读 list); the preference is the fast in-memory cache.
      try {
        const dbState: PdfReadingState | null =
          await DBHelper.queryPdfReadingState(this.loadedArticleId)
        if (token !== this.loadToken) return
        if (dbState !== null && dbState.currentPage > 0) {
          this.currentPage = dbState.currentPage
          this.pageInput = this.currentPage.toString()
          if (Number.isFinite(dbState.zoomScale) && dbState.zoomScale > 0) {
            this.zoomScale = Math.max(0.25, Math.min(4, dbState.zoomScale))
          }
          if (dbState.fitMode === 'width' || dbState.fitMode === 'custom') this.fitMode = dbState.fitMode
          if (dbState.viewMode === 'continuous' || dbState.viewMode === 'spread') this.viewMode = dbState.viewMode
        }
      } catch (_stateError) {
      }
      if (token !== this.loadToken) return
      if (attachmentId !== undefined) this.sidebarMode = PreferencesUtil.getPdfSidebar(this.loadedArticleId, attachmentId)
      this.pdfPath = fullPath
      this.pdfFileSize = fileSize
      if (this.webPageReady && this.isActive) {
        this.sendPdfToViewer()
      }
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'openPdf failed: ' + (e as Error).message)
    }
  }

  private onPageRequest(): void {
    if (!this.pageRequest) {
      this.appliedPageRequest = 0
      return
    }
    if (!this.viewerReady || !this.isActive || !this.totalPages || this.pageRequest === this.appliedPageRequest) return
    this.appliedPageRequest = this.pageRequest
    const version = this.annotationBridge?.session?.attachmentId
    if (this.pageSource && (version ? this.pageSource !== 'pdf:' + version :
      version !== '' || !this.pageSource.startsWith('item:'))) {
      this.showToastMessage(this.trLabel('会话与当前 PDF 版本不一致', 'This chat belongs to a different PDF.'))
      return
    }
    const page: number = Math.abs(this.pageRequest)
    if (page > this.totalPages || this.trEditing) {
      this.showToastMessage(this.trEditing ? this.trLabel('请先完成当前批注', 'Finish the current note first') :
        this.trLabel('原文页码超出范围', 'Source page is out of range'))
      return
    }
    this.versionsOpen = false
    if (this.trPanelOpen) this.closeTranslation()
    this.goToPage(page)
  }

  private goToPage(page: number): void {
    if (this.totalPages <= 0) return
    const upperBound: number = this.totalPages > 0 ? this.totalPages : page
    this.currentPage = Math.max(1, Math.min(page, upperBound))
    this.pageInput = this.currentPage.toString()
    if (this.viewerReady) {
      this.runViewerScript('window.renderPage(' + this.currentPage.toString() + ')')
    }
  }

  /**
   * runJavaScript with a hard timeout: on a wedged page the ArkWeb promise
   * never settles, which used to freeze the transfer loop forever. A timeout
   * turns that into a catchable error and the viewer shows a load failure.
   */
  private runJs(script: string, timeoutMs: number): Promise<string> {
    return new Promise<string>((resolve: (v: string) => void, reject: (e: Error) => void) => {
      const timerId: number = setTimeout((): void => {
        reject(new Error(`runJavaScript timeout (${timeoutMs}ms)`))
      }, timeoutMs)
      this.controller.runJavaScript(script).then((value: string): void => {
        clearTimeout(timerId)
        resolve(value)
      }).catch((e: Error): void => {
        clearTimeout(timerId)
        reject(e)
      })
    })
  }

  /**
   * Wait until the viewer page's inline scripts are really defined.
   * runJavaScript against a not-yet-loaded page resolves null with a console
   * TypeError instead of rejecting, so the whole transfer can silently no-op
   * (observed on tabs restored after an app restart).
   */
  private async waitForViewerScript(token: number): Promise<boolean> {
    const deadline = Date.now() + 12000
    for (let i: number = 0; i < 120 && Date.now() < deadline; i++) {
      if (token !== this.loadToken) return false
      try {
        // JSON probe + substring test: ArkWeb may return string results with
        // surrounding quotes, so a strict === 'true' comparison never matches.
        // runJs adds a hard timeout — a wedged page must not hang the gate.
        const defined: string = await this.runJs(
          'JSON.stringify(typeof window.beginPdfTransfer === "function")', 4000)
        if (i === 0) {
          hilog.info(DOMAIN, TAG, `[inst${this.instanceId}] viewer script probe: ${JSON.stringify(defined)}`)
        }
        if (defined !== null && defined.indexOf('true') >= 0) {
          return true
        }
      } catch (_e) {
      }
      await new Promise<void>((resolve: () => void): void => {
        setTimeout((): void => { resolve() }, i < 4 ? 50 : 500)
      })
    }
    return false
  }

  private async sendPdfToViewer(): Promise<void> {
    if (!this.layerRegistered || !this.isActive || this.viewerReady || this.pdfPath.length === 0 ||
      this.pdfFileSize <= 100 || this.activeTransferToken !== 0) return
    if (this.transferRetryTimer >= 0) {
      clearTimeout(this.transferRetryTimer)
      this.transferRetryTimer = -1
    }
    const token: number = this.loadToken
    const transferPath: string = this.pdfPath
    const expectedFileSize: number = this.pdfFileSize
    this.activeTransferToken = token
    let file: fs.File | null = null
    let chunkIndex: number = 0
    let transferredBytes: number = 0
    const signal = ++this.transferSequence
    let wake: (() => void) | undefined
    let notified = false
    const readyEvent = (id: number, transfer: number): void => {
      if (token !== this.loadToken || transfer !== signal || id !== this.annotationBridge.session?.id) return
      notified = true
      wake?.()
    }
    try {
      // Gate the transfer on the page script; onPageEnd can fire before the
      // inline functions exist on restored tabs.
      const scriptReady: boolean = await this.waitForViewerScript(token)
      if (token !== this.loadToken) return
      if (!scriptReady) {
        throw new Error('viewer page script not ready')
      }
      const hostContext = this.getUIContext().getHostContext() as common.UIAbilityContext
      const expectedChunks: number = Math.ceil(expectedFileSize / PDF_TRANSFER_CHUNK_SIZE)
      await this.runJs(
        "window.configureReader('" + this.viewMode + "', " + this.zoomScale.toString() + ", '" + this.fitMode + "');" +
        this.readerThemeScript(this.activeReaderTheme()) + ';' +
        'window.setViewerMessages(' + JSON.stringify({
          released: I18nUtil.getString(hostContext, $r('app.string.pdf_viewer_released').id),
          invalidSize: I18nUtil.getString(hostContext, $r('app.string.pdf_viewer_invalid_size').id),
          transferring: I18nUtil.getString(hostContext, $r('app.string.pdf_viewer_transferring').id),
          notStarted: I18nUtil.getString(hostContext, $r('app.string.pdf_viewer_not_started').id),
          wrongOrder: I18nUtil.getString(hostContext, $r('app.string.pdf_viewer_wrong_order').id),
          overflow: I18nUtil.getString(hostContext, $r('app.string.pdf_viewer_overflow').id),
          parsing: I18nUtil.getString(hostContext, $r('app.string.pdf_viewer_parsing').id),
          incomplete: I18nUtil.getString(hostContext, $r('app.string.pdf_viewer_incomplete').id),
          loadFailed: I18nUtil.getString(hostContext, $r('app.string.pdf_viewer_load_failed_prefix').id),
          outline: I18nUtil.getString(hostContext, $r('app.string.pdf_outline').id),
          thumbnails: I18nUtil.getString(hostContext, $r('app.string.pdf_thumbnails').id),
          outlineLoading: I18nUtil.getString(hostContext, $r('app.string.pdf_outline_loading').id),
          outlineEmpty: I18nUtil.getString(hostContext, $r('app.string.pdf_outline_empty').id),
          marks: I18nUtil.getString(hostContext, $r('app.string.reader_adapt_marks').id),
          empty: I18nUtil.getString(hostContext, $r('app.string.reader_adapt_empty').id),
          copy: I18nUtil.getString(hostContext, $r('app.string.reader_adapt_copy').id),
          translate: I18nUtil.getString(hostContext, $r('app.string.reader_adapt_translate').id),
          note: I18nUtil.getString(hostContext, $r('app.string.reader_adapt_note').id),
          text: I18nUtil.getString(hostContext, $r('app.string.pdf_text').id),
          textHighlight: I18nUtil.getString(hostContext, $r('app.string.pdf_highlight').id),
          underline: I18nUtil.getString(hostContext, $r('app.string.pdf_underline').id),
          area: I18nUtil.getString(hostContext, $r('app.string.reader_adapt_area').id),
          ink: I18nUtil.getString(hostContext, $r('app.string.reader_adapt_ink').id),
          filter: I18nUtil.getString(hostContext, $r('app.string.reader_adapt_filter').id),
          colors: I18nUtil.getString(hostContext, $r('app.string.reader_adapt_colors').id),
          page: I18nUtil.getString(hostContext, $r('app.string.reader_adapt_page').id),
          follow: I18nUtil.getString(hostContext, $r('app.string.reader_adapt_follow').id),
          close: I18nUtil.getString(hostContext, $r('app.string.pdf_close_sidebar').id)
        }) + ');' +
        'window.beginPdfTransfer(' + expectedChunks.toString() + ', ' + this.currentPage.toString() + ', ' +
          expectedFileSize.toString() + ')', 8000)
      if (token !== this.loadToken) return
      const session: ReaderAnnotationSession | null = this.annotationBridge.session
      if (session === null) return
      file = fs.openSync(transferPath, fs.OpenMode.READ_ONLY)
      const owner = this.loadedArticleId
      const attachment = this.transferAttachment
      const identity = ReaderPdfChunks.identity(attachment, owner, session.cacheEpoch, transferPath,
        hostContext.filesDir, expectedFileSize, file.fd)
      let chunks = ReaderPdfChunks.acquire(owner, identity)
      const cached: boolean = chunks !== undefined && chunks.parts.length === expectedChunks
      hilog.info(DOMAIN, TAG, `[inst${this.instanceId}] sendPdfToViewer: size=${expectedFileSize}, cached=${cached}`)
      const helper: util.Base64Helper = new util.Base64Helper()
      let batching: boolean = !this.transferRetryUsed
      while (transferredBytes < expectedFileSize) {
        if (token !== this.loadToken) return
        const batch: string[] = []
        while (batch.length < (batching ? 2 : 1) && transferredBytes < expectedFileSize) {
          const readSize = Math.min(PDF_TRANSFER_CHUNK_SIZE, expectedFileSize - transferredBytes)
          if (cached && chunks) {
            batch.push(chunks.parts[chunkIndex + batch.length])
            transferredBytes += readSize
          } else {
            const chunk = new Uint8Array(readSize)
            const bytesRead = await fs.read(file.fd, chunk.buffer)
            if (token !== this.loadToken) return
            if (bytesRead <= 0 || bytesRead > readSize) throw new Error('Unexpected PDF read length')
            // Unusually short provider reads remain supported but cannot
            // populate the fixed-size cache or build an unbounded parts list.
            if (bytesRead !== readSize) chunks = undefined
            const encoded = await helper.encodeToString(bytesRead === readSize ? chunk : chunk.slice(0, bytesRead))
            if (token !== this.loadToken) return
            batch.push(encoded)
            chunks?.add(encoded)
            transferredBytes += bytesRead
          }
        }
        const next = chunkIndex + batch.length
        if (batch.length > 1) {
          let ack = ''
          try {
            ack = this.normalizeJavaScriptResult(await this.runJs(
              'window.appendPdfChunkBatch(' + chunkIndex + ',' + JSON.stringify(batch) + ')', 8000))
          } catch (_unsupported) {
          }
          if (token !== this.loadToken) return
          if (ack === String(next)) {
            chunkIndex = next
          } else {
            // A rejected large command can have succeeded partially. Resume
            // at the viewer's actual cursor, never replay an accepted part.
            batching = false
            const cursor = this.normalizeJavaScriptResult(await this.runJs('window.pdfTransferCursor()', 3000))
            if (token !== this.loadToken) return
            if (!/^\d+$/.test(cursor) || Number(cursor) < chunkIndex || Number(cursor) > next) {
              throw new Error('Invalid PDF transfer acknowledgement')
            }
            chunkIndex = Number(cursor)
          }
        }
        while (chunkIndex < next) {
          await this.runJs('window.appendPdfChunk(' + chunkIndex + ',' +
            JSON.stringify(batch[batch.length - (next - chunkIndex)]) + ')', 8000)
          if (token !== this.loadToken) return
          chunkIndex++
        }
        if (chunkIndex % 8 === 0) {
          hilog.info(DOMAIN, TAG, `[inst${this.instanceId}] sendPdfToViewer: chunk ${chunkIndex}, bytes ${transferredBytes}/${expectedFileSize}`)
          await new Promise<void>((resolve: () => void): void => {
            setTimeout((): void => { resolve() }, 0)
          })
        }
      }
      hilog.info(DOMAIN, TAG, `sendPdfToViewer: all ${chunkIndex} chunks sent, total=${transferredBytes}`)
      if (token !== this.loadToken || session !== this.annotationBridge.session) return
      if (transferredBytes !== expectedFileSize || (identity && ReaderPdfChunks.identity(attachment, owner,
        session.cacheEpoch, transferPath, hostContext.filesDir, expectedFileSize, file.fd) !== identity)) {
        throw new Error('PDF file changed or ended during transfer')
      }
      fs.closeSync(file)
      file = null
      // ArkWeb does not await a JavaScript Promise result on this platform. Load annotations before
      // starting the asynchronous PDF parse so the first render always sees the persisted collection.
      this.annotationBridge.onDocumentReady = readyEvent
      await this.runJs('window.loadAnnotations(' + session.json + ', ' +
        session.id.toString() + ', ' + session.revision.toString() + ', ' + session.readOnly.toString() + ');' +
        "window.setAnnotationTool('select', '" + this.highlightColor + "', " +
          JSON.stringify('Text Note') + ');' +
        "window.setSelectionColor('rgba(113,173,253,0.42)');window.finishPdfTransfer(" + signal + ')', 8000)
      // ArkWeb does not await page promises. An event wakes the probe early;
      // polling remains authoritative for old or unavailable proxies.
      const deadline = Date.now() + 20000
      let ready: boolean = false
      let readyPages: number = 0
      let parseError: string = ''
      for (let attempt: number = 0; attempt < 40 && Date.now() < deadline; attempt++) {
        if (token !== this.loadToken) return
        if (!notified) {
          await new Promise<void>((resolve: () => void): void => {
            const timer = setTimeout(resolve, 500)
            wake = (): void => { clearTimeout(timer); resolve() }
          })
        }
        wake = undefined
        notified = false
        if (token !== this.loadToken) return
        try {
          const flagJson: string = await this.runJs(
            'JSON.stringify({ready: window.__pdfReady === true, error: window.__pdfParseError || null, ' +
              'pages: window.documentHandle ? window.documentHandle.numPages : 0, page: window.currentPage, ' +
              'hasFinish: (typeof window.finishPdfTransfer !== "undefined"), ' +
              'url: String(location.href).substring(String(location.href).length - 40)})', 3000)
          if (token !== this.loadToken || session !== this.annotationBridge.session) return
          const normalizedFlags: string = this.normalizeJavaScriptResult(flagJson)
          const flags: Record<string, Object> = JSON.parse(normalizedFlags) as Record<string, Object>
          if (attempt % 8 === 0) {
            hilog.info(DOMAIN, TAG, `[inst${this.instanceId}] poll ${attempt}: ${flagJson}`)
          }
          if (flags['error'] !== null && flags['error'] !== undefined) {
            parseError = flags['error'] as string
            break
          }
          if (flags['ready'] === true) {
            // Publish the rendered position with the first frame. A zero
            // page count otherwise disables navigation until the next poll.
            const count = Number(flags['pages'])
            const page = Number(flags['page'])
            if (Number.isSafeInteger(count) && count > 0) {
              readyPages = count
              if (Number.isSafeInteger(page) && page > 0 && page <= count) this.currentPage = page
            }
            ready = true
            break
          }
        } catch (pollError) {
          hilog.warn(DOMAIN, TAG, `viewer poll failed: ${(pollError as Error).message}`)
        }
      }
      if (!ready) {
        throw new Error(parseError.length > 0 ? `viewer parse failed: ${parseError}` :
          'viewer did not finish rendering within 20s')
      }
      if (token !== this.loadToken) return
      chunks?.publish()
      this.annotationMode = 'select'
      this.toolCommand++
      this.saveStatus = session.saveStatus()
      this.totalPages = readyPages
      this.viewerReady = true
      if (this.pageRequest && this.pageRequest !== this.appliedPageRequest) this.onPageRequest()
      this.updateTranslationEntry()
      if (this.pdfSearchActive && this.pdfSearchQuery.trim().length > 0) {
        this.performPdfSearch(this.pdfSearchQuery)
      }
      this.pageInput = this.currentPage.toString()
      hilog.info(DOMAIN, TAG, 'PDF.js viewer ready (render confirmed)')
      // Restore the sidebar if it was open before the document was released
      // (tab switch or transfer retry keeps the user's reading context).
      if (this.sidebarMode.length > 0) {
        this.controller.runJavaScript(
          "window.setSidebarVisible('" + this.sidebarMode + "')").catch((error: Error): void => {
          hilog.warn(DOMAIN, TAG, 'restore sidebar failed: ' + error.message)
        })
      }
      // A retained cache entry owns the same private file and version. Never
      // infer a hit from an article id alone after an attachment replacement.
      if (session.attachmentId !== undefined && this.layerRegistered) this.restorePanel(session)
      const extracted = chunks && (chunks.emptyText || (chunks.textStamp.length > 0 &&
        await PdfTextCache.matches(hostContext, owner, session.cacheEpoch, chunks.textStamp)))
      if (token !== this.loadToken || session !== this.annotationBridge.session) return
      if (!extracted) {
        this.controller.runJavaScript('window.beginTextExtraction()').catch((): void => {})
        this.pollTextCache(token, chunks)
      }
    } catch (e) {
      hilog.error(DOMAIN, TAG, `[inst${this.instanceId}] sendPdfToViewer failed at chunk=${chunkIndex}, bytes=${transferredBytes}/${expectedFileSize}: ${(e as Error).message}`)
      if (token !== this.loadToken || !this.layerRegistered || !this.isActive || this.viewerReady) return
      if (!this.transferRetryUsed) {
        this.transferRetryUsed = true
        this.transferRetryTimer = setTimeout((): void => {
          this.transferRetryTimer = -1
          if (token !== this.loadToken || !this.layerRegistered || this.pdfPath !== transferPath ||
            this.viewerReady || this.activeTransferToken !== 0 || !this.webPageReady || !this.isActive) return
          this.sendPdfToViewer()
        }, 1500)
        return
      }
      // Rebuild ArkWeb on explicit retry. Never finish a partial transfer or
      // call back into a document that already completed a different load.
      this.webPageReady = false
      this.pdfPath = ''
      this.transferFailed = true
      this.pdfUnavailable = true
    } finally {
      if (this.annotationBridge.onDocumentReady === readyEvent) this.annotationBridge.onDocumentReady = null
      if (file !== null) {
        try { fs.closeSync(file) } catch (_e) {}
      }
      if (this.activeTransferToken === token) {
        this.activeTransferToken = 0
      }
    }
  }


  private async pollTextCache(token: number, chunks?: ReaderPdfChunks): Promise<void> {
    for (let i: number = 0; i < 60; i++) {
      if (token !== this.loadToken) return
      await new Promise<void>((resolve: () => void): void => {
        setTimeout((): void => { resolve() }, 500)
      })
      if (token !== this.loadToken) return
      try {
        const flagJson: string = await this.controller.runJavaScript(
          'JSON.stringify({ready: window.__textReady === true, err: window.__textError || null})')
        const normalizedFlags: string = this.normalizeJavaScriptResult(flagJson)
        const flags: Record<string, Object> = JSON.parse(normalizedFlags) as Record<string, Object>
        if (flags['err'] !== null && flags['err'] !== undefined) return
        if (flags['ready'] === true) {
          const rawText: string = await this.controller.runJavaScript('String(window.__pdfText || "")')
          if (token !== this.loadToken) return
          const text: string = this.normalizeJavaScriptResult(rawText)
          if (text.trim() && this.loadedArticleId > 0) {
            hilog.info(DOMAIN, TAG, `text cached: article=${this.loadedArticleId} ` +
              `chars=${text.length}`)
            const ctx: common.UIAbilityContext | undefined =
              AppStorage.get<common.UIAbilityContext>('abilityContext')
            if (ctx !== undefined) {
              const stamp = PdfTextCache.writeStamped(ctx, this.loadedArticleId, text,
                this.annotationBridge.session?.cacheEpoch)
              if (chunks) chunks.textStamp = stamp
            }
          } else if (chunks && token === this.loadToken) {
            chunks.emptyText = true
          }
          return
        }
      } catch (_e) {
        return
      }
    }
  }

  /** Close the inline annotation/context overlay. */
  private dismissReaderPopup(): void {
    this.popupMode = ''
    this.annotationPopupVisible = false
    this.annotationPopupIdJson = ''
    if (this.contextMenuResult) {
      this.contextMenuResult.closeContextMenu()
      this.contextMenuResult = undefined
    }
  }

  private translationSettingsChanged(): void {
    this.closeTranslation()
    this.trMode = this.translateEnabled ? PreferencesUtil.getPdfTranslationMode() : 'off'
    this.trDelay = PreferencesUtil.getPdfTranslationDelay()
    this.trMin = PreferencesUtil.getPdfTranslationMinLength()
    this.trWords = PreferencesUtil.getPdfTranslationWords()
    this.trPreference = PreferencesUtil.getPdfTranslationDisplay()
    this.updateTranslationEntry()
  }

  private updateTranslationEntry(): void {
    this.trPolicy = new PdfTranslationPolicy()
    this.runViewerScript('window.setTranslationEnabled(' + (this.trMode !== 'off').toString() + ')')
  }

  private closeTranslation(suppress: boolean = true): void {
    if (suppress) this.trPolicy.suppress()
    this.trSeq++
    this.trBusy = false
    this.trEditing = false
    this.trSaving = false
    this.trPanelOpen = false
    this.adjustSelectionInset(0)
    this.trSelection = null
    this.trDraft = ''
    this.trRaw = ''
    this.trResult = ''
    this.trError = ''
  }

  private pauseForAnnotation(): void {
    this.trPolicy.suppress()
    if (!this.trPanelOpen || this.trEditing) return
    if (this.trLayout === 'side' && !this.trBusy) {
      this.trOriginal = true
      this.trCanAnnotate = false
      return
    }
    this.closeTranslation()
  }

  private translationBlocked(): boolean {
    return this.annotationMode !== 'select' || this.popupMode.length > 0 ||
      this.showAnnotationColorPicker || this.showReaderThemePicker || this.annotationPopupVisible
  }

  /** Poll the in-page selection; remember the reading page while at it. */
  private async pollSelection(fromEvent: boolean = false): Promise<void> {
    if (!this.viewerReady || !this.isActive || this.versionsOpen || this.resumingDraft) return
    const token: number = this.loadToken
    if (this.selectionPollToken === token) {
      if (fromEvent) this.selectionPollPending = true
      return
    }
    this.selectionPollToken = token
    this.selectionPollPending = false
    const session = this.annotationBridge.session
    const command: number = this.toolCommand
    const revision: number = this.translationRevision
    const pageAtRequest = this.currentPage
    try {
      const raw: string = await this.runJs('window.getSelectionText()', 3000)
      if (token !== this.loadToken || session !== this.annotationBridge.session) return
      const normalized: string = this.normalizeJavaScriptResult(raw)
      if (!this.isActive || !this.viewerReady || this.versionsOpen || this.resumingDraft) return
      const info: PdfSelectionInfo = JSON.parse(normalized) as PdfSelectionInfo
      if (info.copy) {
        const data: pasteboard.PasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, info.copy)
        pasteboard.getSystemPasteboard().setData(data).catch((err: Error) => {
          hilog.warn(DOMAIN, TAG, 'PDF copy failed: ' + err.message)
        })
      }
      const page: number = info.page
      // A selection reply can observe a turn before the slower viewer poll.
      // Keep the close fallback current, without undoing a later explicit jump.
      if (this.currentPage === pageAtRequest && Number.isSafeInteger(page) && page > 0 &&
        page <= this.totalPages && this.loadedArticleId > 0) {
        if (page !== this.currentPage) {
          this.currentPage = page
          if (!this.isEditingPage) this.pageInput = page.toString()
        }
        if (page !== this.lastSavedPage || (this.retryReadingAt > 0 && Date.now() >= this.retryReadingAt)) {
          this.persistReadingState(page)
        }
      }
      if (command !== this.toolCommand || revision !== this.translationRevision) {
        info.blocked = true
        info.translate = false
      }
      this.consumeSelection(info)
    } catch (e) {
      hilog.warn(DOMAIN, TAG,
        `[inst${this.instanceId}] pollSelection failed: ` + (e as Error).message)
    } finally {
      if (this.selectionPollToken === token) {
        this.selectionPollToken = -1
        if (this.selectionPollPending && this.loadToken === token && this.annotationBridge.session === session) {
          this.pollSelection()
        }
      }
    }
  }

  // Stay on the clicked side of the hinge, or on the larger free pane if
  // docking a panel has left too little space for the controls.
  private clampPopupX(anchorX: number): number {
    const w = this.popupViewportWidth()
    const seam = (this.workspaceWidth || w) / 2 - (this.readerInsetLeft || 0)
    let left = 8
    let right = w - 8
    if (this.fold?.expanded && seam > 0 && seam < w) {
      const placeLeft = anchorX < seam ? seam >= 184 || seam >= w - seam :
        w - seam < 184 && seam > w - seam
      if (placeLeft) right = seam - 8
      else left = seam + 8
    }
    this.annotationPopupWidth = Math.max(1, Math.min(288, right - left))
    return Math.max(left, Math.min(anchorX, right - this.annotationPopupWidth))
  }

  private popupViewportWidth(): number {
    const pane = this.trPanelOpen && this.trLayout === 'side' ? this.trWidth : 0
    return Math.max(1, this.readerToolbarWidth - pane)
  }

  private popupHeightLimit(): number {
    return Math.max(1, this.readerAreaHeight - 30)
  }

  private repositionPopup(): void {
    if (!this.annotationPopupVisible || !(this.readerAreaHeight > 0)) return
    const height = Math.min(this.popupBodyHeight || 152, this.popupHeightLimit()) + 14
    this.annotationPopupX = this.clampPopupX(this.popupAnchorX * this.popupViewportWidth())
    this.annotationPopupY = Math.max(8, Math.min(this.popupAnchorY * this.readerAreaHeight,
      this.readerAreaHeight - height - 8))
  }

  /** Clamp value into [lo, hi]; an inverted range (tiny areas) keeps lo. */
  private clampPanelCoord(value: number, lo: number, hi: number): number {
    return Math.min(Math.max(value, lo), Math.max(hi, lo))
  }

  private consumeSelection(info: PdfSelectionInfo): void {
    const covered: boolean = !this.focusMode && this.sidebarMode.length > 0 &&
      this.readerToolbarWidth < PdfTranslationPolicy.sidebarBreakpoint
    const blocked: boolean = this.translationBlocked() || (covered && !info.translate)
    const start: boolean = this.trPolicy.shouldStart(info, this.trMode, blocked || this.trEditing,
      this.trDelay, this.trMin, this.trWords, Date.now())
    const previous: PdfSelectionInfo | null = this.trSelection
    if (this.trEditing) {
      // Native text input may collapse the web selection. A new actual
      // range invalidates the anchor, never the user's draft.
      if (previous && info.text && previous.selectionId !== info.selectionId) this.trCanAnnotate = false
      return
    }
    if (start && this.translateEnabled) {
      if (covered) this.toggleSidebar()
      this.adjustSelectionInset(0)
      this.trSelection = info
      this.trRaw = info.text.trim()
      this.trDraftSaved = !!PdfTranslationPolicy.draft(this.translationDraftKey())
      this.trPage = info.selectionPage || info.page
      this.trTruncated = info.truncated
      this.trCanAnnotate = info.canAnnotate && !info.truncated
      this.trExpanded = false
      this.trCollapsed = false
      this.trMoved = false
      this.trOriginal = false
      this.trPanelOpen = true
      this.placeTranslation()
      this.trOriginal = this.trLayout === 'side'
      if (this.trDraftSaved && this.trCanAnnotate && !this.annotationsReadOnly) {
        // A recovered note does not need a network request. Keep the source
        // on this device until the user explicitly asks to translate again.
        this.trSeq++
        this.trBusy = false
        this.trError = ''
        this.trResult = ''
        this.trService = PreferencesUtil.getTranslateService()
        this.trOriginal = true
        return
      }
      this.runPanelTranslate(PreferencesUtil.getTranslateService(), false)
      return
    }
    if (!previous || !this.trPanelOpen) return
    if (!this.translateEnabled || this.trMode === 'off') {
      this.closeTranslation()
      return
    }
    if (blocked || info.blocked || info.copied || info.copy || info.suppress) {
      this.pauseForAnnotation()
      return
    }
    if (info.selectionId !== previous.selectionId || info.text.trim() !== this.trRaw) {
      // A pinned, completed translation remains a reference while annotating.
      // Never let an outstanding response paint over a later selection.
      if (!info.text && this.trLayout === 'side' && !info.pointerActive) return
      if (this.trLayout === 'side' && !this.trBusy) {
        this.trOriginal = true
        this.trCanAnnotate = false
        return
      }
      // The policy is already tracking the next selection. Invalidate only
      // the old result, without consuming the new selection's pending timer.
      this.closeTranslation(false)
    } else if (this.trLayout === 'float' && !this.trMoved) {
      this.trSelection = info
      this.placeTranslation()
    }
  }

  private adjustSelectionInset(ratio: number): void {
    if (ratio === this.trInset) return
    this.trInset = ratio
    if (this.trSelection) {
      this.runViewerScript('window.revealTranslationSelection(' + this.trSelection.selectionId + ',' + ratio + ')')
    }
  }

  private onReaderSidebarChanged(): void {
    if (this.layerRegistered) this.publishLayer()
    if (this.trPanelOpen) {
      if (!this.focusMode && this.sidebarMode && this.readerToolbarWidth < PdfTranslationPolicy.sidebarBreakpoint && !this.trEditing) {
        this.closeTranslation()
      } else {
        this.placeTranslation()
      }
    }
    this.repositionPopup()
  }

  private placeTranslation(): void {
    const w: number = this.readerToolbarWidth
    const h: number = this.readerAreaHeight
    if (w <= 0 || h <= 0 || !this.trSelection) return
    const side = this.focusMode ? '' : this.sidebarMode
    if (w < PdfTranslationPolicy.sidebarBreakpoint && side && !this.trEditing) {
      this.closeTranslation()
      return
    }
    // The Web surface ends where the panel starts. No width is reserved
    // between them on an unfolded display.
    const seam = (this.workspaceWidth || w) / 2 - (this.readerInsetLeft || 0)
    const expanded = this.fold?.expanded === true
    const acrossFold: boolean = PdfTranslationPolicy.splitAtFold(w, expanded,
      side.length > 0, this.trPreference, this.trEditing) &&
      seam >= (side ? PdfTranslationPolicy.sidebarBreakpoint : 320) && w - seam >= 320
    let layout: string = acrossFold ? 'side' : PdfTranslationPolicy.layout(w, h, this.trPreference,
      side.length > 0, this.trEditing)
    if (expanded && !acrossFold && layout === 'side') layout = 'bottom'
    const width: number = Math.min(366, w - 20)
    const height: number = Math.min(this.trOriginal || this.trRaw.length > 220 ? 344 : 278, h - 16)
    if (layout === 'float') {
      const xy: number[] = PdfTranslationPolicy.anchor(this.trSelection, w, h, width, height)
      if (!this.trMoved && xy.length === 0) {
        layout = 'bottom'
      } else {
        this.trWidth = width
        this.trHeight = height
        this.trPanelX = this.trMoved ? this.clampPanelCoord(this.trPanelX, 8, w - width - 8) : xy[0]
        this.trPanelY = this.trMoved ? this.clampPanelCoord(this.trPanelY, 8, h - height - 8) : xy[1]
      }
    }
    if (layout !== 'bottom') this.trCollapsed = false
    if (layout === 'side') {
      this.trWidth = acrossFold ? w - seam :
        Math.min(this.trSideSize, w - 400 - (side ? PdfTranslationPolicy.sidebarReserve : 0))
      this.trHeight = h
      this.trPanelX = w - this.trWidth
      this.trPanelY = 0
    } else if (layout === 'bottom') {
      const inset: number = side && w >= PdfTranslationPolicy.sidebarBreakpoint ?
        PdfTranslationPolicy.sidebarReserve : 0
      this.trWidth = w - inset
      const large: boolean = this.trEditing || this.trExpanded
      this.trHeight = PdfTranslationPolicy.sheetHeight(h, this.ui.control, large, this.trCollapsed && !this.trEditing)
      this.trPanelX = side === 'marks' ? 0 : inset
      this.trPanelY = h - this.trHeight
    }
    this.trLayout = layout
    this.adjustSelectionInset(layout === 'bottom' ? this.trHeight / h : 0)
  }

  private runPanelTranslate(service: string, force: boolean): void {
    if (!this.trPanelOpen || this.trEditing || this.translationBlocked() || !this.translateEnabled) return
    const seq: number = ++this.trSeq
    const token: number = this.loadToken
    const current = (): boolean => seq === this.trSeq && token === this.loadToken &&
      this.isActive && this.trPanelOpen && this.translateEnabled && !this.trEditing
    this.trBusy = true
    this.trRequested = service
    this.trService = service
    this.trResult = ''
    this.trError = ''
    TranslateManager.translate(this.trRaw, {
      service: service,
      force: force,
      isCurrent: current,
      onService: (id: string): void => {
        if (current()) {
          this.trService = id
          this.trResult = ''
        }
      },
      onPartial: (text: string): void => {
        if (current()) this.trResult = text
      }
    }).then((result: string): void => {
      if (!current()) return
      this.trResult = result
      this.trBusy = false
    }).catch((e: Error): void => {
      if (!current()) return
      this.trError = e.message || this.uiTrFailed
      this.trResult = ''
      this.trBusy = false
    })
  }

  private translationDraftKey(): string {
    return PdfTranslationPolicy.draftKey(this.loadedArticleId,
      this.annotationBridge.session?.attachmentId || this.pdfPath, this.trSelection)
  }

  private draftFailed(): boolean {
    return this.draftStatusVersion >= 0 && PdfTranslationPolicy.failedFor(this.translationDraftKey())
  }

  private keepTranslationDraft(): void {
    const key: string = this.translationDraftKey()
    if (!key) return
    PdfTranslationPolicy.retain(key, this.trDraft, this.trColor, this.trHighlight)
    this.trDraftSaved = true
  }

  private editTranslationDraft(text: string, color: string, highlight: boolean): void {
    if (!this.trEditing || this.trSaving) return
    this.trDraft = text
    this.trColor = color
    this.trHighlight = highlight
    this.keepTranslationDraft()
  }

  private startTranslationNote(): void {
    if (!this.trCanAnnotate || this.annotationsReadOnly ||
      this.translationBlocked() || this.trTruncated || !this.trSelection) return
    const draft = PdfTranslationPolicy.draft(this.translationDraftKey())
    if (!draft && (this.trBusy || !this.trResult)) return
    this.trSeq++
    this.trBusy = false
    this.trDraft = draft?.text ?? this.trResult
    this.trColor = draft?.color ?? this.highlightColor
    this.trHighlight = draft?.highlight ?? true
    this.keepTranslationDraft()
    this.runViewerScript('window.hideSelectionColorMenu()')
    this.trEditing = true
    this.trPolicy.suppress()
    this.placeTranslation()
  }

  private async leaveTranslationNote(): Promise<void> {
    if (!this.trEditing || this.trSaving) return
    const seq = this.trSeq
    const key = this.translationDraftKey()
    const draft = this.trDraft
    const snapshot = PdfTranslationPolicy.draft(key) ?? null
    try {
      const result = await this.getUIContext().getPromptAction().showDialog({
        title: this.trLabel('关闭翻译批注？', 'Close translation note?'),
        message: this.draftFailed() ? this.trLabel('本地暂存失败，请保存或复制内容。', 'Local storage failed. Save or copy this text.') :
          this.trLabel('草稿在本机暂存，重新选择相同原文即可继续编辑。',
            'Drafts stay on this device. Select the same passage to resume.'),
        buttons: [
          { text: this.trLabel('继续编辑', 'Keep editing'), color: this.fontSecondary },
          { text: this.trLabel('放弃草稿', 'Discard draft'), color: this.fontError },
          { text: this.trLabel('保存批注', 'Save note'), color: this.brandPrimary }
        ]
      })
      if (!this.trEditing || this.trSaving || this.trSeq !== seq || key !== this.translationDraftKey() ||
        draft !== this.trDraft || (PdfTranslationPolicy.draft(key) ?? null) !== snapshot) return
      if (result.index === 1) {
        const discarded = await PdfTranslationPolicy.accepted(key, draft, snapshot)
        if (this.trSeq !== seq || this.trDraft !== draft || this.translationDraftKey() !== key ||
          PdfTranslationPolicy.draft(key)) return
        if (!discarded) {
          this.showToastMessage(this.trLabel('本地草稿清理失败，下次打开时将重试', 'Draft cleanup failed. Will retry on reopen.'))
        }
        this.trDraftSaved = false
        this.trEditing = false
        this.placeTranslation()
      } else if (result.index === 2) {
        if (!this.trCanAnnotate || this.annotationsReadOnly || !draft.trim()) {
          this.showToastMessage(this.trLabel('无法保存，请检查内容和原文选区', 'Check the note and selection before saving'))
          return
        }
        await this.saveTranslationNote()
      }
    } catch (_dismissed) {}
  }

  private async saveTranslationNote(): Promise<void> {
    const session: ReaderAnnotationSession | null = this.annotationBridge.session
    if (!this.trEditing || this.trSaving || !this.trCanAnnotate || this.annotationsReadOnly ||
      !this.trSelection || !session || !this.trDraft.trim() || this.translationBlocked()) return
    const token: number = this.loadToken
    const seq: number = this.trSeq
    const before: number = session.revision
    const draftKey: string = this.translationDraftKey()
    const draftText: string = this.trDraft
    const snapshot = PdfTranslationPolicy.draft(draftKey) ?? null
    this.trSaving = true
    try {
      const script: string = 'window.addTranslationNote(' + this.trSelection.selectionId + ',' +
        JSON.stringify(this.trDraft) + ',' + JSON.stringify(this.trColor) + ',' + this.trHighlight + ')'
      const answer: string = this.normalizeJavaScriptResult(await this.runJs(script, 4000))
      if (token !== this.loadToken || this.annotationBridge.session !== session) return
      if (answer !== 'ok') {
        if (answer === 'stale' || answer === 'readonly') this.trCanAnnotate = false
        this.showToastMessage(this.trLabel('无法添加批注，请重新选择原文', 'Cannot annotate. Select the passage again.'))
        return
      }
      // Never insert twice on retry. Once the viewer accepts the operation,
      // persistence and conflict recovery belong to the annotation session.
      if (this.trSeq === seq) this.closeTranslation()
      if (session.revision <= before) await this.syncViewerState()
      if (token !== this.loadToken || this.annotationBridge.session !== session) return
      await session.flush()
      if (token !== this.loadToken || this.annotationBridge.session !== session) return
      this.saveStatus = session.revision > before ? session.saveStatus() : 'pending'
      if (this.saveStatus === 'saved') {
        const cleared = await PdfTranslationPolicy.accepted(draftKey, draftText, snapshot)
        if (token !== this.loadToken) return
        this.showToastMessage(cleared ? this.trLabel('批注已保存', 'Annotation saved') :
          this.trLabel('批注已保存，草稿清理失败，下次打开时将重试', 'Annotation saved. Draft cleanup will be retried.'))
      }
    } catch (_) {
      if (token === this.loadToken) this.showToastMessage(this.trLabel('请检查批注保存状态', 'Check annotation save status'))
    } finally {
      if (token === this.loadToken && this.trSeq === seq) this.trSaving = false
    }
  }

  private async loadPdfAnnotations(token: number): Promise<void> {
    const articleId: number = this.loadedArticleId
    if (articleId <= 0) return
    try {
      const version = this.layerRegistered ? (await DBHelper.queryPrimaryAttachment(articleId))?.id ?? '' : undefined
      if (token !== this.loadToken) return
      if (ReaderAnnotationSession.restore) await ReaderAnnotationSession.loadRecovery(articleId)
      if (token !== this.loadToken) return
      let session = await ReaderAnnotationSession.read(articleId)
      if (token !== this.loadToken) return
      if (version !== undefined && ((await DBHelper.queryPrimaryAttachment(articleId))?.id ?? '') !== version) {
        throw new Error('PDF changed while loading annotations')
      }
      if (token !== this.loadToken) return
      const drafts = ReaderAnnotationSession.unsaved.get(articleId)
      let consumed: ReaderAnnotationSession | undefined
      const pending = drafts?.find((draft: ReaderAnnotationSession): boolean =>
        draft.attachmentId === undefined || draft.attachmentId === version)
      if (!session.readOnly && drafts !== undefined && pending !== undefined) {
        let choice: string = 'draft'
        if (!session.canRecover(pending)) {
          choice = await this.chooseAnnotationVersion()
          if (token !== this.loadToken) return
          const fresh = await ReaderAnnotationSession.read(articleId)
          if (token !== this.loadToken) return
          if (version !== undefined && ((await DBHelper.queryPrimaryAttachment(articleId))?.id ?? '') !== version) {
            throw new Error('PDF changed during annotation recovery')
          }
          if (token !== this.loadToken) return
          // Choosing a draft only authorizes replacing the version presented
          // in the dialog. A later sync must first be reviewed separately.
          if (fresh.readOnly || (choice === 'draft' && !fresh.canRecover(session))) choice = 'cancel'
          session = fresh
        }
        if (ReaderAnnotationSession.unsaved.get(articleId) === drafts && drafts.includes(pending)) {
          // A synced equivalent draft is already saved. Keep its exact bytes and clock.
          if (choice === 'draft' && !session.sameContent(pending)) session.json = pending.json
          // Dismissing the dialog opens the saved version but retains the
          // draft, so a cancelled or detached dialog cannot lock the reader.
          if (choice !== 'cancel') {
            drafts.splice(drafts.indexOf(pending), 1)
            consumed = pending
          }
          if (drafts.length === 0) ReaderAnnotationSession.unsaved.delete(articleId)
        }
      }
      session.attachmentId = version
      if (consumed) session.adoptRecovery(consumed)
      session.updateStatus()
      ReaderAnnotationSession.changed()
      this.annotationBridge.session = session
      this.annotationBridge.onReaderEvent = (kind: string): void => {
        if (!this.isActive || !this.viewerReady || this.annotationBridge.session !== session) return
        if (kind === 'selection') this.pollSelection(true)
        else this.syncViewerState(true)
      }
      this.annotationBridge.onEditorChanged = (open: boolean): void => {
        this.webEditorOpen = open
        if (open && this.trPanelOpen && !this.trEditing) this.closeTranslation()
      }
      this.annotationPopupEpoch = 0
      this.annotationBridge.onSelectionCleared = (epoch: number): void => {
        if (epoch <= this.annotationPopupEpoch) return
        this.annotationPopupEpoch = epoch
        if (this.popupMode === 'annotation') this.dismissReaderPopup()
      }
      this.annotationsReadOnly = session.readOnly
      this.annotationLoadFailed = session.readOnly
      if (session.readOnly) {
        this.annotationMode = 'select'
        this.showAnnotationColorPicker = false
      }
      if (session.needsSave()) await session.flush()
      else session.retireRecovery()
    } catch (e) {
      if (token !== this.loadToken) return
      // Never open a writable blank document after a failed or invalid read.
      this.annotationLoadFailed = true
      this.isLoading = false
      hilog.warn(DOMAIN, TAG, 'loadPdfAnnotations failed: ' + (e as Error).message)
    }
  }

  private chooseAnnotationVersion(): Promise<string> {
    return new Promise<string>((resolve: (choice: string) => void) => {
      try {
        this.getUIContext().showAlertDialog({
          message: $r('app.string.pdf_annotations_conflict'),
          primaryButton: {
            value: $r('app.string.pdf_annotations_keep_saved'),
            action: () => { resolve('saved') }
          },
          secondaryButton: {
            value: $r('app.string.pdf_annotations_use_draft'),
            action: () => { resolve('draft') }
          },
          cancel: () => { resolve('cancel') }
        })
      } catch (_detached) {
        resolve('cancel')
      }
    })
  }

  private async syncViewerState(fromEvent: boolean = false): Promise<void> {
    if (!this.isActive || !this.viewerReady) return
    const session: ReaderAnnotationSession | null = this.annotationBridge.session
    if (session === null) return
    if (this.syncingSession === session) {
      if (fromEvent) this.viewerPollPending = true
      return
    }
    this.viewerPollPending = false
    this.syncingSession = session
    const token = this.loadToken
    const current = (): boolean => this.isActive && this.viewerReady &&
      this.annotationBridge.session === session && this.loadToken === token
    const toolCommand = this.toolCommand
    const pageAtRequest = this.currentPage
    try {
      const value: string = await this.runJs('window.getViewerState()', 3000)
      if (!current()) return
      if (value === null || value === undefined || value.length === 0 || value === 'null') {
        // Viewer not ready yet (or ArkWeb serialized the result as null) — skip
        return
      }
      const normalized: string = this.normalizeJavaScriptResult(value)
      const state: Record<string, Object> = JSON.parse(normalized) as Record<string, Object>
      const page: number = Number(state['page'] ?? this.currentPage)
      const pageCount: number = Number(state['totalPages'] ?? this.totalPages)
      const scale: number = (state['zoomScale'] ?? this.zoomScale) as number
      const revision: number = (state['annotationRevision'] ?? 0) as number
      if (this.popupMode === 'annotation' && (JSON.stringify(state['selectedAnnotationId']) !== this.annotationPopupIdJson ||
        Number(state['annotationSelectionEpoch']) !== this.annotationPopupEpoch)) {
        this.dismissReaderPopup()
      }
      const viewerColor: string = (state['annotationColor'] ?? this.highlightColor) as string
      if (this.currentPage === pageAtRequest) this.currentPage = page
      this.totalPages = pageCount
      if (this.pageRequest && this.pageRequest !== this.appliedPageRequest) this.onPageRequest()
      this.zoomScale = scale
      if (Date.now() - this.viewModeCommandAt > 1200) {
        this.viewMode = (state['viewMode'] ?? this.viewMode) as string
      }
      if (Date.now() - this.fitModeCommandAt > 1200) {
        this.fitMode = (state['fitMode'] ?? this.fitMode) as string
      }
      // Persist the reading view so the next session reopens identically.
      if (scale !== this.savedZoomScale) {
        this.savedZoomScale = scale
        PreferencesUtil.setReaderZoomScale(scale)
      }
      if (this.fitMode !== this.savedFitMode && Date.now() - this.fitModeCommandAt > 1200) {
        this.savedFitMode = this.fitMode
        PreferencesUtil.setReaderFitMode(this.fitMode)
      }
      if (this.viewMode !== this.savedViewMode && Date.now() - this.viewModeCommandAt > 1200) {
        this.savedViewMode = this.viewMode
        PreferencesUtil.setReaderViewMode(this.viewMode)
      }
      const viewerSidebarMode: string = (state['sidebarMode'] ?? '') as string
      if (viewerSidebarMode !== this.sidebarMode) {
        this.sidebarMode = viewerSidebarMode
        PreferencesUtil.setReaderSidebarMode(viewerSidebarMode)
        if (session.attachmentId !== undefined) {
          PreferencesUtil.setPdfSidebar(session.articleId, session.attachmentId, viewerSidebarMode)
        }
      }
      if (state['searchFocusRequested'] === true) {
        this.focusPdfSearch()
      }
      if (toolCommand === this.toolCommand && state['toolExited'] === true) {
        this.annotationMode = 'select'
      }
      if (toolCommand === this.toolCommand && viewerColor.length > 0) {
        this.highlightColor = viewerColor.toLowerCase()
      }
      if (!this.isEditingPage) {
        this.pageInput = this.currentPage.toString()
      }
      // Fall back to polling if the immediate bridge notification failed.
      if (revision > session.revision) {
        const raw: string = await this.runJs('window.exportAnnotations()', 3000)
        if (!current()) return
        session.accept(revision, this.normalizeJavaScriptResult(raw))
      }
      this.saveStatus = session.saveStatus()
      session.flush().then((): void => {
        if (session === this.annotationBridge.session && session.revision >= revision) {
          this.saveStatus = session.saveStatus()
        }
      })
      if (session.revision < revision) this.saveStatus = 'failed'
      // A tool or editor can open during either WebView round trip.
      const canShowPopup = (): boolean => current() && toolCommand === this.toolCommand &&
        !this.trEditing && !this.webEditorOpen && !this.versionsOpen && !this.showAnnotationColorPicker &&
        !this.showReaderThemePicker && this.popupMode.length === 0
      if (canShowPopup()) {
        const clickResult: string = await this.runJs('window.getClickedAnnotation()', 3000)
        if (!canShowPopup()) return
        const clickNormalized: string = this.normalizeJavaScriptResult(clickResult)
        if (clickNormalized !== 'null' && clickNormalized.length > 0) {
          try {
            const clickParsed: Record<string, Object> = JSON.parse(clickNormalized) as Record<string, Object>
            const id: Object = clickParsed['annotationId']
            const clickEpoch: number = Number(clickParsed['epoch'])
            if (!Number.isSafeInteger(clickEpoch) || clickEpoch < this.annotationPopupEpoch) return
            if (typeof id !== 'string' && !(typeof id === 'number' && Number.isSafeInteger(id))) return
            const rect: Record<string, number> = clickParsed['rect'] as Record<string, number>
            if (!rect || !Number.isFinite(rect['left']) || !Number.isFinite(rect['top'])) return
            const ratio: number = rect['viewportWidth'] > 0 ? (this.readerToolbarWidth - (this.trPanelOpen && this.trLayout === 'side' ? this.trWidth : 0)) / rect['viewportWidth'] : 1
            // A keyboard delete or undo can run while ArkWeb returns the
            // click. Select only a live annotation in this session.
            const idJson: string = JSON.stringify(id)
            const liveResult: string = await this.runJs(
              'window.selectAnnotationById(' + idJson + ',' + session.id.toString() + ',' + clickEpoch.toString() + ')', 3000)
            if (!canShowPopup()) return
            const live: Record<string, Object> | null =
              JSON.parse(this.normalizeJavaScriptResult(liveResult)) as Record<string, Object> | null
            if (!live || Number(live['revision']) < session.revision) return
            const epoch: number = Number(live['epoch'])
            if (epoch !== clickEpoch || epoch < this.annotationPopupEpoch) return
            // In polling-only mode the selection may have changed while
            // ArkWeb was delivering the acknowledgement. Recheck the live
            // selection without consuming a newer click at the same ID.
            if (epoch > this.annotationPopupEpoch) {
              const check: string = await this.runJs('window.getViewerState(false)', 3000)
              if (!canShowPopup() || epoch < this.annotationPopupEpoch) return
              const selection: Record<string, Object> =
                JSON.parse(this.normalizeJavaScriptResult(check)) as Record<string, Object>
              if (Number(selection['annotationSelectionEpoch']) !== epoch ||
                JSON.stringify(selection['selectedAnnotationId']) !== idJson ||
                Number(selection['annotationRevision']) !== Number(live['revision'])) return
            }
            if (this.trPanelOpen) this.pauseForAnnotation()
            this.annotationPopupEpoch = epoch
            this.annotationPopupIdJson = idJson
            this.annotationPopupColor = String(live['color'] ?? '#ffd400')
            this.annotationPopupText = String(live['text'] ?? '')
            this.popupAnchorX = rect['left'] * ratio / this.popupViewportWidth()
            this.popupAnchorY = rect['top'] * ratio / Math.max(1, this.readerAreaHeight)
            this.annotationPopupVisible = true
            this.repositionPopup()
            this.popupMode = 'annotation'
          } catch (e) {
            hilog.warn(DOMAIN, TAG, 'parse clicked annotation failed: ' + (e as Error).message)
          }
        }
      }
      // Check for PDF built-in link click (external URL navigation)
      if (canShowPopup()) {
        const linkResult: string = await this.runJs('window.getClickedPdfLink()', 3000)
        if (!canShowPopup()) return
        const linkNormalized: string = this.normalizeJavaScriptResult(linkResult)
        if (linkNormalized !== 'null' && linkNormalized.length > 0) {
          try {
            const linkParsed: Record<string, string> = JSON.parse(linkNormalized) as Record<string, string>
            const linkType: string = linkParsed['type'] ?? ''
            if (linkType === 'external' && linkParsed['url']) {
              // Open external URL in browser
              this.openExternalUrl(linkParsed['url'])
            }
            // Internal PDF navigation is handled entirely in JS (navigateToPdfDestinationObj)
            // to preserve PDF.js internal page-ref objects that cannot survive
            // JSON serialization round-trips through the native bridge.
          } catch (e) {
            hilog.warn(DOMAIN, TAG, 'parse clicked pdf link failed: ' + (e as Error).message)
          }
        }
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'syncViewerState failed: ' + (e as Error).message)
    } finally {
      if (this.syncingSession === session) {
        this.syncingSession = null
        if (this.viewerPollPending && current()) this.syncViewerState()
      }
    }
  }

  private readingRecord(page: number): PdfReadingState {
    const record: PdfReadingState = new PdfReadingState()
    record.articleId = this.loadedArticleId
    record.currentPage = page
    record.totalPages = this.totalPages
    record.lastReadTime = Date.now()
    record.zoomScale = this.zoomScale
    record.viewMode = this.viewMode
    record.fitMode = this.fitMode
    return record
  }

  private onViewerReadyChanged(): void {
    this.lastSavedPage = -1
    this.retryReadingAt = 0
    // Count the first rendered page even if the reader closes before the
    // first selection poll. Do not count a tab that is still loading.
    if (this.viewerReady && this.isActive && this.layerRegistered && this.totalPages > 0 &&
      this.currentPage <= this.totalPages) {
      this.persistReadingState(this.currentPage)
    }
    this.applyReaderFocus()
  }

  private async persistReadingState(page: number): Promise<void> {
    const session = this.annotationBridge.session
    if (!session || session.articleId !== this.loadedArticleId || this.loadedArticleId <= 0 ||
      !Number.isSafeInteger(page) || page <= 0) return
    const token = this.loadToken
    this.lastSavedPage = page
    this.retryReadingAt = 0
    try {
      await this.writeReaderPosition(this.readingRecord(page), session)
    } catch (e) {
      if (token === this.loadToken && this.annotationBridge.session === session && this.lastSavedPage === page) {
        this.retryReadingAt = Date.now() + 2000
      }
      hilog.warn(DOMAIN, TAG, 'persistReadingState failed: ' + (e as Error).message)
    }
  }

  /** Take the last snapshot and release in a single viewer command. No later
   * continuation reads mutable fields of a switched or destroyed component. */
  private async finishReader(session: ReaderAnnotationSession, record: PdfReadingState,
    ready: boolean): Promise<void> {
    let notify: (() => void) | null = null
    try {
      const ui = this.getUIContext()
      notify = (): void => {
        ui.getPromptAction().showToast({ message: $r('app.string.pdf_annotations_save_pending') })
      }
    } catch (_detached) {
      // A detached component can still persist the native snapshot.
    }
    // A missed bridge callback may have been an undo. Do not retry the
    // stale edit until the closing snapshot has had a chance to arrive.
    session.cancelScheduledSave()
    let recorded = false
    try {
      const command: string = ready ? 'window.closeReaderSession(' + session.id.toString() + ')' :
        'window.releasePdfDocument()'
      const raw: string = await this.runJs(command, 3000)
      if (!ready) return
      const state: Record<string, Object> =
        JSON.parse(this.normalizeJavaScriptResult(raw)) as Record<string, Object>
      if (state['id'] !== session.id) return
      session.accept(Number(state['revision']), state['json'] as string)
      const page: number = Number(state['page'])
      if (page > 0) {
        record.currentPage = page
        const zoom = Number(state['zoomScale'])
        if (Number.isFinite(zoom) && zoom >= 0.25 && zoom <= 4) record.zoomScale = zoom
        if (state['viewMode'] === 'spread' || state['viewMode'] === 'continuous') record.viewMode = String(state['viewMode'])
        if (state['fitMode'] === 'width' || state['fitMode'] === 'custom') record.fitMode = String(state['fitMode'])
        if (session.attachmentId !== undefined && typeof state['sidebarMode'] === 'string') {
          PreferencesUtil.setPdfSidebar(record.articleId, session.attachmentId, String(state['sidebarMode']))
        }
        await this.writeReaderPosition(record, session, true)
        recorded = true
      }
    } catch (e) {
      // If the WebView was already detached, keep the last pushed snapshot.
      hilog.warn(DOMAIN, TAG, 'finishReader failed: ' + (e as Error).message)
    } finally {
      if (!recorded && ready && record.currentPage > 0 && record.totalPages > 0) {
        try {
          await this.writeReaderPosition(record, session, true)
        } catch (_) {
          hilog.warn(DOMAIN, TAG, 'Could not save the last reading position')
        }
      }
      await session.flush()
      if (session.needsSave()) {
        await new Promise<void>((resolve: () => void) => setTimeout(resolve, 200))
        await session.flush()
      }
      if (session.needsSave()) {
        session.retainDraft()
        try {
          if (notify !== null) notify()
        } catch (_detached) {
          hilog.warn(DOMAIN, TAG, 'Reader detached with pending annotations')
        }
      }
      session.updateStatus(true)
    }
  }

  private async writeReaderPosition(record: PdfReadingState, session: ReaderAnnotationSession,
    closing: boolean = false): Promise<void> {
    // Only a committed position for the current attachment can move the
    // article-wide tab indicator or the per-version fallback.
    if (await DBHelper.savePdfReadingState(record, session.attachmentId, closing)) {
      PreferencesUtil.setPdfReadPage(record.articleId, record.currentPage, session.attachmentId)
    }
  }

  private releaseViewerDocument(): void {
    if (this.transferRetryTimer >= 0) {
      clearTimeout(this.transferRetryTimer)
      this.transferRetryTimer = -1
    }
    this.trSeq++
    this.trPanelOpen = false
    this.trEditing = false
    this.trSaving = false
    this.trSelection = null
    this.trInset = 0
    this.trRaw = ''
    this.trDraft = ''
    this.trResult = ''
    if (this.popupMode === 'annotation') this.dismissReaderPopup()
    const session: ReaderAnnotationSession | null = this.annotationBridge.session
    if (session === null) return
    const ready: boolean = this.viewerReady
    if (ready && session.attachmentId !== undefined) {
      const panelKey = session.articleId + ':' + session.attachmentId
      if (this.versionsOpen) PdfReaderView.savedPanels.set(panelKey, this.versionIndex)
      else PdfReaderView.savedPanels.delete(panelKey)
      PreferencesUtil.setPdfSidebar(session.articleId, session.attachmentId, this.sidebarMode)
    }
    this.versionsOpen = false
    this.resumeEpoch++
    this.resumingDraft = false
    this.viewerReady = false
    this.annotationBridge.session = null
    this.annotationBridge.onSelectionCleared = null
    this.annotationBridge.onEditorChanged = null
    this.annotationBridge.onReaderEvent = null
    this.webEditorOpen = false
    const pending: Promise<void> = this.finishReader(session, this.readingRecord(this.currentPage), ready)
    this.annotationFlushPromise = pending
    ReaderAnnotationSession.closing.set(session.articleId, pending)
    pending.then((): void => {
      if (ReaderAnnotationSession.closing.get(session.articleId) === pending) {
        ReaderAnnotationSession.closing.delete(session.articleId)
      }
    })
  }

  private runViewerScript(script: string): void {
    if (!this.viewerReady) {
      return
    }
    this.controller.runJavaScript(script).catch((error: Error) => {
      hilog.error(DOMAIN, TAG, 'viewer command failed: ' + error.message)
    })
  }

  private openExternalUrl(url: string): void {
    try {
      const context: common.UIAbilityContext | undefined =
        this.getUIContext()?.getHostContext() as common.UIAbilityContext | undefined
      if (!context) {
        hilog.warn(DOMAIN, TAG, 'openExternalUrl: no context available')
        return
      }
      context.openLink(url, { appLinkingOnly: false }).catch((error: Error) => {
        hilog.error(DOMAIN, TAG, 'openExternalUrl failed: ' + error.message)
      })
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'openExternalUrl exception: ' + (e as Error).message)
    }
  }

  /** ArkWeb returns string values as JSON-quoted strings on this platform. */
  private normalizeJavaScriptResult(value: string): string {
    if (value.length >= 2 && value.charAt(0) === '"' && value.charAt(value.length - 1) === '"') {
      try {
        return JSON.parse(value) as string
      } catch (e) {
        return value
      }
    }
    return value
  }

  private changeZoom(delta: number): void {
    this.fitModeCommandAt = Date.now()
    this.fitMode = 'custom'
    this.zoomScale = Math.max(0.25, Math.min(4, Math.round((this.zoomScale + delta) * 10) / 10))
    this.runViewerScript('window.setZoom(' + this.zoomScale.toString() + ')')
  }

  private useFitWidth(): void {
    this.fitModeCommandAt = Date.now()
    this.fitMode = 'width'
    this.runViewerScript('window.fitWidth()')
  }

  private changeViewMode(mode: string): void {
    this.viewModeCommandAt = Date.now()
    this.viewMode = mode === 'spread' ? 'spread' : 'continuous'
    this.runViewerScript("window.setViewMode('" + this.viewMode + "')")
  }

  private toggleSidebar(): void {
    this.versionsOpen = false
    if (this.trEditing) {
      this.showToastMessage(this.trLabel('请先完成当前批注', 'Finish the current note first'))
      return
    }
    this.sidebarMode = this.sidebarMode.length > 0 ? '' : 'marks'
    PreferencesUtil.setReaderSidebarMode(this.sidebarMode)
    const session = this.annotationBridge.session
    if (session?.attachmentId !== undefined) PreferencesUtil.setPdfSidebar(session.articleId, session.attachmentId, this.sidebarMode)
    this.runViewerScript("window.setSidebarVisible('" + this.sidebarMode + "')")
  }

  private selectAnnotationTool(mode: string): void {
    if (this.annotationsReadOnly || this.trEditing || this.webEditorOpen || !this.viewerReady) return
    this.versionsOpen = false
    this.pauseForAnnotation()
    this.annotationMode = this.annotationMode === mode ? 'select' : mode
    this.toolCommand++
    this.dismissReaderPopup()
    this.sendInkSettings()
    this.runViewerScript(
      "window.suppressSelectionTranslation(false);window.setAnnotationTool('" + this.annotationMode + "', '" + this.highlightColor + "', " +
        JSON.stringify(this.annotationMode === 'note' ? 'Note' : 'Text Note') + ')')
  }

  private sendInkSettings(): void {
    this.runViewerScript('window.setInkSettings(' + this.penOnly.toString() + ',' +
      this.inkWidth.toString() + ',' + this.inkOpacity.toString() + ')')
  }

  private handleContextMenuShow(event: OnContextMenuShowEvent): void {
    if (!event || !event.param) {
      return
    }
    this.pauseForAnnotation()
    const physX: number = event.param.x()
    const physY: number = event.param.y()
    let density: number = 1
    try {
      density = display.getDefaultDisplaySync().densityPixels
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'getDefaultDisplaySync failed: ' + (e as Error).message)
    }
    const vpX: number = physX / density
    const vpY: number = physY / density
    try {
      event.result.closeContextMenu()
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'close native context menu failed: ' + (e as Error).message)
    }
    // Use one geometry-aware HTML menu for annotations and text selections.
    // Keeping the native ArkUI menu in parallel caused its custom color rows
    // to render as blank items on desktop devices.
    this.runViewerScript('window.openReaderContextMenuAtPoint(' +
      this.currentPage.toString() + ', ' + vpX.toFixed(1) + ', ' + vpY.toFixed(1) + ')')
  }

  private onMenuChangeColor(color: string): void {
    if (this.contextAnnotationId.length > 0) {
      this.runViewerScript(
        "window.updateAnnotationColor('" + this.contextAnnotationId + "', '" + color + "')")
    }
    this.popupMode = ''
  }

  private onMenuDeleteAnnotation(): void {
    if (this.contextAnnotationId.length > 0) {
      this.runViewerScript("window.deleteAnnotationById('" + this.contextAnnotationId + "')")
    }
    this.popupMode = ''
  }

  private onMenuCreateHighlight(color: string): void {
    this.applyHighlightColor(color)
  }

  private async onMenuCopyText(): Promise<void> {
    let text: string = ''
    if (this.contextMenuMode === 'annotation') {
      text = this.contextAnnotationText
    }
    if (text.length > 0) {
      try {
        const pasteData: pasteboard.PasteData = pasteboard.createData(
          pasteboard.MIMETYPE_TEXT_PLAIN, text)
        await pasteboard.getSystemPasteboard().setData(pasteData)
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'Copy to clipboard failed: ' + (e as Error).message)
      }
    }
    this.popupMode = ''
  }

  private async applyHighlightColor(color: string): Promise<void> {
    if (this.annotationsReadOnly) return
    this.onToolbarColorPick(color)
    this.dismissReaderPopup()
    if (!this.viewerReady) {
      return
    }
    try {
      await this.controller.runJavaScript(
        "window.createAnnotationFromSelection('" + color + "', 'highlight')")
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'apply highlight color failed: ' + (e as Error).message)
    }
  }

  private onToolbarColorPick(color: string): void {
    this.highlightColor = color.toLowerCase()
    this.showAnnotationColorPicker = false
    this.toolCommand++
    this.runViewerScript('window.setToolColor(' + JSON.stringify(this.highlightColor) + ')')
  }

  private onAnnotationPopupColorChange(color: string): void {
    const session: ReaderAnnotationSession | null = this.annotationBridge.session
    if (session && this.annotationPopupIdJson.length > 0) {
      this.runViewerScript('window.actOnAnnotationPopup(' + this.annotationPopupIdJson + ',' +
        session.id.toString() + ',' + this.annotationPopupEpoch.toString() + ',"color",' + JSON.stringify(color) + ')')
      this.annotationPopupColor = color.toLowerCase()
    }
  }

  private onAnnotationPopupDelete(): void {
    const session: ReaderAnnotationSession | null = this.annotationBridge.session
    if (session && this.annotationPopupIdJson.length > 0) {
      this.runViewerScript('window.actOnAnnotationPopup(' + this.annotationPopupIdJson + ',' +
        session.id.toString() + ',' + this.annotationPopupEpoch.toString() + ',"delete")')
    }
    this.dismissReaderPopup()
  }

  @Builder
  annotationPopupBuilder() {
    Scroll() {
      Column({ space: 4 }) {
        Row({ space: 8 }) {
          Row().width(14).height(14).backgroundColor(this.annotationPopupColor).borderRadius(7)
          Text(this.annotationPopupText.length > 40 ?
            this.annotationPopupText.substring(0, 40) + '…' : this.annotationPopupText)
            .fontSize(this.ui.caption).fontColor(this.fontSecondary).maxLines(2)
            .textOverflow({ overflow: TextOverflow.Ellipsis }).layoutWeight(1)
          Button('×').height(this.ui.control).width(this.ui.control).padding(0).fontSize(22)
            .fontColor(this.fontSecondary).backgroundColor(this.componentBackground)
            .accessibilityText(this.uiTrClose).onClick(() => { this.dismissReaderPopup() })
        }.width('100%').padding({ left: 6 }).alignItems(VerticalAlign.Center)
        Scroll() {
          Row() {
            ForEach(ANNOTATION_COLORS, (color: string) => {
              Stack() {
                Text(this.annotationPopupColor === color ? '✓' : '').fontSize(16)
                  .width(24).height(24).fontColor('#14213A').backgroundColor(color)
                  .textAlign(TextAlign.Center).borderRadius(12)
                  .border({ width: this.annotationPopupColor === color ? 2 : 0, color: this.brandPrimary })
              }.width(34).height(this.ui.control)
                .accessibilityText(this.trLabel('批注颜色 ', 'Annotation color ') + color)
                .onClick(() => { this.onAnnotationPopupColorChange(color) })
            }, (color: string) => color)
          }
        }.width('100%').scrollable(ScrollDirection.Horizontal).scrollBar(BarState.Auto)
        Button($r('app.string.pdf_delete_annotation')).fontSize(this.ui.secondary)
          .height(this.ui.control).width('100%').fontColor(this.fontError)
          .backgroundColor(this.errorBackground).borderRadius(8)
          .onClick(() => { this.onAnnotationPopupDelete() })
      }.width('100%').onAreaChange((_old: Area, area: Area) => {
        if (typeof area.height !== 'number' || area.height <= 0) return
        this.popupBodyHeight = Math.ceil(area.height)
        this.repositionPopup()
      })
    }.width(Math.max(1, this.annotationPopupWidth - 14))
      .constraintSize({ maxHeight: this.popupHeightLimit() }).scrollBar(BarState.Auto)
  }

  private showToastMessage(message: string): void {
    try {
      this.getUIContext().getPromptAction().showToast({ message: message })
    } catch (_e) {
    }
  }

  /** Copy the panel translation to the system pasteboard with a toast. */
  private copyTranslateResult(): void {
    const content: string = this.trEditing ? this.trDraft : this.trResult
    if (content.length === 0) {
      return
    }
    try {
      const data: pasteboard.PasteData = pasteboard.createData(
        pasteboard.MIMETYPE_TEXT_PLAIN, content)
      pasteboard.getSystemPasteboard().setData(data).then(() => {
        this.showToastMessage(this.uiTrCopied)
      }).catch((e: Error): void => {
        hilog.warn(DOMAIN, TAG, 'Copy translation failed: ' + e.message)
      })
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'Copy translation failed: ' + (e as Error).message)
    }
  }

  private trLabel(zh: string, en: string): string {
    return this.trZh ? zh : en
  }

  private trServiceIndex(): number {
    return this.trServices.findIndex((service: TranslateServiceDef) => service.id === this.trService)
  }

  private trServiceName(): ResourceStr {
    return this.trChoices[this.trServiceIndex()]?.value ?? this.trService
  }

  private changeTranslationSize(direction: number): void {
    if (this.trEditing || this.trLayout !== 'bottom') return
    if (direction > 0) {
      this.trCollapsed = !this.trExpanded
      this.trExpanded = false
    } else {
      this.trExpanded = !this.trCollapsed
      this.trCollapsed = false
    }
    this.placeTranslation()
  }

  @Builder
  private trAction(label: string, primary: boolean, enabled: boolean, action: () => void) {
    Button(label).fontSize(this.ui.secondary).fontColor(primary ? this.fontOnBrand : this.brandPrimary)
      .backgroundColor(primary ? this.brandPrimary : this.inputBackground)
      .height(this.ui.control).borderRadius(10).layoutWeight(1).padding({ left: 4, right: 4 })
      .enabled(enabled).opacity(enabled ? 1 : 0.5).onClick(action)
  }

  @Builder
  private trHeader() {
    Row({ space: 4 }) {
      SymbolGlyph($r('sys.symbol.translate')).fontSize(19).fontColor([this.brandPrimary])
      Text(this.trEditing ? this.trLabel('添加翻译批注', 'Add translation note') : this.uiTrPanelTitle)
        .fontSize(this.ui.title).fontColor(this.fontPrimary).fontWeight(FontWeight.Medium)
        .layoutWeight(1).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
        .height(this.ui.control)
        .gesture(PanGesture({ direction: PanDirection.All, distance: 5 })
          .onActionStart(() => {
            this.trDragX = this.trPanelX
            this.trDragY = this.trPanelY
            this.trSideStart = this.trWidth
          })
          .onActionUpdate((event: GestureEvent) => {
            if (this.trLayout === 'float') {
              this.trMoved = true
              this.trPanelX = this.trDragX + event.offsetX
              this.trPanelY = this.trDragY + event.offsetY
              this.placeTranslation()
            } else if (this.trLayout === 'side' && !PdfTranslationPolicy.splitAtFold(this.readerToolbarWidth,
              this.fold.expanded, this.sidebarMode.length > 0, this.trPreference, this.trEditing)) {
              this.trSideSize = this.clampPanelCoord(this.trSideStart - event.offsetX, 320, 460)
              this.placeTranslation()
            }
          })
          .onActionEnd((event: GestureEvent) => {
            if (Math.abs(event.offsetY) > 28) this.changeTranslationSize(event.offsetY)
          }))
      if (this.trBusy || this.trSaving) {
        LoadingProgress().width(18).height(18).color(this.brandPrimary)
      } else if (this.trEditing && this.trDraftSaved) {
        Text(this.draftFailed() ? this.trLabel('仅本次保留', 'Session only') :
          this.trLabel('草稿已暂存', 'Draft retained')).fontSize(this.ui.caption)
          .fontColor(this.draftFailed() ? this.fontError : this.fontSecondary)
      }
      if (!this.trEditing) {
        if (this.trLayout === 'bottom') {
          Button(this.trCollapsed ? this.trLabel('展开', 'Open') :
            this.trExpanded ? this.trLabel('还原', 'Restore') : this.trLabel('放大', 'Expand'))
            .fontSize(this.ui.caption).fontColor(this.brandPrimary).height(this.ui.control)
            .backgroundColor(this.transparent).padding(6).onClick(() => {
              this.changeTranslationSize(this.trExpanded ? 1 : -1)
            })
          if (!this.trCollapsed) {
            Button('−').fontSize(18).height(this.ui.control).width(this.ui.control)
              .fontColor(this.fontSecondary).backgroundColor(this.transparent).padding(0)
              .accessibilityText(this.trLabel('收起', 'Minimize')).onClick(() => {
                this.trExpanded = false
                this.changeTranslationSize(1)
              })
          }
        }
      }
      Button('×').width(this.ui.control).height(this.ui.control).padding(0)
        .fontColor(this.fontSecondary).fontSize(21).backgroundColor(this.transparent)
        .accessibilityText(this.uiTrClose).enabled(!this.trSaving)
        .onClick(() => {
          if (this.trEditing) {
            this.leaveTranslationNote()
          } else {
            this.closeTranslation()
          }
        })
    }.width('100%').padding({ left: 14, right: 4, top: 4, bottom: 4 })
  }

  private changeDisplay(mode: string): void {
    this.trPreference = mode
    this.trMoved = false
    this.trCollapsed = false
    this.placeTranslation()
    if (this.trLayout !== mode) {
      this.showToastMessage(this.trLabel('空间不足，已切换为底部面板', 'Not enough space. Using bottom panel.'))
    }
  }

  @Builder
  private translationDisplay() {
    Row({ space: 4 }) {
      this.trAction(this.trLabel('固定侧栏', 'Side'), this.trLayout === 'side',
        this.readerToolbarWidth >= 740 + (this.sidebarMode ? PdfTranslationPolicy.sidebarReserve : 0) ||
        (this.fold.expanded && !this.sidebarMode && this.readerToolbarWidth >= 700),
        () => { this.changeDisplay('side') })
      this.trAction(this.trLabel('浮窗', 'Float'), this.trLayout === 'float',
        !this.sidebarMode && this.readerAreaHeight >= 380, () => { this.changeDisplay('float') })
      this.trAction(this.trLabel('底部', 'Bottom'), this.trLayout === 'bottom', true,
        () => { this.changeDisplay('bottom') })
    }.width('100%')
  }

  @Builder
  private translationBody() {
    Row({ space: 6 }) {
      Text(translateLangName(PreferencesUtil.getTranslateSourceLang(), this.trZh) + ' → ' +
        translateLangName(PreferencesUtil.getTranslateTargetLang(), this.trZh))
        .fontSize(this.ui.caption).fontColor(this.fontSecondary).layoutWeight(1)
      Select(this.trChoices).selected(this.trServiceIndex()).value(this.trServiceName())
        .menuAlign(this.ui.selectAlignment).avoidance(this.ui.selectAvoidance)
        .font({ size: this.ui.caption }).fontColor(this.fontPrimary).backgroundColor(this.inputBackground)
        .constraintSize({ minHeight: this.ui.control, maxWidth: '50%' }).borderRadius(9)
        .onSelect((index: number) => {
          if (index >= 0 && index < this.trServices.length) this.runPanelTranslate(this.trServices[index].id, false)
        })
    }.width('100%')
    Row() {
      Button(this.trLabel('原文', 'Original') + (this.trOriginal ? '  ▴' : '  ▾'))
        .fontSize(this.ui.caption).fontColor(this.brandPrimary).height(this.ui.control)
        .padding(0).backgroundColor(this.transparent).onClick(() => { this.trOriginal = !this.trOriginal; this.placeTranslation() })
      Blank()
      Text(this.trLabel('第 ' + this.trPage + ' 页', 'Page ' + this.trPage))
        .fontColor(this.fontSecondary).fontSize(this.ui.caption)
    }.width('100%')
    if (this.trTruncated) {
      Text(this.trLabel('仅翻译前 3000 个字符。请缩短选区后再添加批注。',
        'Only the first 3,000 characters are translated. Shorten the selection to annotate.'))
        .fontSize(this.ui.caption).fontColor(this.fontError).width('100%')
    }
    if (this.trOriginal) {
      Text(this.trRaw).width('100%').fontSize(this.ui.secondary).fontColor(this.fontSecondary)
        .backgroundColor(this.inputBackground).padding(10).borderRadius(8)
    }
    if (this.trDraftSaved && !this.trBusy && !this.trResult && !this.trError) {
      Text(this.trLabel('找到本地草稿，可直接继续编辑。', 'A local draft is ready to resume.'))
        .fontSize(this.ui.secondary).fontColor(this.brandPrimary)
    } else if (this.trError) {
      Text(this.uiTrFailed + ' · ' + this.trError).fontSize(this.ui.secondary).fontColor(this.fontError)
    } else if (this.trBusy) {
      Text(this.trResult || this.uiTrTranslating).width('100%').fontSize(this.ui.body).fontColor(this.fontPrimary)
    } else {
      // A cache hit can skip a loading frame. Key by request so equal block
      // structures cannot reuse text from a previous selection.
      ForEach([this.trSeq], (_key: number) => {
        MarkdownLite({
          content: this.trResult, fontPrimary: this.fontPrimary, fontSecondary: this.fontSecondary,
          fontTertiary: this.fontSecondary, brandPrimary: this.brandPrimary,
          codeBackground: this.inputBackground, dividerColor: this.dividerColor
        })
      }, (key: number) => key.toString())
    }
  }

  @Builder
  private translationEditor() {
    if (this.trLayout !== 'bottom' || this.trHeight >= 460) {
      Text(this.trLabel('引用原文 · 第 ' + this.trPage + ' 页', 'Selected text · Page ' + this.trPage))
        .fontSize(this.ui.secondary).fontColor(this.fontSecondary)
      Text(this.trRaw).fontSize(this.ui.secondary).fontColor(this.fontPrimary)
        .width('100%').padding(9).backgroundColor(this.inputBackground).borderRadius(8)
    }
    Row({ space: 4 }) {
      Text(this.trLabel('译文 · 第 ' + this.trPage + ' 页', 'Translation · p. ' + this.trPage))
        .fontSize(this.ui.secondary).fontWeight(FontWeight.Medium).fontColor(this.fontPrimary)
      Text(translateLangName(PreferencesUtil.getTranslateSourceLang(), this.trZh) + ' → ' +
        translateLangName(PreferencesUtil.getTranslateTargetLang(), this.trZh))
        .layoutWeight(1).fontSize(this.ui.caption).fontColor(this.fontSecondary)
        .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
      Button(this.trLabel('复制', 'Copy')).fontSize(this.ui.caption).height(this.ui.control)
        .padding(6).fontColor(this.brandPrimary).backgroundColor(this.transparent)
        .onClick(() => { this.copyTranslateResult() })
    }.width('100%')
    TextArea({ text: this.trDraft }).width('100%').height(this.trHeight < 360 ? 86 : 124).fontSize(this.ui.body)
      .backgroundColor(this.inputBackground).fontColor(this.fontPrimary).enabled(!this.trSaving)
      .onChange((value: string) => { this.editTranslationDraft(value, this.trColor, this.trHighlight) })
    Row() {
      Text(this.trLabel('同时高亮原文', 'Highlight selected text')).layoutWeight(1)
        .fontSize(this.ui.secondary).fontColor(this.fontPrimary)
      Toggle({ type: ToggleType.Switch, isOn: this.trHighlight }).selectedColor(this.brandPrimary)
        .enabled(!this.trSaving)
        .onChange((value: boolean) => { this.editTranslationDraft(this.trDraft, this.trColor, value) })
    }.width('100%')
    if (this.trHighlight) {
      Scroll() {
        Row() {
          ForEach(ANNOTATION_COLORS, (color: string) => {
            Stack() {
              Text(this.trColor === color ? '✓' : '').fontSize(17).fontColor('#15202B')
                .width(28).height(28).textAlign(TextAlign.Center).backgroundColor(color).borderRadius(14)
            }.width(this.ui.control).height(this.ui.control)
              .enabled(!this.trSaving)
              .onClick(() => { this.editTranslationDraft(this.trDraft, color, this.trHighlight) })
              .accessibilityText(this.trLabel('高亮颜色 ', 'Highlight color ') + color)
          }, (color: string) => color)
        }
      }.scrollable(ScrollDirection.Horizontal).width('100%').scrollBar(BarState.Auto)
    }
    if (!this.trCanAnnotate || this.annotationsReadOnly) {
      Text(this.trLabel('原选区已失效或文档只读，可复制草稿并重新选择。',
        'Selection changed or read-only. Copy your draft and select again.'))
        .fontSize(this.ui.caption).fontColor(this.fontError)
    }
  }

  @Builder
  private translationPanelContent() {
    Column() {
      this.trHeader()
      if (!this.trCollapsed || this.trLayout !== 'bottom' || this.trEditing) {
        Divider().color(this.dividerColor)
        Scroll() {
          Column({ space: 8 }) {
            if (this.trEditing) {
              this.translationEditor()
            } else {
              if (this.readerToolbarWidth >= 600) {
                this.translationDisplay()
              }
              this.translationBody()
            }
          }.width('100%').alignItems(HorizontalAlign.Start).padding({ left: 14, right: 14, top: 10, bottom: 12 })
        }.layoutWeight(1).width('100%').align(Alignment.Top).scrollBar(BarState.Auto)
        Divider().color(this.dividerColor)
        Row({ space: 8 }) {
          if (this.trEditing) {
            this.trAction(this.trLabel('收起', 'Collapse'), false, !this.trSaving, () => {
              this.trEditing = false
              this.placeTranslation()
            })
            this.trAction(this.trLabel('保存批注', 'Save note'), true, this.trCanAnnotate &&
              this.trDraft.trim().length > 0 && !this.trSaving && !this.annotationsReadOnly, () => {
              this.saveTranslationNote()
            })
          } else {
            Button() {
              SymbolGlyph($r('sys.symbol.arrow_clockwise')).fontSize(18).fontColor([this.brandPrimary])
            }.width(this.ui.control).height(this.ui.control).backgroundColor(this.inputBackground)
              .padding(0).enabled(!this.trBusy).accessibilityText(this.uiTrRetry)
              .onClick(() => { this.runPanelTranslate(this.trError ? this.trRequested : this.trService, true) })
            this.trAction(this.uiTrCopy, false, !!this.trResult && !this.trBusy, () => { this.copyTranslateResult() })
            if (this.trCanAnnotate && !this.annotationsReadOnly && !this.trTruncated) {
              this.trAction(this.trDraftSaved ? this.trLabel('继续编辑', 'Resume') : this.trLabel('添加批注', 'Add note'),
                true, this.trDraftSaved || (!!this.trResult && !this.trBusy),
                () => { this.startTranslationNote() })
            }
          }
        }.padding({ left: 12, right: 12, top: 8, bottom: 8 }).width('100%')
      }
    }.width('100%').height(this.trCollapsed && !this.trEditing ? this.trHeight : Math.max(180, this.trHeight))
  }

  @Builder
  translatePanelBuilder() {
    Stack() {
      if (this.trHeight < 180 && (!this.trCollapsed || this.trEditing)) {
        Scroll() {
          this.translationPanelContent()
        }.width('100%').height('100%').scrollBar(BarState.Auto)
      } else {
        this.translationPanelContent()
      }
    }
    .width(this.trWidth).height(this.trHeight)
    .position({ x: this.trPanelX, y: this.trPanelY })
    .backgroundColor(this.componentBackground)
    .borderRadius(this.trLayout === 'side' ? 0 : 14)
    .border({ width: 1, color: this.dividerColor })
    .shadow({ radius: this.trLayout === 'side' ? 0 : 12, color: this.shadowMedium })
    .clip(true)
    .onClick(() => {})
  }

  private submitPage(): void {
    this.isEditingPage = false
    const page: number = parseInt(this.pageInput)
    if (!isNaN(page)) {
      this.goToPage(page)
    } else {
      this.pageInput = this.currentPage.toString()
    }
  }

  @Builder
  toolbarButton(label: string, selected: boolean, action: () => void) {
    Button(label)
      .fontSize(14)
      .width(36).height(this.ui.control)
      .padding(0)
      .fontColor(selected ? this.brandPrimary : this.fontPrimary)
      .backgroundColor(selected ? this.rowSelected : this.inputBackground)
      .borderRadius(5)
      .onClick(action)
  }

  @Builder
  iconActionButton(icon: Resource, label: Resource, action: () => void, sidebar: boolean = false) {
    Stack() {
      Image(icon)
        .width(21)
        .height(21)
        .objectFit(ImageFit.Contain)
    }
    .width(this.ui.control)
    .height(this.ui.control)
    .backgroundColor(sidebar && this.sidebarMode.length > 0 ? this.rowSelected : this.transparent)
    .borderRadius(5)
    .accessibilityText(label)
    // System hover tooltip. The previous hand-rolled onHover + bindPopup
    // pair swallowed the click whenever a tooltip was opening or closing
    // (the popup manager consumes the gesture that dismisses a popup).
    .bindTips(label)
    .onClick(action)
  }

  @Builder
  viewModeIconButton(icon: Resource, label: Resource, mode: string, hoverKey: string) {
    Stack() {
      Image(icon)
        .width(21)
        .height(21)
        .objectFit(ImageFit.Contain)
    }
    .width(this.ui.control)
    .height(this.ui.control)
    .backgroundColor(this.viewMode === mode ? this.rowSelected : this.transparent)
    .borderRadius(5)
    .accessibilityText(label)
    .bindTips(label)
    .onClick(() => {
      this.changeViewMode(mode)
    })
  }

  @Builder
  annotationToolButton(icon: Resource, label: Resource, mode: string) {
    Row({ space: 4 }) {
      Image(icon).width(20).height(20).objectFit(ImageFit.Contain)
      if (this.readerToolbarWidth >= (this.ui.body > 15 ? 960 : 854)) {
        Text(label).fontSize(this.ui.secondary).maxLines(1).flexShrink(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .fontColor(this.annotationMode === mode ? this.brandPrimary : this.fontPrimary)
      }
    }
    .layoutWeight(1).constraintSize({ maxWidth: this.readerToolbarWidth >= (this.ui.body > 15 ? 960 : 854) ? 94 : 50 })
    .height(this.ui.control).justifyContent(FlexAlign.Center).focusable(true)
    .backgroundColor(this.annotationMode === mode ? this.rowSelected : this.transparent)
    .borderRadius(8).accessibilityText(label).accessibilitySelected(this.annotationMode === mode)
    .bindTips(label)
    .onClick(() => { this.selectAnnotationTool(mode) })
  }

  @Builder
  annotationHistory() {
    this.iconActionButton($r('app.media.reader_undo'), $r('app.string.pdf_undo'),
      (): void => {
        this.dismissReaderPopup()
        this.runViewerScript('window.undoAnnotation()')
      })
    this.iconActionButton($r('app.media.reader_redo'), $r('app.string.pdf_redo'),
      (): void => {
        this.dismissReaderPopup()
        this.runViewerScript('window.redoAnnotation()')
      })
  }

  @Builder
  annotationSaveState() {
    if (this.saveStatus.length > 0) {
      Text(this.saveStatus === 'conflict' ? $r('app.string.reader_adapt_conflict') :
        this.saveStatus === 'failed' ? $r('app.string.reader_adapt_failed') :
        this.saveStatus === 'pending' ? $r('app.string.reader_adapt_pending') : $r('app.string.reader_adapt_saved'))
        .fontSize(this.ui.caption)
        .fontColor(this.saveStatus === 'conflict' || this.saveStatus === 'failed' ? this.fontError : this.fontSecondary)
        .maxLines(2).layoutWeight(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .onClick(() => {
          if (this.saveStatus === 'failed') this.annotationBridge.session?.flush()
          if (this.saveStatus === 'conflict') {
            this.showToastMessage(I18nUtil.getString(this.getUIContext().getHostContext() as Context,
              $r('app.string.reader_adapt_conflict').id))
          }
        })
    } else {
      Blank().layoutWeight(1)
    }
  }

  @Builder
  finishAnnotationButton() {
    Button($r('app.string.reader_adapt_done'))
      .fontSize(this.ui.secondary).height(this.ui.control).width(62)
      .padding({ left: 4, right: 4 })
      .fontColor(this.brandPrimary).backgroundColor(this.rowSelected).borderRadius(9)
      .onClick(() => { this.selectAnnotationTool('select') })
  }

  // Budget against the reader itself. Docked sidebars and a window resize
  // can make this much narrower than the application window.
  private toolSlots(): number {
    // Padding, colour, Done and the overflow menu stay available at all sizes.
    const unit = this.ui.control + 2
    return Math.max(1, Math.floor((this.readerToolbarWidth - 16 - 46 - 64 - unit) / unit))
  }

  @Builder
  annotationDock() {
    Row({ space: 2 }) {
      if (this.toolSlots() >= 6) {
        this.annotationToolButton($r('app.media.reader_highlight'), $r('app.string.pdf_highlight'), 'highlight')
        this.annotationToolButton($r('app.media.reader_underline'), $r('app.string.pdf_underline'), 'underline')
        this.annotationToolButton($r('app.media.reader_note'), $r('app.string.reader_adapt_note'), 'note')
        this.annotationToolButton($r('app.media.reader_text'), $r('app.string.pdf_text'), 'text')
        this.annotationToolButton($r('app.media.reader_area'), $r('app.string.reader_adapt_area'), 'area')
        this.annotationToolButton($r('app.media.reader_ink'), $r('app.string.reader_adapt_ink'), 'ink')
      } else {
        if (this.annotationMode === 'highlight' || this.toolSlots() >= 2) {
          this.annotationToolButton($r('app.media.reader_highlight'), $r('app.string.pdf_highlight'), 'highlight')
        }
        if (this.annotationMode === 'underline' || this.toolSlots() >= 3) {
          this.annotationToolButton($r('app.media.reader_underline'), $r('app.string.pdf_underline'), 'underline')
        }
        if (this.annotationMode === 'note' || this.toolSlots() >= 4) {
          this.annotationToolButton($r('app.media.reader_note'), $r('app.string.reader_adapt_note'), 'note')
        }
        if (this.annotationMode === 'ink' || this.toolSlots() >= 5) {
          this.annotationToolButton($r('app.media.reader_ink'), $r('app.string.reader_adapt_ink'), 'ink')
        }
        if (this.annotationMode === 'area') {
          this.annotationToolButton($r('app.media.reader_area'), $r('app.string.reader_adapt_area'), 'area')
        } else if (this.annotationMode === 'text') {
          this.annotationToolButton($r('app.media.reader_text'), $r('app.string.pdf_text'), 'text')
        }
      }
      if (this.annotationMode === 'eraser') {
        Text($r('app.string.reader_adapt_eraser')).fontSize(this.ui.caption).fontColor(this.brandPrimary)
          .width(44).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
      } else {
        this.annotationColorButton()
      }
      if (this.toolSlots() >= 11 && !this.saveWarning()) {
        this.annotationSaveState()
      } else {
        Blank()
      }
      if (this.toolSlots() >= 8) {
        this.annotationHistory()
      }
      this.finishAnnotationButton()
      this.compactToolbarMoreButton()
    }
    .width('100%').height(this.readerBarHeight()).padding({ left: 6, right: 6 })
    .backgroundColor(this.componentBackground)
    .enabled(!this.trEditing).opacity(this.trEditing ? 0.45 : 1)
  }

  private readerBarHeight(): number {
    return this.ui.desktop ? Math.max(42, this.ui.control + 4) : this.ui.toolbar
  }

  private saveWarning(): boolean {
    return this.saveStatus === 'failed' || this.saveStatus === 'conflict'
  }

  private jumpChanged(): void {
    if (!this.jumpOpen) this.isEditingPage = false
    this.publishLayer()
  }

  private openJump(): void {
    if (!this.viewerReady || this.webEditorOpen || this.trEditing) return
    this.pageInput = this.currentPage.toString()
    this.jumpOpen = true
  }

  @Builder
  private jumpBar() {
    Row({ space: 2 }) {
      this.toolbarButton('‹', false, (): void => {
        if (this.currentPage > 1) this.goToPage(this.currentPage - 1)
      })
      TextInput({ text: this.pageInput }).type(InputType.Number)
        .accessibilityText($r('app.string.reader_adapt_jump'))
        .height(this.ui.control).layoutWeight(1).constraintSize({ maxWidth: 100 }).padding(3)
        .textAlign(TextAlign.Center).defaultFocus(true)
        .onFocus(() => { this.isEditingPage = true })
        .onChange((value: string) => { this.pageInput = value })
        .onSubmit(() => { this.submitPage(); this.jumpOpen = false })
      Text('/ ' + this.totalPages).fontSize(this.ui.caption).fontColor(this.fontSecondary)
        .maxLines(1).constraintSize({ maxWidth: '22%' }).textOverflow({ overflow: TextOverflow.Ellipsis })
      this.toolbarButton('›', false, (): void => {
        if (this.currentPage < this.totalPages) this.goToPage(this.currentPage + 1)
      })
      Button($r('app.string.reader_adapt_done')).width(58).height(this.ui.control).padding(0)
        .fontSize(this.ui.secondary).fontColor(this.brandPrimary).backgroundColor(this.rowSelected).borderRadius(8)
        .onClick(() => { this.submitPage(); this.jumpOpen = false })
    }.width('100%').height(this.readerBarHeight()).justifyContent(FlexAlign.Center)
    .backgroundColor(this.componentBackground)
  }

  @Builder
  fitWidthButton() {
    Stack() {
      Image($r('app.media.reader_fit_width'))
        .width(21)
        .height(21)
        .objectFit(ImageFit.Contain)
    }
    .width(this.ui.control)
    .height(this.ui.control)
    .backgroundColor(this.fitMode === 'width' ? this.rowSelected : this.transparent)
    .borderRadius(5)
    .accessibilityText($r('app.string.pdf_fit_width'))
    .bindTips($r('app.string.pdf_fit_width'))
    .onClick(() => {
      this.useFitWidth()
    })
  }

  @Builder
  annotationColorButton() {
    Row({ space: 3 }) {
      Text('')
        .width(18)
        .height(18)
        .backgroundColor(this.highlightColor)
        .borderRadius(3)
        .border({ width: 1, color: this.dividerColor })
      SymbolGlyph($r('sys.symbol.chevron_down'))
        .fontSize(12)
        .fontColor([this.fontSecondary])
    }
    .height(this.ui.control)
    .padding({ left: 6, right: 5 })
    .backgroundColor(this.showAnnotationColorPicker ? this.rowSelected : this.inputBackground)
    .borderRadius(5)
    .accessibilityText($r('app.string.pdf_highlight_color'))
    .onClick(() => {
      this.showReaderThemePicker = false
      this.pauseForAnnotation()
      this.showAnnotationColorPicker = !this.showAnnotationColorPicker
    })
    .bindPopup(this.showAnnotationColorPicker, {
      builder: this.annotationColorMenuBuilder(),
      placement: Placement.Bottom,
      enableArrow: true,
      mask: false,
      targetSpace: 5,
      onStateChange: (event: PopupStateEvent) => {
        if (!event.isVisible) this.showAnnotationColorPicker = false
      }
    })
  }

  @Builder
  annotationColorMenuBuilder() {
    Column({ space: 8 }) {
      Text($r('app.string.pdf_highlight_color'))
        .fontSize(12)
        .fontWeight(FontWeight.Medium)
        .fontColor(this.fontPrimary)
      Row({ space: 7 }) {
        ForEach(ANNOTATION_COLORS, (color: string) => {
          this.toolbarColorDot(color)
        }, (color: string) => 'annotation_menu_' + color)
      }
    }
    .width(232)
    .padding(10)
    .backgroundColor(this.componentBackground)
    .borderRadius(8)
    .shadow({ radius: 8, color: this.shadowMedium })
  }

  @Builder
  themeMenuItem(theme: ReaderThemePreset) {
    Row({ space: 8 }) {
      Text('Aa')
        .fontSize(this.ui.caption)
        .fontColor(theme.foreground)
        .width(30)
        .height(24)
        .textAlign(TextAlign.Center)
        .backgroundColor(theme.background)
        .border({ width: this.readerThemeId === theme.id ? 2 : 1,
          color: this.readerThemeId === theme.id ? this.brandPrimary : this.dividerColor })
        .borderRadius(4)
      if (theme.id === 'original') {
        Text($r('app.string.pdf_theme_original'))
          .fontSize(12)
          .fontColor(this.fontPrimary)
      } else if (theme.id === 'snow') {
        Text($r('app.string.pdf_theme_snow'))
          .fontSize(12)
          .fontColor(this.fontPrimary)
      } else {
        Text($r('app.string.pdf_theme_sepia'))
          .fontSize(12)
          .fontColor(this.fontPrimary)
      }
    }
    .width('100%')
    .padding({ left: 6, right: 8, top: 4, bottom: 4 })
    .borderRadius(5)
    .onClick(() => {
      this.selectPresetTheme(theme)
    })
  }

  @Builder
  customThemeMenuItem() {
    Row({ space: 5 }) {
      Row({ space: 8 }) {
        Text('Aa')
          .fontSize(this.ui.caption)
          .fontColor(this.readerThemeForeground)
          .width(30)
          .height(24)
          .textAlign(TextAlign.Center)
          .backgroundColor(this.readerThemeBackground)
          .border({ width: this.readerThemeId === 'custom' ? 2 : 1,
            color: this.readerThemeId === 'custom' ? this.brandPrimary : this.dividerColor })
          .borderRadius(4)
        if (this.readerThemeName.length > 0) {
          Text(this.readerThemeName)
            .fontSize(12)
            .fontColor(this.fontPrimary)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        } else {
          Text($r('app.string.pdf_custom_theme'))
            .fontSize(12)
            .fontColor(this.fontPrimary)
        }
      }
      .layoutWeight(1)
      .padding({ left: 6, top: 4, bottom: 4 })
      .onClick(() => {
        this.applyReaderTheme('custom', this.readerThemeName,
          this.readerThemeBackground, this.readerThemeForeground)
        this.showReaderThemePicker = false
      })
      Stack() {
        SymbolGlyph($r('sys.symbol.xmark'))
          .fontSize(12)
          .fontColor([this.fontSecondary])
      }
      .width(26)
      .height(26)
      .borderRadius(4)
      .accessibilityText($r('app.string.msg_delete_custom_theme'))
      .onClick(() => {
        this.deleteCustomReaderTheme()
      })
    }
    .width('100%')
    .padding({ right: 4 })
  }

  @Builder
  readerThemeMenuBuilder() {
    Column({ space: 3 }) {
      Text($r('app.string.pdf_reader_theme'))
        .fontSize(12)
        .fontWeight(FontWeight.Medium)
        .fontColor(this.fontPrimary)
        .width('100%')
        .margin({ bottom: 3 })
      ForEach(READER_THEMES, (theme: ReaderThemePreset) => {
        this.themeMenuItem(theme)
      }, (theme: ReaderThemePreset) => theme.id)
      if (this.hasCustomReaderTheme) {
        this.customThemeMenuItem()
      }
      Divider()
        .color(this.dividerColor)
        .margin({ top: 4, bottom: 3 })
      Text($r('app.string.pdf_add_custom_theme'))
        .fontSize(12)
        .fontColor(this.fontPrimary)
        .width('100%')
        .padding({ left: 6, right: 6, top: 6, bottom: 6 })
        .borderRadius(5)
        .onClick(() => {
          this.showReaderThemePicker = false
          this.themeDialogController.open()
        })
    }
    .width(174)
    .padding(10)
    .backgroundColor(this.componentBackground)
    .borderRadius(8)
    .shadow({ radius: 8, color: this.shadowMedium })
  }

  @Builder
  toolbarColorDot(color: string) {
    Text('')
      .width(20)
      .height(20)
      .backgroundColor(color)
      .borderRadius(10)
      .border({
        width: this.highlightColor === color ? 2 : 1,
        color: this.highlightColor === color ? this.brandPrimary : this.dividerColor
      })
      .shadow(this.highlightColor === color ?
        { radius: 2, color: this.brandShadow } :
        { radius: 0, color: this.transparent })
      .onClick(() => {
        this.onToolbarColorPick(color)
      })
  }

  @Builder
  compactToolbarMenuBuilder() {
    Menu() {
      if (this.onFocusMode) {
        MenuItem({ content: this.focusMode ? $r('app.string.reader_adapt_exit_focus') : $r('app.string.reader_adapt_focus'),
          labelInfo: this.ui.desktop ? 'F' : '' }).onClick(() => { this.onFocusMode?.(!this.focusMode) })
      }
      MenuItem({ content: $r('app.string.reader_adapt_jump'), labelInfo: this.currentPage + ' / ' + this.totalPages })
        .enabled(this.viewerReady).onClick(() => { this.openJump() })
      MenuItem({ content: this.trLabel('版本与批注', 'PDF versions') })
        .enabled(this.viewerReady && !this.trEditing && !this.webEditorOpen).onClick(() => { this.openVersions() })
      if (this.assistantEnabled && this.readerToolbarWidth < 300) {
        MenuItem({ content: this.trLabel('AI 文献助手', 'AI assistant') })
          .enabled(!this.trEditing).onClick(() => { this.versionsOpen = false; this.onAssistant() })
      }
      MenuItem({ content: $r('app.string.pdf_sidebar') })
        .onClick(() => {
          this.toggleSidebar()
        })
      if (!this.annotationsReadOnly) {
        MenuItem({ content: $r('app.string.pdf_undo'), labelInfo: this.ui.desktop ? 'Ctrl+Z' : '' })
          .onClick(() => { this.runViewerScript('window.undoAnnotation()') })
        MenuItem({ content: $r('app.string.pdf_redo'), labelInfo: this.ui.desktop ? 'Ctrl+Y' : '' })
          .onClick(() => { this.runViewerScript('window.redoAnnotation()') })
        MenuItem({ content: $r('app.string.pdf_highlight'), labelInfo: this.ui.desktop ? 'H' : '' })
          .onClick(() => { this.selectAnnotationTool('highlight') })
        MenuItem({ content: $r('app.string.reader_adapt_eraser'), labelInfo: this.ui.desktop ? 'E' : '' })
          .onClick(() => { this.selectAnnotationTool('eraser') })
        MenuItem({ content: this.penOnly ? $r('app.string.reader_adapt_finger') : $r('app.string.reader_adapt_pen') })
          .onClick(() => {
            this.penOnly = !this.penOnly
            this.sendInkSettings()
          })
        MenuItem({ content: $r('app.string.reader_adapt_thin') })
          .onClick(() => { this.inkWidth = 2; this.sendInkSettings() })
        MenuItem({ content: $r('app.string.reader_adapt_medium') })
          .onClick(() => { this.inkWidth = 5; this.sendInkSettings() })
        MenuItem({ content: $r('app.string.reader_adapt_thick') })
          .onClick(() => { this.inkWidth = 8; this.sendInkSettings() })
        MenuItem({ content: $r('app.string.reader_adapt_opacity'),
          labelInfo: Math.round(this.inkOpacity * 100).toString() + '%' })
          .onClick(() => {
            this.inkOpacity = this.inkOpacity === 1 ? 0.65 : (this.inkOpacity === 0.65 ? 0.35 : 1)
            this.sendInkSettings()
          })
        MenuItem({ content: $r('app.string.pdf_underline'), labelInfo: this.ui.desktop ? 'U' : '' })
          .onClick(() => {
            this.selectAnnotationTool('underline')
          })
        MenuItem({ content: $r('app.string.pdf_note'), labelInfo: this.ui.desktop ? 'N' : '' })
          .onClick(() => {
            this.selectAnnotationTool('note')
          })
        MenuItem({ content: $r('app.string.pdf_text'), labelInfo: this.ui.desktop ? 'T' : '' })
          .onClick(() => {
            this.selectAnnotationTool('text')
          })
        MenuItem({ content: $r('app.string.pdf_area_annotation'), labelInfo: this.ui.desktop ? 'A' : '' })
          .onClick(() => {
            this.selectAnnotationTool('area')
          })
        MenuItem({ content: $r('app.string.pdf_ink'), labelInfo: this.ui.desktop ? 'P' : '' })
          .onClick(() => {
            this.selectAnnotationTool('ink')
          })
      }
      MenuItem({ startIcon: $r('app.media.reader_fit_width'), content: $r('app.string.pdf_fit_width') })
        .onClick(() => { this.useFitWidth() })
      MenuItem({ startIcon: $r('app.media.reader_single_page'), content: $r('app.string.pdf_single_scroll') })
        .onClick(() => { this.changeViewMode('continuous') })
      MenuItem({ startIcon: $r('app.media.reader_dual_page'), content: $r('app.string.pdf_dual_scroll') })
        .onClick(() => { this.changeViewMode('spread') })
      MenuItem({ content: $r('app.string.pdf_zoom_out') })
        .onClick(() => {
          this.changeZoom(-0.1)
        })
      MenuItem({ content: $r('app.string.pdf_zoom_in') })
        .onClick(() => {
          this.changeZoom(0.1)
        })
    }
    .backgroundColor(this.componentBackground)
    .border({ width: 1, color: this.dividerColor, radius: 8 })
  }

  @Builder
  compactToolbarMoreButton() {
    Stack() {
      Text('···')
        .fontSize(16)
        .fontWeight(FontWeight.Bold)
        .fontColor(this.fontPrimary)
    }
    .width(this.ui.control)
    .height(this.ui.control)
    .borderRadius(5)
    .backgroundColor(this.transparent)
    .accessibilityText($r('app.string.pdf_more_tools'))
    .bindTips($r('app.string.pdf_more_tools'))
    .focusable(true).bindMenu(this.compactToolbarMenuBuilder, this.ui.choiceMenuOptions)
  }

  @Builder
  menuColorDot(color: string, isSelected: boolean) {
    Text('')
      .width(20)
      .height(20)
      .backgroundColor(color)
      .borderRadius(10)
      .border({ width: isSelected ? 2 : 0, color: this.brandPrimary })
      .margin({ left: 2, right: 2, top: 3, bottom: 3 })
      .onClick(() => {
        if (this.contextMenuMode === 'annotation') {
          this.onMenuChangeColor(color)
        } else {
          this.onMenuCreateHighlight(color)
        }
      })
  }

  @Builder
  contextMenuBuilder() {
    Menu() {
      if (this.contextMenuMode === 'annotation') {
        // Color row for changing annotation color
        MenuItemGroup({ header: $r('app.string.pdf_change_color') }) {
          MenuItem({ content: '' }) {
            Row() {
              ForEach(ANNOTATION_COLORS, (color: string) => {
                this.menuColorDot(color, this.contextAnnotationColor === color)
              }, (color: string) => color)
            }
            .justifyContent(FlexAlign.Start)
            .padding({ left: 2, right: 2 })
          }
        }
        MenuItemGroup() {
          MenuItem({ content: $r('app.string.pdf_copy_text') })
            .onClick(() => {
              this.onMenuCopyText()
            })
          MenuItem({ content: $r('app.string.pdf_delete_annotation') })
            .onClick(() => {
              this.onMenuDeleteAnnotation()
            })
        }
      } else if (this.contextMenuMode === 'textSelection') {
        if (!this.annotationsReadOnly) {
          MenuItemGroup({ header: $r('app.string.pdf_highlight') }) {
            MenuItem({ content: '' }) {
              Row() {
                ForEach(ANNOTATION_COLORS, (color: string) => {
                  this.menuColorDot(color, false)
                }, (color: string) => color)
              }
              .justifyContent(FlexAlign.Start)
              .padding({ left: 2, right: 2 })
            }
          }
        }
        MenuItemGroup() {
          MenuItem({ content: $r('app.string.pdf_copy_text') })
            .onClick(() => {
              this.onMenuCopyText()
            })
        }
      } else {
        // Page mode
        MenuItemGroup() {
          MenuItem({ content: $r('app.string.pdf_copy') })
            .onClick(() => {
              this.onMenuCopyText()
            })
          MenuItem({ content: $r('app.string.pdf_select_all') })
            .onClick(() => {
              this.runViewerScript('document.documentElement.focus()')
              this.popupMode = ''
            })
        }
      }
    }
  }

  @Builder
  private annotateAction() {
    Row({ space: 4 }) {
      Image($r('app.media.reader_highlight')).width(20).height(20).objectFit(ImageFit.Contain)
      if (this.annotationLabel()) {
        Text($r('app.string.reader_adapt_annotate')).fontSize(this.ui.secondary).fontColor(this.brandPrimary)
          .fontWeight(FontWeight.Medium).maxLines(1).flexShrink(1).textOverflow({ overflow: TextOverflow.Ellipsis })
      }
    }.width(this.annotationLabel() ? 86 : this.ui.control).height(this.ui.control)
    .backgroundColor(this.rowSelected).borderRadius(8).focusable(true).justifyContent(FlexAlign.Center)
    .accessibilityText($r('app.string.reader_adapt_annotate')).bindTips($r('app.string.reader_adapt_annotate'))
    .enabled(this.viewerReady && !this.trEditing && !this.webEditorOpen && !this.annotationsReadOnly)
    .onClick(() => { this.selectAnnotationTool('highlight') })
  }

  private versionPanelWidth(): number {
    if (this.readerToolbarWidth < 700) return this.readerToolbarWidth
    return Math.min(398, Math.max(302, Math.round(this.readerToolbarWidth * 0.4)))
  }

  // Budget each control including its gap. The page group includes two 36 vp
  // arrows, the 54 vp input, a capped 72 vp count, a divider and five gaps.
  private toolbarSpace(): number {
    const unit = this.ui.control + 2
    const back = this.showBackButton ? 44 : 0
    const assistant = this.assistantEnabled && this.readerToolbarWidth >= 300 ? unit : 0
    const zoom = this.readerToolbarWidth >= PDF_TOOLBAR_HIDE_ZOOM_WIDTH ? 3 * unit + 4 : 0
    return this.readerToolbarWidth - 14 - 48 - back - assistant - 4 * unit - zoom
  }

  private showPageControls(): boolean {
    return this.readerToolbarWidth >= PDF_TOOLBAR_COMPACT_WIDTH && this.toolbarSpace() >= 220
  }

  private showViewModes(): boolean {
    return this.readerToolbarWidth >= PDF_TOOLBAR_COMPACT_WIDTH &&
      this.toolbarSpace() >= (this.showPageControls() ? 220 : 0) + 2 * (this.ui.control + 2)
  }

  private showVersionsButton(): boolean {
    return this.toolbarSpace() >= (this.showPageControls() ? 220 : 0) +
      (this.showViewModes() ? 2 * (this.ui.control + 2) : 0) + 64
  }

  private readingBudget(): number {
    const w = this.readerToolbarWidth
    const unit = this.ui.control + 2
    const pages = this.showPageControls() ? 220 : 0
    const view = this.showViewModes() ? 2 * unit : w >= 440 ? unit : 0
    const zoom = w >= PDF_TOOLBAR_HIDE_ZOOM_WIDTH ? 3 * unit + 4 : 0
    const version = w >= PDF_TOOLBAR_COMPACT_WIDTH && this.showVersionsButton() ? 64 : 0
    // Three fixed actions: reading theme, search and overflow.
    return w - 14 - (this.showBackButton ? 40 : 0) - (this.assistantEnabled && w >= 300 ? unit : 0) -
      3 * unit - pages - view - zoom - version
  }

  private shortPageButton(): boolean {
    return !this.showPageControls() && this.readingBudget() >= 84 + this.ui.control
  }

  private annotationLabel(): boolean {
    return this.readingBudget() - (this.shortPageButton() ? 82 : 0) >= 88
  }

  private readingExtra(): number {
    return this.readingBudget() - (this.shortPageButton() ? 82 : 0) -
      (this.annotationLabel() ? 88 : this.ui.control + 2)
  }

  private reopenForRecovery(): void {
    if (!this.isActive || !this.viewerReady || this.trEditing || this.webEditorOpen || !this.versionsOpen) return
    this.versionsOpen = false
    this.releaseViewerDocument()
    this.initializeReader(++this.loadToken)
  }

  private openVersions(mode: number = 0): void {
    if (this.versionsOpen) {
      this.versionsOpen = false
      return
    }
    if (!this.viewerReady || this.trEditing || this.webEditorOpen || !this.isActive) return
    this.resumeEpoch++
    this.resumingDraft = false
    this.dismissReaderPopup()
    if (this.trPanelOpen) this.closeTranslation()
    if (this.sidebarMode) this.toggleSidebar()
    if (this.annotationMode !== 'select') this.selectAnnotationTool('select')
    this.versionIndex = mode
    this.versionsOpen = true
  }

  private restorePanel(session: ReaderAnnotationSession): void {
    const owner = session.articleId
    const key = PdfReaderView.resumeKeys.get(owner)
    PdfReaderView.resumeKeys.delete(owner)
    const saved = PdfReaderView.savedPanels.get(owner + ':' + session.attachmentId)
    if (key) {
      const passage = PdfTranslationPolicy.passages(owner).find((d: ReaderPassageDraft) => d.key === key)
      if (passage && passage.version === (session.attachmentId || this.pdfPath)) {
        if (this.sidebarMode) this.toggleSidebar()
        this.resumePassage(passage)
        return
      }
    }
    if (saved !== undefined && !this.sidebarMode && !this.pageRequest && !this.pdfSearchActive) this.openVersions(saved)
  }

  // Recreate the range only when the article, attachment, page, both offsets
  // and the original text still agree. A failed lookup leaves the draft intact.
  private async resumePassage(draft: ReaderPassageDraft): Promise<void> {
    const session = this.annotationBridge.session
    if (!session || !this.viewerReady || !this.isActive || session.articleId !== this.loadedArticleId ||
      this.trEditing || this.webEditorOpen || draft.version !== (session.attachmentId || this.pdfPath) ||
      !PdfTranslationPolicy.passages(session.articleId).some((d: ReaderPassageDraft) => d.key === draft.key)) return
    if (this.annotationsReadOnly || this.trMode === 'off' || !this.translateEnabled) {
      this.showToastMessage(this.trLabel('请先启用翻译并允许编辑批注', 'Enable translation and editing to resume this note'))
      return
    }
    const epoch = ++this.resumeEpoch
    this.resumingDraft = true
    this.versionsOpen = false
    const current = (): boolean => epoch === this.resumeEpoch && this.annotationBridge.session === session &&
      this.viewerReady && this.isActive && !this.versionsOpen && !this.trEditing && !this.webEditorOpen
    try {
      if (this.totalPages > 0) this.goToPage(draft.page)
      else this.runViewerScript('window.renderPage(' + draft.page + ')')
      const script = 'window.resumeTranslationDraft(' + session.id + ',' + JSON.stringify(draft.anchor) + ',' +
        JSON.stringify(draft.source) + ')'
      for (let i = 0; i < 16; i++) {
        await new Promise<void>((resolve: () => void) => { setTimeout(resolve, 180) })
        if (!current()) return
        const raw = this.normalizeJavaScriptResult(await this.runJs(script, 3000))
        if (!current()) return
        if (raw === 'pending') continue
        if (raw === 'stale' || raw === 'busy') break
        const info = JSON.parse(raw) as PdfSelectionInfo
        if (!info.canAnnotate || info.truncated || info.blocked || info.pointerActive ||
          PdfTranslationPolicy.draftKey(session.articleId, draft.version, info) !== draft.key ||
          !PdfTranslationPolicy.draft(draft.key)) break
        info.translate = true
        info.suppress = false
        info.copied = false
        info.copy = ''
        this.consumeSelection(info)
        if (this.trDraftSaved && this.translationDraftKey() === draft.key) this.startTranslationNote()
        if (this.trEditing) return
        break
      }
    } catch (_) {
      // The range may be temporarily unavailable during rendering or a tab switch.
    } finally {
      if (epoch === this.resumeEpoch) this.resumingDraft = false
    }
    if (current()) {
      this.showToastMessage(this.trLabel('未定位到原文，草稿已保留。请重新选择原文。', 'Passage unavailable. Draft kept. Select the text again.'))
    }
  }

  @Builder
  private versionsPanel() {
    Column() {
      ReaderVersionPanel({
        articleId: this.loadedArticleId,
        version: this.annotationBridge.session?.attachmentId ?? '',
        path: this.pdfPath,
        page: this.currentPage,
        pages: this.totalPages,
        mode: this.versionIndex,
        assistantEnabled: this.assistantEnabled,
        currentJson: this.annotationBridge.session?.json ?? '[]',
        canRestore: !!this.onRestoreVersion,
        hasDownload: !!this.onDownloadVersion,
        onMode: (mode: number) => { this.versionIndex = mode },
        onClose: () => { this.versionsOpen = false },
        onAssistant: () => { this.versionsOpen = false; this.onAssistant() },
        onMarks: () => { this.toggleSidebar() },
        onMark: (page: number) => { this.versionsOpen = false; this.goToPage(page) },
        onResume: (draft: ReaderPassageDraft) => { this.resumePassage(draft) },
        onRecover: () => { this.reopenForRecovery() },
        onRestore: (current: Attachment, target: Attachment, key: string) => {
          if (key) PdfReaderView.resumeKeys.set(this.loadedArticleId, key)
          else PdfReaderView.resumeKeys.delete(this.loadedArticleId)
          this.versionsOpen = false
          this.onRestoreVersion?.(current, target)
        },
        onDownload: (digest: string) => {
          this.versionsOpen = false
          this.onDownloadVersion?.(this.loadedArticleId, digest)
        },
        recoveryCount: (version: string): number =>
          ReaderAnnotationSession.unsaved.get(this.loadedArticleId)?.filter((d: ReaderAnnotationSession) =>
            d.attachmentId === version).length ?? 0
      })
    }.width(this.versionPanelWidth()).height('100%').border({ width: { left: 1 }, color: this.dividerColor })
    .position({ x: this.readerToolbarWidth - this.versionPanelWidth(), y: 0 })
  }

  build() {
    Column() {
      if (this.jumpOpen) {
        this.jumpBar()
      } else if (this.annotationMode !== 'select' && this.viewerReady && !this.annotationsReadOnly &&
        !this.pdfSearchActive) {
        this.annotationDock()
      } else if (!this.focusMode || this.pdfSearchActive) {
        Row({ space: 2 }) {
          if (!this.pdfSearchActive) {
            if (this.showBackButton) {
              SymbolGlyph($r('sys.symbol.chevron_left'))
                .fontSize(18).fontColor([this.fontPrimary]).width(38).height(this.ui.control).borderRadius(12)
                .bindTips($r('app.string.tip_pdf_back'))
                .onClick(() => { this.onBack() })
            }
            if (this.shortPageButton()) {
              Button(this.currentPage + ' / ' + this.totalPages).width(80).height(this.ui.control)
                .fontSize(this.ui.secondary).padding(0).borderRadius(6).fontColor(this.fontPrimary)
                .backgroundColor(this.inputBackground).labelStyle({ maxLines: 1, minFontSize: 10, maxFontSize: this.ui.secondary })
                .accessibilityDescription($r('app.string.reader_adapt_jump')).onClick(() => { this.openJump() })
            } else if (this.showPageControls()) {
              Row({ space: 4 }) {
                this.toolbarButton('‹', false, (): void => {
                  if (this.currentPage > 1) this.goToPage(this.currentPage - 1)
                })
                TextInput({ text: this.pageInput })
                  .type(InputType.Number)
                  .fontSize(13)
                  .width(54)
                  .height(this.ui.control)
                  .textAlign(TextAlign.Center)
                  .backgroundColor(this.componentBackground)
                  .border({ width: 1, color: this.dividerColor })
                  .borderRadius(5)
                  .onFocus(() => { this.isEditingPage = true })
                  .onBlur(() => { this.submitPage() })
                  .onChange((value: string) => { this.pageInput = value })
                  .onSubmit(() => { this.submitPage() })
                Text('/ ' + this.totalPages.toString())
                  .fontSize(13)
                  .fontColor(this.fontSecondary)
                  .maxLines(1).constraintSize({ maxWidth: 72 })
                this.toolbarButton('›', false, (): void => {
                  if (this.currentPage < this.totalPages) this.goToPage(this.currentPage + 1)
                })
              }
            }
            if (this.readerToolbarWidth >= PDF_TOOLBAR_HIDE_ZOOM_WIDTH) {
              Row({ space: 4 }) {
                this.iconActionButton($r('app.media.reader_zoom_out'), $r('app.string.pdf_zoom_out'),
                  (): void => { this.changeZoom(-0.1) })
                if (this.readingExtra() >= 3 * (this.ui.control + 2) + 166) {
                  Text(Math.round(this.zoomScale * 100) + '%').fontSize(this.ui.secondary).fontColor(this.fontSecondary)
                    .width(52).maxLines(1).textAlign(TextAlign.Center)
                }
                this.iconActionButton($r('app.media.reader_zoom_in'), $r('app.string.pdf_zoom_in'),
                  (): void => { this.changeZoom(0.1) })
                this.fitWidthButton()
              }
            }
            if (this.showViewModes()) {
              this.viewModeIconButton(
                $r('app.media.reader_single_page'), $r('app.string.pdf_single_scroll'),
                'continuous', 'single_page')
              this.viewModeIconButton(
                $r('app.media.reader_dual_page'), $r('app.string.pdf_dual_scroll'),
                'spread', 'dual_page')
            } else if (this.readerToolbarWidth >= 440) {
              if (this.viewMode === 'spread') {
                this.iconActionButton($r('app.media.reader_single_page'), $r('app.string.pdf_single_scroll'),
                  (): void => { this.changeViewMode('continuous') })
              } else {
                this.iconActionButton($r('app.media.reader_dual_page'), $r('app.string.pdf_dual_scroll'),
                  (): void => { this.changeViewMode('spread') })
              }
            }
            if (this.showBackButton && this.readingExtra() > 300) {
              Text(this.inspectorTitle || this.readerTitle)
                .fontSize(this.ui.title).fontWeight(FontWeight.Medium).fontColor(this.fontPrimary)
                .layoutWeight(1).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
            } else if (this.readingExtra() >= 3 * (this.ui.control + 2) + 104 && !this.saveWarning()) {
              this.annotationSaveState()
            } else {
              Blank()
            }
            this.annotateAction()
            if (this.readingExtra() >= 3 * (this.ui.control + 2) && this.viewerReady && !this.annotationsReadOnly) {
              this.annotationHistory()
            }
            if (this.readerToolbarWidth >= PDF_TOOLBAR_COMPACT_WIDTH && this.showVersionsButton()) {
              Button(this.trLabel('版本', 'PDFs')).fontSize(this.ui.secondary).fontColor(this.brandPrimary)
                .width(62).height(this.ui.control).padding({ left: 4, right: 4 })
                .backgroundColor(this.versionsOpen ? this.inputBackground : this.transparent)
                .enabled(this.viewerReady && !this.trEditing && !this.webEditorOpen)
                .onClick(() => { this.openVersions() })
            }
            if (this.assistantEnabled && this.readerToolbarWidth >= 300) {
              Button('AI').width(this.ui.control).height(this.ui.control).padding(0)
                .backgroundColor(this.rowSelected).fontColor(this.brandPrimary).borderRadius(9)
                .fontSize(this.ui.secondary).accessibilityText(this.trLabel('AI 文献助手', 'AI assistant'))
                .enabled(!this.trEditing).onClick(() => { this.versionsOpen = false; this.onAssistant() })
            }
            if (this.readingExtra() >= this.ui.control + 2) {
              this.iconActionButton($r('app.media.reader_sidebar'), $r('app.string.pdf_sidebar'),
                (): void => { this.toggleSidebar() }, true)
            }
            Stack() {
              Image($r('app.media.reader_theme'))
                .width(21)
                .height(21)
                .objectFit(ImageFit.Contain)
            }
            .width(this.ui.control)
            .height(this.ui.control)
            .backgroundColor(this.showReaderThemePicker ? this.rowSelected : this.transparent)
            .borderRadius(5)
            .accessibilityText($r('app.string.pdf_reader_theme'))
            .bindTips($r('app.string.pdf_reader_theme')).focusable(true)
            .onClick(() => {
              this.showAnnotationColorPicker = false
              this.showReaderThemePicker = !this.showReaderThemePicker
            })
            .bindPopup(this.showReaderThemePicker, {
              builder: this.readerThemeMenuBuilder(),
              placement: Placement.Bottom,
              enableArrow: true,
              mask: false,
              targetSpace: 5,
              onStateChange: (event: PopupStateEvent) => {
                if (!event.isVisible) this.showReaderThemePicker = false
              }
            })
          } else {
            Blank().layoutWeight(1)
          }
          if (this.pdfSearchActive) {
            Row({ space: 4 }) {
              TextInput({ placeholder: $r('app.string.ph_pdf_search'), text: this.pdfSearchQuery, controller: this.pdfSearchInputController })
                .id('pdfSearchInput')
                .fontSize(this.ui.secondary)
                .layoutWeight(1)
                .height(this.ui.control)
                .padding({ left: 6, right: 6, top: 2, bottom: 2 })
                .backgroundColor(this.componentBackground)
                .border({ width: 1, color: this.dividerColor })
                .borderRadius(5)
                .onChange((value: string) => {
                  this.queuePdfSearch(value)
                })
                .onSubmit(() => {
                  if (this.pdfSearchTimerId !== -1) {
                    clearTimeout(this.pdfSearchTimerId)
                    this.pdfSearchTimerId = -1
                  }
                  // Same query again → jump to the next match instead of
                  // restarting the search.
                  if (this.pdfSearchQuery.trim() === this.lastSearchQuery &&
                    !this.pdfSearchScanning && this.pdfSearchTotal > 0) {
                    this.findNext()
                  } else {
                    this.performPdfSearch(this.pdfSearchQuery)
                  }
                })
              if (this.pdfSearchScanning || this.pdfSearchTotal > 0) {
                Text(this.pdfSearchScanning ? `${this.pdfSearchTotal}…` : `${this.pdfSearchCurrent}/${this.pdfSearchTotal}`)
                  .fontSize(this.ui.caption)
                  .fontColor(this.fontSecondary)
                  .constraintSize({ maxWidth: '24%' }).maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  .textAlign(TextAlign.Center)
                SymbolGlyph($r('sys.symbol.chevron_up'))
                  .fontSize(12)
                  .fontColor([this.fontSecondary])
                  .width(this.ui.control).height(this.ui.control)
                  .borderRadius(4)
                  .onClick(() => { this.findPrev() })
                SymbolGlyph($r('sys.symbol.chevron_down'))
                  .fontSize(12)
                  .fontColor([this.fontSecondary])
                  .width(this.ui.control).height(this.ui.control)
                  .borderRadius(4)
                  .onClick(() => { this.findNext() })
              }
              SymbolGlyph($r('sys.symbol.xmark'))
                .fontSize(12)
                .fontColor([this.fontSecondary])
                .width(this.ui.control).height(this.ui.control)
                .borderRadius(4)
                .onClick(() => {
                  this.pdfSearchActive = false
                  this.clearPdfSearch()
                })
            }
            // Reserve space for the trailing search icon. The field takes the
            // remainder after the result count and navigation controls.
            .width(LayoutMetrics.searchRow(this.readerToolbarWidth, this.ui.control))
          }
          if (!this.pdfSearchActive || this.readerToolbarWidth >= 360) {
            SymbolGlyph($r('sys.symbol.magnifyingglass'))
              .fontSize(18)
              .fontColor([this.pdfSearchActive ? this.brandPrimary : this.fontPrimary])
              .width(this.ui.control).height(this.ui.control)
              .borderRadius(12)
              .onClick(() => { this.focusPdfSearch() })
          }
          if (!this.pdfSearchActive) {
            this.compactToolbarMoreButton()
          }
        }
        .width('100%').height(this.readerBarHeight())
        .padding({ left: 6, right: 6 }).alignItems(VerticalAlign.Center)
        .backgroundColor(this.componentBackground)
      }

      if (this.saveWarning()) {
        Row() {
          this.annotationSaveState()
        }.width('100%').padding({ left: 12, right: 12, top: 3, bottom: 3 })
        .backgroundColor(this.errorBackground)
      }

      if (this.annotationsReadOnly) {
        Text($r('app.string.pdf_annotations_read_only'))
          .fontColor(this.fontSecondary)
          .fontSize(12)
          .textAlign(TextAlign.Center)
          .padding(6)
          .width('100%')
      }
      if (this.pdfUnavailable || (this.annotationLoadFailed && !this.annotationsReadOnly)) {
        Column({ space: 12 }) {
          Text(this.transferFailed ? this.trLabel('PDF 加载失败，请重试', 'PDF loading failed. Try again.') :
            this.pdfUnavailable ? $r('app.string.msg_no_local_attachment') : $r('app.string.pdf_annotations_load_failed'))
            .fontColor(this.fontSecondary)
            .textAlign(TextAlign.Center)
          Button($r('app.string.btn_retry'))
            .onClick(() => {
              this.retryReader()
            })
        }
        .padding(24)
        .width('100%')
        .layoutWeight(1)
        .justifyContent(FlexAlign.Center)
        .alignItems(HorizontalAlign.Center)
      } else if (this.isLoading) {
        Column() {
          LoadingProgress()
            .width(44)
            .height(44)
            .color(this.brandPrimary)
          Text($r('app.string.pdf_loading'))
            .fontSize(16)
            .fontColor(this.fontSecondary)
            .margin({ top: 12 })
        }
        .width('100%')
        .layoutWeight(1)
        .justifyContent(FlexAlign.Center)
        .alignItems(HorizontalAlign.Center)
      } else {
        Stack() {
          Web({ src: $rawfile('pdfjs/pdf_viewer.html'), controller: this.controller })
            .enabled(!this.trEditing && !this.versionsOpen)
            .javaScriptAccess(true)
            .javaScriptProxy({
              object: this.annotationBridge,
              name: 'CiteoraAnnotations',
              methodList: ['changed', 'selectionCleared', 'editorChanged', 'readerEvent', 'documentReady', 'shortcut'],
              controller: this.controller
            })
            .zoomAccess(true)
            .domStorageAccess(false)
            .databaseAccess(false)
            .fileAccess(false)
            .onlineImageAccess(false)
            .geolocationAccess(false)
            .mixedMode(MixedMode.None)
            .onOverrideUrlLoading((event: WebResourceRequest) => {
              // Block all navigation away from the PDF viewer — external links are
              // handled via getClickedPdfLink() polling + openExternalUrl().
              return true
            })
            .onPageEnd(() => {
              hilog.info(DOMAIN, TAG, `[inst${this.instanceId}] onPageEnd, isActive=${this.isActive.toString()}`)
              this.webPageReady = true
              if (this.viewerReady) return
              if (this.isActive) {
                this.sendPdfToViewer()
              }
            })
            .onContextMenuShow((event: OnContextMenuShowEvent) => {
              this.handleContextMenuShow(event)
              return true
            })
            .width(this.versionsOpen && this.readerToolbarWidth >= 700 ?
              this.readerToolbarWidth - this.versionPanelWidth() : this.trPanelOpen && this.trLayout === 'side' ?
              Math.max(1, this.readerToolbarWidth - this.trWidth) : '100%')
            .height('100%')

          if (this.versionsOpen) {
            this.versionsPanel()
          }

          if (this.trPanelOpen) {
            this.translatePanelBuilder()
          }

          if (this.popupMode.length > 0) {
            // Inline overlay instead of bindPopup: the popup manager on some
            // builds silently drops show requests and leaves stale hit-test
            // layers behind that swallow clicks over the toolbar.
            Column()
              .width('100%')
              .height('100%')
              .onClick(() => {
                this.dismissReaderPopup()
              })
            Column() {
              if (this.popupMode === 'annotation') {
                this.annotationPopupBuilder()
              } else {
                this.contextMenuBuilder()
              }
            }
            .position({
              x: this.popupMode === 'annotation' ? this.annotationPopupX : this.contextMenuX,
              y: this.popupMode === 'annotation' ? this.annotationPopupY : this.contextMenuY
            })
            .backgroundColor(this.componentBackground)
            .borderRadius(10)
            .border({ width: 1, color: this.dividerColor })
            .shadow({ radius: 12, color: 'rgba(0,0,0,0.18)' })
            .padding(6)
          }

        }
        .width('100%')
        .layoutWeight(1)
        .alignContent(Alignment.TopStart)
        .onAreaChange((_oldArea: Area, newArea: Area) => {
          // Reader-area size tracking (US2 change 5, SC-012): width keeps the
          // existing readerToolbarWidth pattern (the toolbar Row and this
          // Stack measure the same parent width — the two trackers stay
          // consistent and never conflict); height is the new addition the
          // translation-panel Y clamp needs.
          if (typeof newArea.width === 'number' && this.readerToolbarWidth !== newArea.width) {
            this.readerToolbarWidth = newArea.width
          }
          if (typeof newArea.height === 'number' && this.readerAreaHeight !== newArea.height) {
            this.readerAreaHeight = newArea.height
          }
          if (this.trPanelOpen) this.placeTranslation()
          this.repositionPopup()
        })
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor(this.componentBackground)
    .onAreaChange((_old: Area, area: Area) => {
      if (typeof area.width === 'number' && area.width > 0) this.readerToolbarWidth = area.width
      if (typeof area.height === 'number' && area.height > 0) this.readerHeight = area.height
    })
  }
}

export async function readerReadyForReplacement(articleId: number): Promise<boolean> {
  const closing = ReaderAnnotationSession.closing.get(articleId)
  if (closing !== undefined) await closing
  // A replacement may be initiated from the library before the reader has
  // ever been mounted in this process. Include durable drafts in that case.
  if (!await ReaderAnnotationSession.loadRecovery(articleId)) return false
  const drafts = ReaderAnnotationSession.unsaved.get(articleId)
  if (!drafts?.length) return true
  const primary = (await DBHelper.queryPrimaryAttachment(articleId))?.id ?? ''
  return !drafts.some((draft: ReaderAnnotationSession) => draft.attachmentId === undefined || draft.attachmentId === primary)
}

export function readerDraftCount(articleId: number, attachmentId: string): number {
  const snapshots = ReaderAnnotationSession.unsaved.get(articleId) ?? []
  return snapshots.filter((item: ReaderAnnotationSession) => item.attachmentId === attachmentId).length +
    PdfTranslationPolicy.passages(articleId).filter((draft: ReaderPassageDraft) => draft.version === attachmentId).length
}
