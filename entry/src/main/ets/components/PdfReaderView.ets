import { fileIo as fs } from '@kit.CoreFileKit'
import { webview } from '@kit.ArkWeb'
import { util } from '@kit.ArkTS'
import common from '@ohos.app.ability.common'
import { LiteratureItem } from '../model/LiteratureItem'
import { PdfReadingState } from '../model/PdfReadingState'
import { DBHelper } from '../model/DBHelper'
import { StorageService } from '../services/StorageService'
import { hilog } from '@kit.PerformanceAnalysisKit'
import { pasteboard } from '@kit.BasicServicesKit'
import { display } from '@kit.ArkUI'
import { PreferencesUtil } from '../utils/PreferencesUtil'
import { ReaderThemeDialog } from './ReaderThemeDialog'
import { I18nUtil } from '../utils/I18nUtil'
import { MarkdownLite } from '../utils/MarkdownLite'
import { PdfTextCache } from '../utils/PdfTextCache'
import { LlmService } from '../services/llm/LlmService'
import { TranslateManager } from '../services/translate/TranslateManager'
import { TranslateServiceDef } from '../services/translate/TranslateTypes'
import { TranslateSecretStore } from '../services/translate/TranslateSecretStore'

const DOMAIN: number = 0xA000
const TAG: string = 'PdfReaderView'
// Keep ArkTS memory bounded while crossing the ArkWeb JavaScript bridge. The
// chunk is divisible by three so full reads do not add intermediate Base64
// padding, while partial reads are still supported by the viewer decoder.
const PDF_TRANSFER_CHUNK_SIZE: number = 384 * 1024
const PDF_TOOLBAR_COMPACT_WIDTH: number = 720
const PDF_TOOLBAR_HIDE_ZOOM_WIDTH: number = 560
// Selection-stability window (US2 change 3, SC-009): a selection only counts
// as settled once its text stayed identical for this long. The 300ms
// selection poll is the sampling granularity, so mid-drag text growth keeps
// restarting the window — a partial drag selection never triggers the
// translation; the final settled text does.
const SEL_STABLE_WINDOW_MS: number = 800
// Panel-anchor offset from the drag end point (US2 change 5, SC-012): the
// floating translation panel opens at the lower right of where the pointer
// was lifted (mouse release / finger up), offset just enough to keep the
// selected text visible under it.
const TR_PANEL_OFFSET: number = 12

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

/** Embedded PDF reader with Zotero-style navigation, view modes and non-destructive annotations. */
@Component
export struct PdfReaderView {
  @Prop @Watch('onArticleIdChanged') articleId: number = 0
  @Prop @Watch('onActiveChanged') isActive: boolean = true
  @Prop showBackButton: boolean = false
  onBack: () => void = () => {}

  @StorageProp('currentColorMode') @Watch('onColorModeChanged') currentColorMode: number = 1

  @State currentPage: number = 1
  @State totalPages: number = 0
  @State isLoading: boolean = true
  @State viewerReady: boolean = false
  @State loadedArticleId: number = 0
  @State zoomScale: number = 1.0
  @State viewMode: string = 'continuous'
  @State fitMode: string = 'width'
  @State pageInput: string = '1'
  @State isEditingPage: boolean = false
  @State highlightColor: string = '#ffd400'
  @State annotationMode: string = 'select'
  @State readerThemeId: string = 'original'
  @State readerThemeName: string = ''
  @State readerThemeBackground: string = '#ECEFF4'
  @State readerThemeForeground: string = '#3B4252'
  @State hasCustomReaderTheme: boolean = false
  @State readerToolbarWidth: number = 1000
  // Reader-area height (US2 change 5, SC-012): tracked via the reader-area
  // Stack's onAreaChange (the Web parent container) — feeds the translation
  // panel's callback-style Y clamp. Width keeps flowing through the existing
  // readerToolbarWidth tracker; both trackers measure the same Stack and stay
  // consistent.
  @State readerAreaHeight: number = 0
  @State showAnnotationColorPicker: boolean = false
  @State showReaderThemePicker: boolean = false
  @State isDarkMode: boolean = false
  @State popupMode: string = ''
  @State contextMenuX: number = 0
  @State contextMenuY: number = 0
  @State contextMenuMode: string = ''
  @State contextAnnotationId: string = ''
  @State contextAnnotationColor: string = ''
  @State contextAnnotationText: string = ''
  @State annotationPopupVisible: boolean = false
  @State annotationPopupId: string = ''
  @State annotationPopupColor: string = ''
  @State annotationPopupText: string = ''
  @State annotationPopupX: number = 0
  @State annotationPopupY: number = 0
  @State pdfSearchActive: boolean = false
  @State pdfSearchQuery: string = ''
  @State pdfSearchTotal: number = 0
  @State pdfSearchCurrent: number = 0
  @State pdfSearchScanning: boolean = false
  @State sidebarMode: string = ''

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
  @State selText: string = ''
  @State selPage: number = 1
  // US5 toggle (change 4, SC-010): mirrors AppStorage('translateEnabled').
  // Gates the select-to-translate trigger and closes an open panel when the
  // user flips the switch off in the translation config dialog.
  @StorageLink('translateEnabled') translateEnabled: boolean = false
  // Right-side floating translation panel state (Zotero-style select-to-translate).
  @State trPanelOpen: boolean = false
  // trRaw is internal-only (change 3): feeds retryPanelTranslate() and the
  // TranslateManager cache lookup; the panel no longer renders it, so it is
  // a plain field instead of @State.
  private trRaw: string = ''
  @State trResult: string = ''
  @State trBusy: boolean = false
  @State trError: string = ''
  // Monotonic race token: every async callback compares its captured snapshot
  // against this number and discards itself when a newer selection arrived.
  private trSeq: number = 0
  // Drag end point (US2 change 5, SC-012): the last pointer-lift (mouse
  // release / finger lift) position in Web-component local coordinates. The
  // Web fills the reader-area Stack completely (100%x100%), so these are
  // already the panel-position coordinate system — no conversion needed.
  // Every lift overwrites the record; the selection-stability trigger
  // (change 3) simply reads the current values when it opens the panel, so
  // the capture stays fully decoupled from the stability bookkeeping below.
  @State trEndX: number = 0
  @State trEndY: number = 0
  // True once any pointer lift was captured; false keeps the previous
  // top-right fallback (no pointer record, e.g. a non-pointer selection).
  private trEndValid: boolean = false
  // Actual panel position (US2 change 5): computed by
  // positionTranslatePanel() when the panel opens and refined by the
  // callback-style clamps; bound to the panel root's .position().
  @State trPanelX: number = 0
  @State trPanelY: number = 0
  // Last measured panel height (panel root onAreaChange) — reused when the
  // reader area resizes while the panel is open.
  private trPanelHeight: number = 0
  // Selection-stability bookkeeping (change 3, SC-009). Plain fields — none
  // of this renders: the candidate text under watch, when it last changed,
  // and the text already auto-translated in the current selection session
  // (re-selecting that text after a cancel re-fires and hits the cache).
  private selStableText: string = ''
  private selStableAt: number = 0
  private selAutoTranslated: string = ''
  private selTimerId: number = -1
  private selPollInFlight: boolean = false
  // Annotation-intent session suppression (US2 change 6, SC-013): set when
  // the reader context menu opens over an existing selection (right-click /
  // touch long-press, handleContextMenuShow) — this selection session never
  // auto-translates again, even after the menu closes or is cancelled; the
  // single clearing point is the selection ending (hasSel true->false in
  // pollSelection). Plain field (not @State): it never renders, it is only
  // read by the poll-time annotation gate.
  private trAnnotateSuppress: boolean = false
  private lastSavedPage: number = -1
  private savedZoomScale: number = -1
  private savedFitMode: string = ''
  private savedViewMode: string = ''
  private lastSearchQuery: string = ''
  // Cached localized label for the translate secret precheck (set in aboutToAppear).
  // Cached localized labels for the right-side translation panel (set in aboutToAppear).
  private uiNoSecret: string = 'API key not configured. Set it in Settings > Translation.'
  private uiLlmNotConfigured: string = 'AI service is not configured. Set it up in Settings first.'
  private uiTrPanelTitle: string = 'Translation'
  private uiTrCopy: string = 'Copy'
  private uiTrRetry: string = 'Retry'
  private uiTrClose: string = 'Close'
  private uiTrTranslating: string = 'Translating…'
  private uiTrCopied: string = 'Copied'
  private uiTrFailed: string = 'Translation failed'
  private annotationsJson: string = '[]'
  private savedAnnotationRevision: number = 0
  private syncTimerId: number = -1
  private isSyncing: boolean = false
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
    this.uiNoSecret = I18nUtil.getString(context, $r('app.string.translate_error_no_secret').id)
    this.uiLlmNotConfigured =
      I18nUtil.getString(context, $r('app.string.translate_error_llm_not_configured').id)
    this.uiTrPanelTitle = I18nUtil.getString(context, $r('app.string.translate_result_title').id)
    this.uiTrCopy = I18nUtil.getString(context, $r('app.string.translate_result_copy').id)
    this.uiTrRetry = I18nUtil.getString(context, $r('app.string.translate_result_retry').id)
    this.uiTrClose = I18nUtil.getString(context, $r('app.string.btn_close').id)
    this.uiTrTranslating = I18nUtil.getString(context, $r('app.string.translate_result_translating').id)
    this.uiTrCopied = I18nUtil.getString(context, $r('app.string.translate_result_copied').id)
    this.uiTrFailed = I18nUtil.getString(context, $r('app.string.translate_result_failed').id)
  }

  aboutToAppear(): void {
    this.loadReaderThemePreferences()
    this.restoreReaderViewPrefs()
    this.loadTranslatePanelLabels()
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
    this.sidebarMode = sidebar === 'outline' || sidebar === 'thumbs' ? sidebar : ''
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
    if (this.articleId === this.loadedArticleId) {
      return
    }
    const previousId: number = this.loadedArticleId
    this.loadToken++
    this.activeTransferToken = 0
    this.annotationFlushPromise = this.captureAnnotations(previousId)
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
    this.annotationsJson = '[]'
    this.savedAnnotationRevision = 0
    this.pdfPath = ''
    this.pdfFileSize = 0
    this.activeTransferToken = 0
    if (this.pdfSearchTimerId !== -1) {
      clearTimeout(this.pdfSearchTimerId)
      this.pdfSearchTimerId = -1
    }
    this.pdfSearchActive = false
    this.pdfSearchQuery = ''
    this.pdfSearchTotal = 0
    this.pdfSearchCurrent = 0
    this.pdfSearchScanning = false
    this.pdfSearchRequestToken++
    if (this.pdfSearchPollTimerId !== -1) {
      clearTimeout(this.pdfSearchPollTimerId)
      this.pdfSearchPollTimerId = -1
    }
    if (this.isActive) {
      this.initializeReader(++this.loadToken)
    } else {
      this.isLoading = false
    }
  }

  private onActiveChanged(): void {
    this.loadToken++
    this.activeTransferToken = 0
    if (!this.isActive) {
      this.annotationFlushPromise = this.flushReadingState().then((): Promise<void> => {
        return this.captureAnnotations(this.loadedArticleId)
      })
      this.releaseViewerDocument()
      return
    }
    this.currentPage = 1
    this.totalPages = 0
    this.pageInput = '1'
    this.restoreReaderViewPrefs()
    this.initializeReader(++this.loadToken)
  }

  private onSearchFocusRequested(): void {
    if (this.searchFocusTrigger > 0) {
      this.pdfSearchActive = true
      if (this.searchFocusTimerId !== -1) {
        clearTimeout(this.searchFocusTimerId)
      }
      this.searchFocusTimerId = setTimeout(() => {
        this.searchFocusTimerId = -1
        this.pdfSearchInputController.caretPosition(0)
      }, 100)
    }
  }

  private pdfSearchTimerId: number = -1
  private pdfSearchPollTimerId: number = -1
  private pdfSearchRequestToken: number = 0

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
      hilog.error(DOMAIN, TAG, `PDF search failed: ${(e as Error).message}`)
      this.pdfSearchTotal = 0
      this.pdfSearchCurrent = 0
      this.pdfSearchScanning = false
    }
  }

  private async findNext(): Promise<void> {
    if (!this.viewerReady || this.pdfSearchScanning || this.pdfSearchTotal === 0) return
    try {
      const result: string = await this.controller.runJavaScript('window.findNext()')
      const parsed: string = this.normalizeJavaScriptResult(result)
      const matchResult = JSON.parse(parsed) as Record<string, number>
      this.pdfSearchCurrent = matchResult['current'] as number
    } catch (e) {
      hilog.error(DOMAIN, TAG, `PDF findNext failed: ${(e as Error).message}`)
    }
  }

  private async findPrev(): Promise<void> {
    if (!this.viewerReady || this.pdfSearchScanning || this.pdfSearchTotal === 0) return
    try {
      const result: string = await this.controller.runJavaScript('window.findPrevious()')
      const parsed: string = this.normalizeJavaScriptResult(result)
      const matchResult = JSON.parse(parsed) as Record<string, number>
      this.pdfSearchCurrent = matchResult['current'] as number
    } catch (e) {
      hilog.error(DOMAIN, TAG, `PDF findPrev failed: ${(e as Error).message}`)
    }
  }

  private async clearPdfSearch(): Promise<void> {
    this.pdfSearchRequestToken++
    this.pdfSearchQuery = ''
    this.pdfSearchTotal = 0
    this.pdfSearchCurrent = 0
    this.pdfSearchScanning = false
    if (this.pdfSearchPollTimerId !== -1) {
      clearTimeout(this.pdfSearchPollTimerId)
      this.pdfSearchPollTimerId = -1
    }
    if (!this.viewerReady) return
    try {
      await this.controller.runJavaScript('window.clearFindText()')
    } catch (e) {
      // ignore
    }
  }

  aboutToDisappear(): void {
    // Invalidate an in-flight file-to-WebView transfer before this component
    // releases its controller or is reused for another document.
    this.loadToken++
    this.activeTransferToken = 0
    this.annotationFlushPromise = this.flushReadingState().then((): Promise<void> => {
      return this.captureAnnotations(this.loadedArticleId)
    })
    this.releaseViewerDocument()
    if (this.pdfSearchTimerId !== -1) {
      clearTimeout(this.pdfSearchTimerId)
      this.pdfSearchTimerId = -1
    }
    this.pdfSearchRequestToken++
    if (this.pdfSearchPollTimerId !== -1) {
      clearTimeout(this.pdfSearchPollTimerId)
      this.pdfSearchPollTimerId = -1
    }
    if (this.searchFocusTimerId !== -1) {
      clearTimeout(this.searchFocusTimerId)
      this.searchFocusTimerId = -1
    }
    if (this.syncTimerId !== -1) {
      clearInterval(this.syncTimerId)
      this.syncTimerId = -1
    }
    if (this.selTimerId !== -1) {
      clearInterval(this.selTimerId)
      this.selTimerId = -1
    }
  }

  private async initializeReader(token: number): Promise<void> {
    this.isLoading = true
    this.viewerReady = false
    this.transferRetryUsed = false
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
    await this.loadPdfAnnotations()
    if (token !== this.loadToken) {
      return
    }
    await this.loadArticleInfo(token)
  }

  private async loadArticleInfo(token: number): Promise<void> {
    if (this.loadedArticleId <= 0) {
      this.isLoading = false
      return
    }
    try {
      const item: LiteratureItem | null = await DBHelper.queryLiteratureItemById(this.loadedArticleId)
      if (item === null || token !== this.loadToken) {
        this.isLoading = false
        return
      }
      // Record the cross-device identity so onContinue can address this item
      // on other devices without numeric-ID assumptions.
      const context: common.UIAbilityContext | undefined = this.getUIContext()?.getHostContext() as common.UIAbilityContext | undefined
      if (!context) return
      const pdfPath: string = await StorageService.resolvePathByItemId(this.loadedArticleId, context)
      if (token !== this.loadToken) {
        return
      }
      if (pdfPath.length > 0) {
        await this.openPdf(pdfPath)
      } else {
        const legacyPath: string = StorageService.resolveLegacyFilePath(item.filePath, context)
        if (legacyPath.length > 0) {
          await this.openPdf(legacyPath)
        } else {
          hilog.error(DOMAIN, TAG, 'No PDF attachment found for article ' + this.loadedArticleId.toString())
          this.isLoading = false
        }
      }
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'loadArticleInfo failed: ' + (e as Error).message)
      this.isLoading = false
    }
  }

  private async openPdf(fullPath: string): Promise<void> {
    try {
      if (!fs.accessSync(fullPath)) {
        hilog.error(DOMAIN, TAG, 'PDF file not found: ' + fullPath)
        this.isLoading = false
        return
      }
      const fileSize: number = fs.statSync(fullPath).size
      if (fileSize <= 0) {
        throw new Error('PDF file is empty')
      }
      // PDF.js returns the authoritative page count after parsing. Scanning the
      // entire file for /Type /Page markers blocks ArkUI and is unreliable for
      // compressed object streams. Only retain the path and stream on demand.
      this.totalPages = 1
      const savedPage: number = PreferencesUtil.getPdfReadPage(this.loadedArticleId)
      this.currentPage = savedPage > 1 ? savedPage : 1
      this.pageInput = this.currentPage.toString()
      // The DB reading record is authoritative (it also carries lastReadTime
      // for the 最近阅读 list); the preference is the fast in-memory cache.
      try {
        const dbState: PdfReadingState | null =
          await DBHelper.queryPdfReadingState(this.loadedArticleId)
        if (dbState !== null && dbState.currentPage > this.currentPage) {
          this.currentPage = dbState.currentPage
          this.pageInput = this.currentPage.toString()
        }
      } catch (_stateError) {
      }
      this.pdfPath = fullPath
      this.pdfFileSize = fileSize
      if (this.webPageReady && this.isActive) {
        this.sendPdfToViewer()
      }
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'openPdf failed: ' + (e as Error).message)
    } finally {
      this.isLoading = false
    }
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
    for (let i: number = 0; i < 120; i++) {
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
        setTimeout((): void => { resolve() }, 500)
      })
    }
    return false
  }

  private async sendPdfToViewer(): Promise<void> {
    if (!this.isActive || this.pdfPath.length === 0 || this.pdfFileSize <= 0 ||
      this.activeTransferToken !== 0) {
      return
    }
    const token: number = this.loadToken
    const transferPath: string = this.pdfPath
    const expectedFileSize: number = this.pdfFileSize
    this.activeTransferToken = token
    let file: fs.File | null = null
    let chunkIndex: number = 0
    let transferredBytes: number = 0
    try {
      // Gate the transfer on the page script; onPageEnd can fire before the
      // inline functions exist on restored tabs.
      const scriptReady: boolean = await this.waitForViewerScript(token)
      if (token !== this.loadToken) return
      if (!scriptReady) {
        throw new Error('viewer page script not ready')
      }
      await this.controller.runJavaScript(
        "window.configureReader('" + this.viewMode + "', " + this.zoomScale.toString() + ", '" + this.fitMode + "')")
      await this.controller.runJavaScript(this.readerThemeScript(this.activeReaderTheme()))
      const hostContext: Context = this.getUIContext().getHostContext() as Context
      await this.controller.runJavaScript(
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
          close: I18nUtil.getString(hostContext, $r('app.string.pdf_close_sidebar').id)
        }) + ')')
      if (token !== this.loadToken) return
      const expectedChunks: number = Math.ceil(expectedFileSize / PDF_TRANSFER_CHUNK_SIZE)
      await this.runJs(
        'window.beginPdfTransfer(' + expectedChunks.toString() + ', ' + this.currentPage.toString() + ', ' +
          expectedFileSize.toString() + ')', 8000)
      file = fs.openSync(transferPath, fs.OpenMode.READ_ONLY)
      hilog.info(DOMAIN, TAG, `[inst${this.instanceId}] sendPdfToViewer: fd opened, size=${expectedFileSize}, path=${transferPath}`)
      const helper: util.Base64Helper = new util.Base64Helper()
      while (transferredBytes < expectedFileSize) {
        if (token !== this.loadToken) return
        const readSize: number = Math.min(PDF_TRANSFER_CHUNK_SIZE, expectedFileSize - transferredBytes)
        const chunk: Uint8Array = new Uint8Array(readSize)
        const bytesRead: number = await fs.read(file.fd, chunk.buffer)
        if (bytesRead <= 0) break
        const payload: Uint8Array = bytesRead === chunk.length ? chunk : chunk.slice(0, bytesRead)
        const base64Chunk: string = await helper.encodeToString(payload)
        if (token !== this.loadToken) return
        await this.runJs(
          'window.appendPdfChunk(' + chunkIndex.toString() + ', ' + JSON.stringify(base64Chunk) + ')', 8000)
        transferredBytes += bytesRead
        chunkIndex++
        if (chunkIndex % 8 === 0) {
          hilog.info(DOMAIN, TAG, `[inst${this.instanceId}] sendPdfToViewer: chunk ${chunkIndex}, bytes ${transferredBytes}/${expectedFileSize}`)
          await new Promise<void>((resolve: () => void): void => {
            setTimeout((): void => { resolve() }, 0)
          })
        }
      }
      hilog.info(DOMAIN, TAG, `sendPdfToViewer: all ${chunkIndex} chunks sent, total=${transferredBytes}`)
      if (transferredBytes !== expectedFileSize) {
        throw new Error('PDF file changed or ended during transfer')
      }
      if (token !== this.loadToken) return
      // ArkWeb does not await a JavaScript Promise result on this platform. Load annotations before
      // starting the asynchronous PDF parse so the first render always sees the persisted collection.
      await this.controller.runJavaScript('window.loadAnnotations(' + this.annotationsJson + ')')
      await this.controller.runJavaScript(
        "window.setAnnotationTool('select', '" + this.highlightColor + "', " +
          JSON.stringify('Text Note') + ')')
      await this.controller.runJavaScript("window.setSelectionColor('rgba(113,173,253,0.42)')")
      hilog.info(DOMAIN, TAG, `[inst${this.instanceId}] sendPdfToViewer: calling finishPdfTransfer`)
      // ArkWeb does not await JS promises: finishPdfTransfer resolves as null
      // immediately, so poll the viewer until the document is really rendered
      // (or the parse reports an error) before declaring readiness.
      await this.controller.runJavaScript('window.finishPdfTransfer()')
      let ready: boolean = false
      let parseError: string = ''
      for (let attempt: number = 0; attempt < 40; attempt++) {
        if (token !== this.loadToken) return
        await new Promise<void>((resolve: () => void): void => {
          setTimeout((): void => { resolve() }, 500)
        })
        if (token !== this.loadToken) return
        try {
          const flagJson: string = await this.controller.runJavaScript(
            'JSON.stringify({ready: window.__pdfReady === true, error: window.__pdfParseError || null, ' +
              'hasFinish: (typeof window.finishPdfTransfer !== "undefined"), ' +
              'url: String(location.href).substring(String(location.href).length - 40)})')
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
      this.viewerReady = true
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
      // Extract full text in the viewer and cache it for AI summarization
      this.controller.runJavaScript('window.beginTextExtraction()').catch((): void => {
      })
      this.pollTextCache(token)
    } catch (e) {
      hilog.error(DOMAIN, TAG, `[inst${this.instanceId}] sendPdfToViewer failed at chunk=${chunkIndex}, bytes=${transferredBytes}/${expectedFileSize}: ${(e as Error).message}`)
      if (!this.transferRetryUsed) {
        // One automatic retry: restored tabs can race the page load and waste
        // the first transfer on a not-yet-defined script context.
        this.transferRetryUsed = true
        setTimeout((): void => {
          if (this.activeTransferToken === 0 && this.webPageReady && this.isActive) {
            hilog.info(DOMAIN, TAG, `[inst${this.instanceId}] retrying PDF transfer`)
            this.sendPdfToViewer()
          }
        }, 1500)
        return
      }
      // Ask the viewer to show its failure state; if the transfer already
      // started but never completed, finishPdfTransfer throws 'incomplete'
      // and the status host switches from the spinner to the error text.
      this.controller.runJavaScript(
        'if (window.finishPdfTransfer) { window.finishPdfTransfer() }').catch((): void => {
      })
    } finally {
      if (file !== null) {
        try { fs.closeSync(file) } catch (_e) {}
      }
      if (this.activeTransferToken === token) {
        this.activeTransferToken = 0
      }
    }
  }


  private async pollTextCache(token: number): Promise<void> {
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
          const text: string = this.normalizeJavaScriptResult(rawText)
          if (text.length > 200 && this.loadedArticleId > 0) {
            hilog.info(DOMAIN, TAG, `text cached: article=${this.loadedArticleId} ` +
              `chars=${text.length} head=${text.substring(0, 40).replace(new RegExp('\\s+', 'g'), ' ')}`)
            const ctx: common.UIAbilityContext | undefined =
              AppStorage.get<common.UIAbilityContext>('abilityContext')
            if (ctx !== undefined) {
              await PdfTextCache.write(ctx, this.loadedArticleId, text)
            }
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
    if (this.contextMenuResult) {
      this.contextMenuResult.closeContextMenu()
      this.contextMenuResult = undefined
    }
  }

  /** Poll the in-page selection; remember the reading page while at it. */
  private async pollSelection(): Promise<void> {
    if (!this.viewerReady || !this.isActive || this.selPollInFlight) {
      return
    }
    this.selPollInFlight = true
    try {
      const raw: string = await this.controller.runJavaScript('window.getSelectionText()')
      const normalized: string = this.normalizeJavaScriptResult(raw)
      const info: Record<string, Object> = JSON.parse(normalized) as Record<string, Object>
      const text: string = (info['text'] as string) ?? ''
      const page: number = (info['page'] as number) ?? 1
      if (page > 0 && page !== this.lastSavedPage && this.loadedArticleId > 0) {
        this.lastSavedPage = page
        PreferencesUtil.setPdfReadPage(this.loadedArticleId, page)
        this.persistReadingState(page)
      }
      const trimmed: string = text.trim()
      const hasSel: boolean = trimmed.length >= 8
      const hadSel: boolean = this.selText.length >= 8
      if (hasSel !== hadSel) {
        hilog.info(DOMAIN, TAG,
          `[inst${this.instanceId}] pollSelection: hasSel=${hasSel.toString()}, ` +
          `len=${trimmed.length.toString()}, page=${page.toString()}`)
      }
      this.selText = hasSel ? trimmed : ''
      this.selPage = page
      // US5 toggle gate (change 4, SC-010): once translation is switched
      // off, an already-open panel must not linger — close it on the very
      // next poll and invalidate every in-flight callback through the
      // existing trSeq mechanism ("no residual panel mid-translation").
      if (!this.translateEnabled && this.trPanelOpen) {
        this.trSeq++
        this.trPanelOpen = false
      }
      // Annotation suppression gate (US2 change 6, SC-013): annotateActive
      // merges the three suppression sources — (a) mode: an annotation tool
      // (highlight/underline/note) is active, (b) popup: a reader popup
      // (annotation menu / color dialog) is open, (c) session: the context
      // menu marked this selection. While active the stable-selection
      // trigger below never fires, and an already-open panel closes on this
      // very poll — trSeq++ invalidates every in-flight callback through the
      // existing race mechanism. The poll-unified check converges all three
      // sources in one place (same pattern as the translateEnabled gate
      // above); the <=500ms poll period keeps the close perceptually
      // instant, so no per-operation close logic is needed elsewhere.
      const annotateActive: boolean = this.annotationMode !== 'select' ||
        this.popupMode.length > 0 || this.trAnnotateSuppress
      if (this.trPanelOpen && annotateActive) {
        this.trSeq++
        this.trPanelOpen = false
      }
      // Selection-stability gate (change 3, SC-009): auto-translate only
      // after the selection text stays identical for SEL_STABLE_WINDOW_MS.
      // While the user keeps dragging, every poll sees a different (growing)
      // text and restarts the window — 0 misfires mid-drag; the final
      // complete selection is what gets translated. A long-press word pick
      // (single selection event) passes the same window. The same text only
      // auto-translates once per selection session; re-selecting it after a
      // cancel re-enters the trigger and runPanelTranslate() serves the
      // TranslateManager cache instantly (no new request).
      if (hasSel) {
        if (trimmed !== this.selStableText) {
          this.selStableText = trimmed
          this.selStableAt = Date.now()
        } else if (trimmed !== this.selAutoTranslated &&
          Date.now() - this.selStableAt >= SEL_STABLE_WINDOW_MS) {
          // US5 toggle gate (change 4, SC-010): translation disabled -> do
          // not trigger at all. Crucially selAutoTranslated is NOT written,
          // so the very same stable selection still triggers normally the
          // moment the user turns the switch back on.
          // Annotation suppression (change 6, SC-013) rides the same rule:
          // suppressed -> skip the trigger and do NOT write
          // selAutoTranslated either, so the identical selection still fires
          // the moment suppression lifts (tool back to select / popup
          // closed); a fresh selection after a session-cleared re-select
          // re-enters here and serves the cache instantly when present.
          if (this.translateEnabled && !annotateActive) {
            this.selAutoTranslated = trimmed
            hilog.info(DOMAIN, TAG,
              `[inst${this.instanceId}] selection stable ` +
              `${(Date.now() - this.selStableAt).toString()}ms, ` +
              `len=${trimmed.length.toString()}`)
            this.autoTranslateSelection()
          }
        }
      } else if (hadSel) {
        // Selection cancelled (change 2, SC-008): clear the stability
        // bookkeeping first so the cancelled selection can never trigger a
        // translation afterwards (change 3), then close the panel — trSeq++
        // invalidates every in-flight translation callback so a late
        // response never rewrites panel state after dismissal.
        this.selStableText = ''
        this.selStableAt = 0
        this.selAutoTranslated = ''
        // Session suppression ends with the selection (US2 change 6,
        // SC-013): hasSel true->false is the single clearing point — the
        // close-panel, cache-hit and retry paths never clear it (session
        // semantics ride on the selection, not on the panel).
        this.trAnnotateSuppress = false
        if (this.trPanelOpen) {
          this.trSeq++
          this.trPanelOpen = false
        }
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG,
        `[inst${this.instanceId}] pollSelection failed: ` + (e as Error).message)
    } finally {
      this.selPollInFlight = false
    }
  }

  /**
   * Keep a floating bar (roughly 228vp wide) anchored at x but fully inside
   * the reader area. readerToolbarWidth tracks the component width via the
   * toolbar Row's onAreaChange.
   */
  private clampPopupX(anchorX: number): number {
    const popupWidth: number = 228
    if (this.readerToolbarWidth > popupWidth) {
      return Math.min(Math.max(8, anchorX), this.readerToolbarWidth - popupWidth - 8)
    }
    return Math.max(8, anchorX)
  }

  /** Clamp value into [lo, hi]; an inverted range (tiny areas) keeps lo. */
  private clampPanelCoord(value: number, lo: number, hi: number): number {
    return Math.min(Math.max(value, lo), Math.max(hi, lo))
  }

  /**
   * Compute the panel position for an open call (US2 change 5, SC-012):
   * anchor at the last pointer-lift end point, offset to its lower right,
   * X-clamped fully inside the reader area; no pointer record ever captured
   * -> previous top-right fallback. Called from runPanelTranslate() every
   * time the panel opens, so consecutive selections each relocate to their
   * own end point while a retry recomputes the identical position from the
   * unchanged end-point values (panel stays where it was).
   * Change 8 (FR-019b, SC-015): a trEndValid record sitting exactly at (0,0)
   * is degraded to the same top-right fallback (defence in depth behind the
   * capture-side rejection) — the zero-degrade path shares the fallback
   * formula rather than adding a third positioning branch, so the panel can
   * never land at the top-left corner (12,12) in any scenario.
   */
  private positionTranslatePanel(): void {
    const areaW: number = this.readerToolbarWidth
    const panelW: number = Math.min(300, areaW * 0.42)
    if (this.trEndValid && !(this.trEndX === 0 && this.trEndY === 0)) {
      this.trPanelX = this.clampPanelCoord(this.trEndX + TR_PANEL_OFFSET, 8, areaW - panelW - 8)
      this.trPanelY = Math.max(this.trEndY + TR_PANEL_OFFSET, 8)
      hilog.info(DOMAIN, TAG, `[inst${this.instanceId}] tr-panel pos branch=end-point valid=${this.trEndValid.toString()} end=(${this.trEndX},${this.trEndY}) areaW=${areaW} panelW=${panelW} panel=(${this.trPanelX},${this.trPanelY})`)
    } else {
      // Fallback (change 5): previous fixed top-right formula when no
      // pointer lift was ever captured (non-pointer selections). Change 8:
      // a (0,0) polluted record with trEndValid=true degrades here too
      // (zero-degrade) — same computation path, only the log label differs.
      this.trPanelX = areaW - panelW - 12
      this.trPanelY = 10
      const branch: string = this.trEndValid ? 'zero-degrade' : 'fallback'
      hilog.info(DOMAIN, TAG, `[inst${this.instanceId}] tr-panel pos branch=${branch} valid=${this.trEndValid.toString()} end=(${this.trEndX},${this.trEndY}) areaW=${areaW} panelW=${panelW} panel=(${this.trPanelX},${this.trPanelY})`)
    }
  }

  /**
   * Callback-style Y clamp (US2 change 5, SC-012): re-clamp against the
   * panel's live height every time its area changes — streaming LLM output
   * growing the content, a panel anchored near the bottom edge, or a window
   * resize all keep the panel 100% fully visible whatever the content
   * height. Idempotent, so a re-entrant area callback converges.
   */
  private clampTranslatePanelY(): void {
    if (this.readerAreaHeight <= 0 || this.trPanelHeight <= 0) {
      return
    }
    this.trPanelY = this.clampPanelCoord(this.trPanelY, 8,
      Math.max(8, this.readerAreaHeight - this.trPanelHeight - 8))
  }

  /**
   * Re-clamp the open panel when the reader area itself resizes (US2 change
   * 5, SC-012): X against the new width, Y against the new height with the
   * last known panel height. The panel's own onAreaChange refines Y right
   * after if its measured height shifted.
   */
  private clampTranslatePanelToArea(): void {
    const areaW: number = this.readerToolbarWidth
    const panelW: number = Math.min(300, areaW * 0.42)
    this.trPanelX = this.clampPanelCoord(this.trPanelX, 8, areaW - panelW - 8)
    this.clampTranslatePanelY()
  }

  /**
   * Select-to-translate entry: called once the selection poll sees the
   * selection settle — its text unchanged for the stability window (change 3,
   * SC-009). Race-safe via the trSeq snapshot captured inside
   * runPanelTranslate — a newer selection invalidates every stale callback.
   */
  private autoTranslateSelection(): void {
    this.runPanelTranslate(this.selText)
  }

  /** Retry the current panel content (selection may already be cancelled). */
  private retryPanelTranslate(): void {
    this.runPanelTranslate(this.trRaw)
  }

  /**
   * Core panel translation flow: open panel -> capture race snapshot ->
   * precheck service config -> cache lookup -> TranslateManager.translate.
   * Every async path (onPartial / success / failure) compares the captured
   * seq first and drops itself when a newer selection arrived (SC-007).
   */
  private runPanelTranslate(raw: string): void {
    if (raw.trim().length === 0) {
      return
    }
    const seq: number = ++this.trSeq
    this.trPanelOpen = true
    // Anchor the freshly opened panel at the drag end point (change 5,
    // SC-012) — or the top-right fallback when no lift was captured. Runs on
    // every open, so a new selection relocates while a retry lands on the
    // same coordinates (no repositioning drift).
    this.positionTranslatePanel()
    this.trBusy = true
    this.trRaw = raw
    this.trResult = ''
    this.trError = ''
    // Service prechecks migrated from the removed runSelectionTranslate();
    // errors render inside the panel instead of a toast.
    const serviceId: string = PreferencesUtil.getTranslateService()
    if (serviceId === 'llm' && !LlmService.isConfigured()) {
      this.trBusy = false
      this.trError = this.uiLlmNotConfigured
      return
    }
    const def: TranslateServiceDef | null = TranslateManager.getServiceById(serviceId)
    if (def !== null && def.requiresSecret && TranslateSecretStore.getSecret(serviceId).length === 0) {
      this.trBusy = false
      this.trError = this.uiNoSecret
      return
    }
    // Cache hit: show immediately without touching the network.
    const cached: string = TranslateManager.getCachedResult(raw) ?? ''
    if (cached.length > 0 && seq === this.trSeq) {
      this.trResult = cached
      this.trBusy = false
      return
    }
    TranslateManager.translate(raw, {
      onPartial: (text: string): void => {
        if (seq !== this.trSeq) {
          return
        }
        this.trResult = text
      }
    }).then((result: string): void => {
      if (seq !== this.trSeq) {
        return
      }
      this.trResult = result
      this.trBusy = false
    }).catch((e: Error): void => {
      if (seq !== this.trSeq) {
        return
      }
      this.trError = e.message
      this.trBusy = false
    })
  }

  private async loadPdfAnnotations(): Promise<void> {
    if (this.loadedArticleId <= 0) {
      return
    }
    try {
      const raw: string = await DBHelper.queryPdfAnnotationsJson(this.loadedArticleId)
      const normalized: string = this.normalizeJavaScriptResult(raw)
      const parsed: Array<Object> = JSON.parse(normalized) as Array<Object>
      this.annotationsJson = normalized
      if (normalized !== raw) {
        await DBHelper.savePdfAnnotationsJson(this.loadedArticleId, normalized)
      }
    } catch (e) {
      this.annotationsJson = '[]'
      hilog.warn(DOMAIN, TAG, 'loadPdfAnnotations reset invalid data: ' + (e as Error).message)
    }
  }

  private async syncViewerState(): Promise<void> {
    if (!this.isActive || !this.viewerReady || this.isSyncing) {
      return
    }
    this.isSyncing = true
    try {
      const value: string = await this.controller.runJavaScript('window.getViewerState()')
      if (value === null || value === undefined || value.length === 0 || value === 'null') {
        // Viewer not ready yet (or ArkWeb serialized the result as null) — skip
        this.isSyncing = false
        return
      }
      const normalized: string = this.normalizeJavaScriptResult(value)
      const state: Record<string, Object> = JSON.parse(normalized) as Record<string, Object>
      const page: number = Number(state['page'] ?? this.currentPage)
      const pageCount: number = Number(state['totalPages'] ?? this.totalPages)
      const scale: number = (state['zoomScale'] ?? this.zoomScale) as number
      const revision: number = (state['annotationRevision'] ?? this.savedAnnotationRevision) as number
      const viewerColor: string = (state['annotationColor'] ?? this.highlightColor) as string
      this.currentPage = page
      this.totalPages = pageCount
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
      }
      if (state['searchFocusRequested'] === true) {
        this.pdfSearchActive = true
        if (this.searchFocusTimerId !== -1) {
          clearTimeout(this.searchFocusTimerId)
        }
        this.searchFocusTimerId = setTimeout(() => {
          this.searchFocusTimerId = -1
          this.pdfSearchInputController.caretPosition(0)
        }, 100)
      }
      if (viewerColor.length > 0) {
        this.highlightColor = viewerColor.toLowerCase()
      }
      if (!this.isEditingPage) {
        this.pageInput = this.currentPage.toString()
      }
      if (revision !== this.savedAnnotationRevision) {
        await this.captureAnnotations(this.loadedArticleId)
        this.savedAnnotationRevision = revision
      }
      // Check for annotation click (left-click polling)
      if (this.popupMode.length === 0) {
        const clickResult: string = await this.controller.runJavaScript('window.getClickedAnnotation()')
        const clickNormalized: string = this.normalizeJavaScriptResult(clickResult)
        if (clickNormalized !== 'null' && clickNormalized.length > 0) {
          try {
            const clickParsed: Record<string, string> = JSON.parse(clickNormalized) as Record<string, string>
            const density: number = display.getDefaultDisplaySync().densityPixels
            const annRect: Record<string, string> = JSON.parse(clickParsed['rect'] ?? '{}') as Record<string, string>
            this.annotationPopupId = clickParsed['annotationId'] ?? ''
            this.annotationPopupColor = clickParsed['color'] ?? ''
            this.annotationPopupText = clickParsed['text'] ?? ''
            this.annotationPopupX = this.clampPopupX(parseFloat(annRect['left'] ?? '0') / density)
            this.annotationPopupY = parseFloat(annRect['top'] ?? '0') / density
            this.annotationPopupVisible = true
            this.popupMode = 'annotation'
            this.runViewerScript("window.selectAnnotationById('" + this.annotationPopupId + "')")
          } catch (e) {
            hilog.warn(DOMAIN, TAG, 'parse clicked annotation failed: ' + (e as Error).message)
          }
        }
      }
      // Check for PDF built-in link click (external URL navigation)
      if (this.popupMode.length === 0) {
        const linkResult: string = await this.controller.runJavaScript('window.getClickedPdfLink()')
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
      this.isSyncing = false
    }
  }

  private async captureAnnotations(articleId: number): Promise<void> {
    if (!this.viewerReady || articleId <= 0) {
      return
    }
    try {
      const value: string = await this.controller.runJavaScript('window.exportAnnotations()')
      const normalized: string = this.normalizeJavaScriptResult(value)
      JSON.parse(normalized)
      if (normalized !== this.annotationsJson) {
        if (articleId === this.loadedArticleId) {
          this.annotationsJson = normalized
        }
        await DBHelper.savePdfAnnotationsJson(articleId, normalized)
      }
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'captureAnnotations failed: ' + (e as Error).message)
    }
  }

  /**
   * Persist the reading page immediately before the viewer goes away (tab
   * switch or component teardown). The periodic poll only saves on page
   * change, so the final page can otherwise be lost to a process kill.
   */
  private async flushReadingState(): Promise<void> {
    if (!this.viewerReady || this.loadedArticleId <= 0) {
      return
    }
    try {
      const value: string = await this.runJs('window.getViewerState()', 3000)
      if (value === null || value === undefined || value.length === 0 || value === 'null') {
        return
      }
      const state: Record<string, Object> =
        JSON.parse(this.normalizeJavaScriptResult(value)) as Record<string, Object>
      const page: number = Number(state['page'] ?? 0)
      if (page > 0) {
        if (page !== this.lastSavedPage) {
          this.lastSavedPage = page
          PreferencesUtil.setPdfReadPage(this.loadedArticleId, page)
        }
        // Save even when the page did not move: closing the reader must bump
        // lastReadTime so the item shows up in 最近阅读.
        await this.persistReadingState(page)
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'flushReadingState failed: ' + (e as Error).message)
    }
  }

  /** Upsert the DB reading record (page position + lastReadTime for 最近阅读). */
  private async persistReadingState(page: number): Promise<void> {
    if (this.loadedArticleId <= 0 || page <= 0) {
      return
    }
    try {
      const record: PdfReadingState = new PdfReadingState()
      record.articleId = this.loadedArticleId
      record.currentPage = page
      record.totalPages = this.totalPages
      record.lastReadTime = Date.now()
      record.zoomScale = this.zoomScale
      record.viewMode = this.viewMode
      record.fitMode = this.fitMode
      await DBHelper.savePdfReadingState(record)
    } catch (e) {
      hilog.warn(DOMAIN, TAG, `persistReadingState failed: ${(e as Error).message}`)
    }
  }

  private releaseViewerDocument(): void {
    this.viewerReady = false
    if (!this.webPageReady) {
      return
    }
    this.controller.runJavaScript('window.releasePdfDocument()').catch((error: Error) => {
      hilog.warn(DOMAIN, TAG, 'releasePdfDocument failed: ' + error.message)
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
    this.sidebarMode = this.sidebarMode.length > 0 ? '' : 'outline'
    PreferencesUtil.setReaderSidebarMode(this.sidebarMode)
    this.runViewerScript("window.setSidebarVisible('" + this.sidebarMode + "')")
  }

  private selectAnnotationTool(mode: string): void {
    this.annotationMode = this.annotationMode === mode ? 'select' : mode
    this.runViewerScript(
      "window.setAnnotationTool('" + this.annotationMode + "', '" + this.highlightColor + "', " +
        JSON.stringify(this.annotationMode === 'note' ? 'Note' : 'Text Note') + ')')
  }

  private handleContextMenuShow(event: OnContextMenuShowEvent): void {
    if (!event || !event.param) {
      return
    }
    // Annotation-intent session suppression (US2 change 6, SC-013): a
    // context menu summoned over an existing selection marks this selection
    // session — from here on it must not auto-translate (even after the
    // menu closes or is cancelled). The flag lives until the selection ends
    // (hasSel true->false); re-selecting text afterwards starts a fresh
    // session where auto-translate works again (cache hits show instantly).
    if (this.selText.length > 0) {
      this.trAnnotateSuppress = true
    }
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

  private async onMenuChangeColor(color: string): Promise<void> {
    if (this.contextAnnotationId.length > 0) {
      this.runViewerScript(
        "window.updateAnnotationColor('" + this.contextAnnotationId + "', '" + color + "')")
      await this.captureAnnotations(this.loadedArticleId)
    }
    this.popupMode = ''
  }

  private async onMenuDeleteAnnotation(): Promise<void> {
    if (this.contextAnnotationId.length > 0) {
      this.runViewerScript("window.deleteAnnotationById('" + this.contextAnnotationId + "')")
      await this.captureAnnotations(this.loadedArticleId)
    }
    this.popupMode = ''
  }

  private onMenuCreateHighlight(color: string): void {
    this.runViewerScript(
      "window.setAnnotationTool('highlight', '" + color + "', " +
        JSON.stringify('Text Note') + ')')
    this.highlightColor = color.toLowerCase()
    this.popupMode = ''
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
    this.highlightColor = color.toLowerCase()
    this.popupMode = ''
    if (!this.viewerReady) {
      return
    }
    try {
      const result: string = await this.controller.runJavaScript(
        "window.createAnnotationFromSelection('" + color + "', 'highlight')")
      await this.controller.runJavaScript(
        "window.setAnnotationTool('select', '" + color + "', " + JSON.stringify('Text Note') + ')')
      if (this.normalizeJavaScriptResult(result) === 'ok') {
        await this.captureAnnotations(this.loadedArticleId)
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'apply highlight color failed: ' + (e as Error).message)
    }
  }

  private onToolbarColorPick(color: string): void {
    this.highlightColor = color.toLowerCase()
    this.showAnnotationColorPicker = false
    this.runViewerScript(
      "window.setAnnotationTool('" + this.annotationMode + "', '" + this.highlightColor + "', " +
        JSON.stringify('Text Note') + ')')
  }

  private async onAnnotationPopupColorChange(color: string): Promise<void> {
    if (this.annotationPopupId.length > 0) {
      this.runViewerScript(
        "window.updateAnnotationColor('" + this.annotationPopupId + "', '" + color + "')")
      this.annotationPopupColor = color.toLowerCase()
      await this.captureAnnotations(this.loadedArticleId)
    }
  }

  private async onAnnotationPopupDelete(): Promise<void> {
    if (this.annotationPopupId.length > 0) {
      this.runViewerScript("window.deleteAnnotationById('" + this.annotationPopupId + "')")
      await this.captureAnnotations(this.loadedArticleId)
    }
    this.popupMode = ''
  }

  @Builder
  annotationPopupBuilder() {
    Column() {
      // Header: color dot + text excerpt
      Row({ space: 8 }) {
        Text('')
          .width(14)
          .height(14)
          .backgroundColor(this.annotationPopupColor)
          .borderRadius(7)
        Text(this.annotationPopupText.length > 40 ?
          this.annotationPopupText.substring(0, 40) + '...' : this.annotationPopupText)
          .fontSize(12)
          .fontColor(this.fontSecondary)
          .maxLines(2)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)
      }
      .width('100%')
      .padding({ left: 10, right: 10, top: 8, bottom: 4 })
      .alignItems(VerticalAlign.Center)

      // Color modification panel
      Row({ space: 7 }) {
        ForEach(ANNOTATION_COLORS, (color: string) => {
          Text('')
            .width(20)
            .height(20)
            .backgroundColor(color)
            .borderRadius(10)
            .border({
              width: this.annotationPopupColor === color ? 2 : 0,
              color: this.brandPrimary
            })
            .onClick(() => {
              this.onAnnotationPopupColorChange(color)
            })
        }, (color: string) => color)
      }
      .justifyContent(FlexAlign.Center)
      .padding({ left: 10, right: 10, top: 4, bottom: 4 })

      // Delete button
      Button($r('app.string.pdf_delete_annotation'))
        .fontSize(12)
        .height(28)
        .padding({ left: 12, right: 12 })
        .fontColor(this.fontError)
        .backgroundColor(this.errorBackground)
        .borderRadius(4)
        .margin({ top: 4, bottom: 8 })
        .onClick(() => {
          this.onAnnotationPopupDelete()
        })
    }
    .backgroundColor(this.componentBackground)
    .borderRadius(8)
    .shadow({ radius: 8, color: this.shadowLight })
    .width(232)
  }

  private showToastMessage(message: string): void {
    try {
      this.getUIContext().getPromptAction().showToast({ message: message })
    } catch (_e) {
    }
  }

  /** Copy the panel translation to the system pasteboard with a toast. */
  private copyTranslateResult(): void {
    if (this.trResult.length === 0) {
      return
    }
    try {
      const data: pasteboard.PasteData = pasteboard.createData(
        pasteboard.MIMETYPE_TEXT_PLAIN, this.trResult)
      pasteboard.getSystemPasteboard().setData(data).then(() => {
        this.showToastMessage(this.uiTrCopied)
      }).catch((e: Error): void => {
        hilog.warn(DOMAIN, TAG, 'Copy translation failed: ' + e.message)
      })
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'Copy translation failed: ' + (e as Error).message)
    }
  }

  /**
   * Right-side floating translation panel (Zotero-style): floats above the
   * PDF as a Stack child (does not shrink the page), anchored top-right.
   * Shows the translation only — the raw-text block is gone (change 3);
   * trRaw stays internal for retry/cache. Cancelled selections keep the
   * content; the close button hides it until the next selection reopens it.
   */
  @Builder
  translatePanelBuilder() {
    Column() {
      // Title row: panel title + busy indicator + close button.
      Row({ space: 6 }) {
        Text(this.uiTrPanelTitle)
          .fontSize(12)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.fontPrimary)
          .layoutWeight(1)
        if (this.trBusy) {
          LoadingProgress()
            .width(14)
            .height(14)
            .color(this.brandPrimary)
        }
        Text(this.uiTrClose)
          .fontSize(11)
          .fontColor(this.fontSecondary)
          .padding({ left: 8, right: 8, top: 4, bottom: 4 })
          .borderRadius(6)
          .onClick(() => {
            // Same invalidation semantics as the selection-cancel path:
            // bump trSeq so in-flight callbacks are dropped after close.
            this.trSeq++
            this.trPanelOpen = false
          })
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)
      .padding({ left: 12, right: 6, top: 8, bottom: 6 })

      // Translation block (change 3: translation only, no raw-text block):
      // error / translating placeholder / MarkdownLite.
      Scroll() {
        Column() {
          if (this.trError.length > 0) {
            Text(this.uiTrFailed)
              .fontSize(11)
              .fontWeight(FontWeight.Medium)
              .fontColor(this.fontError)
              .width('100%')
            Text(this.trError)
              .fontSize(10)
              .fontColor(this.fontSecondary)
              .width('100%')
              .margin({ top: 4 })
          } else if (this.trResult.length === 0) {
            Text(this.uiTrTranslating)
              .fontSize(11)
              .fontColor(this.fontSecondary)
              .width('100%')
          } else {
            MarkdownLite({
              content: this.trResult,
              fontPrimary: this.fontPrimary,
              fontSecondary: this.fontSecondary,
              fontTertiary: this.fontSecondary,
              brandPrimary: this.brandPrimary,
              codeBackground: this.inputBackground,
              dividerColor: this.dividerColor
            })
          }
        }
        .width('100%')
        .alignItems(HorizontalAlign.Start)
      }
      .constraintSize({ maxHeight: 220 })
      .width('100%')
      .scrollBar(BarState.Auto)
      .edgeEffect(EdgeEffect.None)
      .align(Alignment.Top)
      .padding({ left: 12, right: 12 })

      // Action row: copy (success only) + retry (not while busy).
      Row({ space: 8 }) {
        if (!this.trBusy && this.trError.length === 0 && this.trResult.length > 0) {
          Text(this.uiTrCopy)
            .fontSize(11)
            .fontWeight(FontWeight.Medium)
            .fontColor(this.brandPrimary)
            .padding({ left: 12, right: 12, top: 6, bottom: 6 })
            .borderRadius(6)
            .backgroundColor(this.inputBackground)
            .border({ width: 1.5, color: this.brandPrimary })
            .onClick(() => {
              this.copyTranslateResult()
            })
        }
        if (!this.trBusy) {
          Text(this.uiTrRetry)
            .fontSize(11)
            .fontWeight(FontWeight.Medium)
            .fontColor(this.fontPrimary)
            .padding({ left: 12, right: 12, top: 6, bottom: 6 })
            .borderRadius(6)
            .backgroundColor(this.inputBackground)
            .border({ width: 1.5, color: this.dividerColor })
            .onClick(() => {
              this.retryPanelTranslate()
            })
        }
      }
      .width('100%')
      .justifyContent(FlexAlign.End)
      .alignItems(VerticalAlign.Center)
      .padding({ left: 12, right: 12, top: 8, bottom: 10 })
    }
    .width(Math.min(300, this.readerToolbarWidth * 0.42))
    .constraintSize({ maxHeight: '60%' })
    // Panel follows the drag end point (change 5, SC-012): trPanelX/trPanelY
    // are computed in positionTranslatePanel() on open (end-point lower
    // right + X clamp + top-right fallback) and refined below.
    .position({ x: this.trPanelX, y: this.trPanelY })
    .onAreaChange((_oldArea: Area, newArea: Area) => {
      // Callback-style Y clamp (change 5, SC-012): keep the last measured
      // height and re-clamp Y on every area change — streaming content
      // growth, a bottom-edge anchor, or a reader-area resize never push
      // the panel out of the visible area. Idempotent per height value.
      if (typeof newArea.height === 'number') {
        this.trPanelHeight = newArea.height
        this.clampTranslatePanelY()
      }
    })
    .backgroundColor(this.componentBackground)
    .borderRadius(10)
    .border({ width: 1, color: this.dividerColor })
    .shadow({ radius: 12, color: 'rgba(0,0,0,0.18)' })
    .clip(true)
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
      .height(30)
      .padding({ left: 9, right: 9 })
      .fontColor(selected ? this.brandPrimary : this.fontPrimary)
      .backgroundColor(selected ? this.rowSelected : this.inputBackground)
      .borderRadius(5)
      .onClick(action)
  }

  @Builder
  iconActionButton(icon: Resource, label: Resource, selected: boolean, hoverKey: string, action: () => void) {
    Stack() {
      Image(icon)
        .width(21)
        .height(21)
        .objectFit(ImageFit.Contain)
    }
    .width(30)
    .height(30)
    .backgroundColor(selected ? this.rowSelected : this.transparent)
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
    .width(30)
    .height(30)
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
    Stack() {
      Image(icon)
        .width(21)
        .height(21)
        .objectFit(ImageFit.Contain)
    }
    .width(30)
    .height(30)
    .backgroundColor(this.annotationMode === mode ? this.rowSelected : this.transparent)
    .borderRadius(5)
    .accessibilityText(label)
    .bindTips(label)
    .onClick(() => {
      this.selectAnnotationTool(mode)
    })
  }

  @Builder
  fitWidthButton() {
    Stack() {
      Image($r('app.media.reader_fit_width'))
        .width(21)
        .height(21)
        .objectFit(ImageFit.Contain)
    }
    .width(30)
    .height(30)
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
    .height(30)
    .padding({ left: 6, right: 5 })
    .backgroundColor(this.showAnnotationColorPicker ? this.rowSelected : this.inputBackground)
    .borderRadius(5)
    .accessibilityText($r('app.string.pdf_highlight_color'))
    .onClick(() => {
      this.showReaderThemePicker = false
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
        .fontSize(11)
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
          .fontSize(11)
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
      MenuItem({ content: $r('app.string.pdf_sidebar') })
        .onClick(() => {
          this.toggleSidebar()
        })
      MenuItem({ content: $r('app.string.pdf_underline') })
        .onClick(() => {
          this.selectAnnotationTool('underline')
        })
      MenuItem({ content: $r('app.string.pdf_note') })
        .onClick(() => {
          this.selectAnnotationTool('note')
        })
      MenuItem({ content: $r('app.string.pdf_text') })
        .onClick(() => {
          this.selectAnnotationTool('text')
        })
      MenuItem({ content: $r('app.string.pdf_area_annotation') })
        .onClick(() => {
          this.selectAnnotationTool('area')
        })
      MenuItem({ content: $r('app.string.pdf_ink') })
        .onClick(() => {
          this.selectAnnotationTool('ink')
        })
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
    .width(30)
    .height(30)
    .borderRadius(5)
    .backgroundColor(this.transparent)
    .accessibilityText($r('app.string.pdf_more_tools'))
    .bindTips($r('app.string.pdf_more_tools'))
    .bindMenu(this.compactToolbarMenuBuilder)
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

  build() {
    Column() {
      // Zotero-style toolbar: annotation tools and appearance | navigation | view mode
      Row() {
        if (!(this.readerToolbarWidth < PDF_TOOLBAR_COMPACT_WIDTH && this.pdfSearchActive)) {
          Row({ space: 2 }) {
            if (this.showBackButton) {
              SymbolGlyph($r('sys.symbol.chevron_left'))
                .width(16)
                .fontSize(18)
                .fontColor([this.fontPrimary])
                .padding(6)
                .borderRadius(12)
                .bindTips($r('app.string.tip_pdf_back'))
                .onClick(() => {
                  this.onBack()
                })
            }
            this.iconActionButton($r('app.media.reader_sidebar'), $r('app.string.pdf_sidebar'),
              this.sidebarMode.length > 0, 'sidebar', (): void => {
                this.toggleSidebar()
              })
            this.annotationToolButton($r('app.media.reader_highlight'), $r('app.string.pdf_highlight'), 'highlight')
            if (this.readerToolbarWidth >= PDF_TOOLBAR_COMPACT_WIDTH) {
              this.annotationToolButton($r('app.media.reader_underline'), $r('app.string.pdf_underline'), 'underline')
              this.annotationToolButton($r('app.media.reader_note'), $r('app.string.pdf_note'), 'note')
              this.annotationToolButton($r('app.media.reader_text'), $r('app.string.pdf_text'), 'text')
              this.annotationToolButton($r('app.media.reader_area'), $r('app.string.pdf_area_annotation'), 'area')
              this.annotationToolButton($r('app.media.reader_ink'), $r('app.string.pdf_ink'), 'ink')
            }
            this.annotationColorButton()
            if (this.readerToolbarWidth >= PDF_TOOLBAR_COMPACT_WIDTH) {
              Divider().vertical(true).height(22).color(this.dividerColor).margin({ left: 3, right: 3 })
            }
            Stack() {
              Image($r('app.media.reader_theme'))
                .width(21)
                .height(21)
                .objectFit(ImageFit.Contain)
            }
            .width(30)
            .height(30)
            .backgroundColor(this.showReaderThemePicker ? this.rowSelected : this.transparent)
            .borderRadius(5)
             .accessibilityText($r('app.string.pdf_reader_theme'))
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
            if (this.readerToolbarWidth < PDF_TOOLBAR_COMPACT_WIDTH) {
              this.compactToolbarMoreButton()
            }
          }
          .layoutWeight(this.readerToolbarWidth < PDF_TOOLBAR_COMPACT_WIDTH ? 0 : 1)
          .justifyContent(FlexAlign.Start)
          .alignItems(VerticalAlign.Center)
        }

        // CENTER: Zoom + Page navigation
        if (!(this.readerToolbarWidth < PDF_TOOLBAR_COMPACT_WIDTH && this.pdfSearchActive)) {
          Row({ space: 4 }) {
            if (this.readerToolbarWidth >= PDF_TOOLBAR_HIDE_ZOOM_WIDTH) {
              this.iconActionButton($r('app.media.reader_zoom_out'), $r('app.string.pdf_zoom_out'), false, 'zoom_out',
                (): void => { this.changeZoom(-0.1) })
              this.iconActionButton($r('app.media.reader_zoom_in'), $r('app.string.pdf_zoom_in'), false, 'zoom_in',
                (): void => { this.changeZoom(0.1) })
            }
            this.fitWidthButton()

            if (this.readerToolbarWidth >= PDF_TOOLBAR_COMPACT_WIDTH) {
              Divider().vertical(true).height(22).color(this.dividerColor)

              this.toolbarButton('‹', false, (): void => {
                if (this.currentPage > 1) this.goToPage(this.currentPage - 1)
              })
              TextInput({ text: this.pageInput })
                .type(InputType.Number)
                .fontSize(12)
                .width(54)
                .height(30)
                .textAlign(TextAlign.Center)
                .backgroundColor(this.componentBackground)
                .border({ width: 1, color: this.dividerColor })
                .borderRadius(5)
                .onFocus(() => { this.isEditingPage = true })
                .onBlur(() => { this.submitPage() })
                .onChange((value: string) => { this.pageInput = value })
                .onSubmit(() => { this.submitPage() })
              Text('/ ' + this.totalPages.toString())
                .fontSize(12)
                .fontColor(this.fontSecondary)
              this.toolbarButton('›', false, (): void => {
                if (this.currentPage < this.totalPages) this.goToPage(this.currentPage + 1)
              })
            }
          }
          .layoutWeight(this.readerToolbarWidth < PDF_TOOLBAR_COMPACT_WIDTH ? 0 : 1)
          .justifyContent(FlexAlign.Center)
          .alignItems(VerticalAlign.Center)
        }

        if (this.readerToolbarWidth < PDF_TOOLBAR_COMPACT_WIDTH) {
          Blank()
            .layoutWeight(1)
        }

        Row({ space: this.readerToolbarWidth < PDF_TOOLBAR_COMPACT_WIDTH ? 2 : 6 }) {
          if (this.readerToolbarWidth >= PDF_TOOLBAR_HIDE_ZOOM_WIDTH) {
            this.iconActionButton($r('app.media.reader_undo'), $r('app.string.pdf_undo'), false, 'undo',
              (): void => {
                this.runViewerScript('window.undoAnnotation()')
              })
            this.iconActionButton($r('app.media.reader_redo'), $r('app.string.pdf_redo'), false, 'redo',
              (): void => {
                this.runViewerScript('window.redoAnnotation()')
              })
          }
          if (this.pdfSearchActive) {
            Row({ space: 4 }) {
              TextInput({ placeholder: $r('app.string.ph_pdf_search'), text: this.pdfSearchQuery, controller: this.pdfSearchInputController })
                .id('pdfSearchInput')
                .fontSize(11)
                .width(120)
                .height(28)
                .padding({ left: 6, right: 6, top: 2, bottom: 2 })
                .backgroundColor(this.componentBackground)
                .border({ width: 1, color: this.dividerColor })
                .borderRadius(5)
                .onChange((value: string) => {
                  this.pdfSearchQuery = value
                  if (this.pdfSearchTimerId !== -1) {
                    clearTimeout(this.pdfSearchTimerId)
                  }
                  this.pdfSearchTimerId = setTimeout(() => {
                    this.performPdfSearch(value)
                  }, 300)
                })
                .onSubmit(() => {
                  if (this.pdfSearchTimerId !== -1) {
                    clearTimeout(this.pdfSearchTimerId)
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
                  .fontSize(11)
                  .fontColor(this.fontSecondary)
                  .width(40)
                  .textAlign(TextAlign.Center)
                SymbolGlyph($r('sys.symbol.chevron_up'))
                  .fontSize(12)
                  .fontColor([this.fontSecondary])
                  .padding(4)
                  .borderRadius(4)
                  .onClick(() => { this.findPrev() })
                SymbolGlyph($r('sys.symbol.chevron_down'))
                  .fontSize(12)
                  .fontColor([this.fontSecondary])
                  .padding(4)
                  .borderRadius(4)
                  .onClick(() => { this.findNext() })
              }
              SymbolGlyph($r('sys.symbol.xmark'))
                .fontSize(12)
                .fontColor([this.fontSecondary])
                .padding(4)
                .borderRadius(4)
                .onClick(() => {
                  this.pdfSearchActive = false
                  this.clearPdfSearch()
                })
            }
          }
          SymbolGlyph($r('sys.symbol.magnifyingglass'))
            .fontSize(15)
            .fontColor([this.pdfSearchActive ? this.brandPrimary : this.fontPrimary])
            .padding(5)
            .borderRadius(12)
            .onClick(() => {
              if (this.pdfSearchActive) {
                this.pdfSearchInputController.caretPosition(0)
                } else {
                  this.pdfSearchActive = true
                  if (this.searchFocusTimerId !== -1) {
                    clearTimeout(this.searchFocusTimerId)
                  }
                  this.searchFocusTimerId = setTimeout(() => {
                    this.searchFocusTimerId = -1
                    this.pdfSearchInputController.caretPosition(0)
                  }, 100)
                }
              })
          this.viewModeIconButton(
            $r('app.media.reader_single_page'), $r('app.string.pdf_single_scroll'),
            'continuous', 'single_page')
          this.viewModeIconButton(
            $r('app.media.reader_dual_page'), $r('app.string.pdf_dual_scroll'),
            'spread', 'dual_page')
        }
        .layoutWeight(this.readerToolbarWidth < PDF_TOOLBAR_COMPACT_WIDTH ? 0 : 1)
        .justifyContent(FlexAlign.End)
        .alignItems(VerticalAlign.Center)
      }
      .width('100%')
      .height(46)
      .padding({ left: 12, right: 12 })
      .alignItems(VerticalAlign.Center)
      .backgroundColor(this.componentBackground)
      .onAreaChange((_oldArea: Area, newArea: Area) => {
        if (typeof newArea.width === 'number' && this.readerToolbarWidth !== newArea.width) {
          this.readerToolbarWidth = newArea.width
        }
      })

      if (this.isLoading) {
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
            .javaScriptAccess(true)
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
            .width('100%')
            .height('100%')
            // Drag end-point capture (US2 change 5, SC-012): record the last
            // pointer lift in component-local coordinates (= reader-area
            // Stack coordinates). The panel is a separate Stack layer above
            // and an independent hit target, so clicks inside the panel never
            // reach these handlers and never pollute the end-point record.
            // Change 8 hardening (FR-019a, SC-015): a lift reporting the
            // component origin (0,0) — e.g. a cold-start synthetic touch
            // converted from the mouse — or negative local coordinates is
            // rejected before the write: no trEndX/trEndY write, no
            // trEndValid raise, and any previously captured valid end point
            // is kept untouched. Edge lifts like (0, positive) or
            // (positive, 0) are still accepted (only an exact zero pair is
            // synthetic). Rejection never blocks event propagation.
            .onMouse((event: MouseEvent) => {
              if (event.action === MouseAction.Release && event.button === MouseButton.Left) {
                if (event.x < 0 || event.y < 0 || (event.x === 0 && event.y === 0)) {
                  hilog.warn(DOMAIN, TAG, `[inst${this.instanceId}] tr-end reject src=mouse-release x=${event.x} y=${event.y} keep=${this.trEndValid ? 'kept-previous' : 'stay-invalid'}`)
                } else {
                  this.trEndX = event.x
                  this.trEndY = event.y
                  this.trEndValid = true
                  hilog.info(DOMAIN, TAG, `[inst${this.instanceId}] tr-end accept src=mouse-release x=${event.x} y=${event.y}`)
                }
              }
            })
            .onTouch((e: TouchEvent) => {
              if (e.type === TouchType.Up) {
                // changedTouches always carries the lifted point on Up;
                // some builds also mirror it in touches — probe both so a
                // touch drag selection never misses its lift position.
                if (e.changedTouches.length > 0) {
                  const x: number = e.changedTouches[0].x
                  const y: number = e.changedTouches[0].y
                  if (x < 0 || y < 0 || (x === 0 && y === 0)) {
                    hilog.warn(DOMAIN, TAG, `[inst${this.instanceId}] tr-end reject src=touch-changed x=${x} y=${y} keep=${this.trEndValid ? 'kept-previous' : 'stay-invalid'}`)
                  } else {
                    this.trEndX = x
                    this.trEndY = y
                    this.trEndValid = true
                    hilog.info(DOMAIN, TAG, `[inst${this.instanceId}] tr-end accept src=touch-changed x=${x} y=${y}`)
                  }
                } else if (e.touches.length > 0) {
                  const x: number = e.touches[0].x
                  const y: number = e.touches[0].y
                  if (x < 0 || y < 0 || (x === 0 && y === 0)) {
                    hilog.warn(DOMAIN, TAG, `[inst${this.instanceId}] tr-end reject src=touch-fallback x=${x} y=${y} keep=${this.trEndValid ? 'kept-previous' : 'stay-invalid'}`)
                  } else {
                    this.trEndX = x
                    this.trEndY = y
                    this.trEndValid = true
                    hilog.info(DOMAIN, TAG, `[inst${this.instanceId}] tr-end accept src=touch-fallback x=${x} y=${y}`)
                  }
                }
              }
            })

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

          // Right-side floating translation panel: top layer, does not
          // participate in the PDF layout flow (no width shrink).
          if (this.trPanelOpen) {
            this.translatePanelBuilder()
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
          // Reader-area resize (change 5, SC-012): keep an open panel fully
          // inside the new bounds — X against the new width, Y against the
          // new height with the last known panel height.
          if (this.trPanelOpen) {
            this.clampTranslatePanelToArea()
          }
        })
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor(this.componentBackground)
  }
}
