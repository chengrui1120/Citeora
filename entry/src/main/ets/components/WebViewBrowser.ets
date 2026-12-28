import { FoldInsets, LayoutMetrics } from '../utils/LayoutMetrics'
import { webview } from '@kit.ArkWeb'
import { PdfFetchBridge } from '../services/PdfFetchBridge'
import { BrowserPdfRequest, BrowserTabManager } from '../services/BrowserTabManager'
import { PdfExtractor } from '../services/PdfExtractor'
import { PdfUrlExtractor } from '../services/PdfUrlExtractor'
import { StorageService } from '../services/StorageService'
import { PdfValidator } from '../services/PdfValidator'
import { BrowserImportRequest, SmartImportService } from '../services/SmartImportService'
import { CnkiService, CnkiParams } from '../services/CnkiService'
import { LiteratureItem } from '../model/LiteratureItem'
import { Attachment } from '../model/Attachment'
import { hilog } from '@kit.PerformanceAnalysisKit'
import common from '@ohos.app.ability.common'
import { fileIo as fs } from '@kit.CoreFileKit'
import { pasteboard } from '@kit.BasicServicesKit'
import { display } from '@kit.ArkUI'
import { TranslateResultDialog } from './TranslateResultDialog'
import { TranslateManager } from '../services/translate/TranslateManager'
import { BrowserPageTranslator } from '../services/translate/BrowserPageTranslator'

const DOMAIN: number = 0xA000

/**
 * CNKI injects a "知网研学 Mate" AI-assistant promo panel on its pages. In a
 * fresh WebView it auto-opens on every load and hijacks article navigation
 * (articles render inside the panel), which breaks the import extractors.
 * This script hides that widget on CNKI domains only.
 */
const CNKI_HIDE_WIDGET_SCRIPT: string = "(function(){" +
  "if(location.hostname.indexOf('cnki')<0)return;" +
  "function hideMates(){" +
  "var els=document.querySelectorAll('iframe,div,section,aside');" +
  "for(var i=0;i<els.length;i++){" +
  "var el=els[i];" +
  "var sig=(el.id||'')+' '+(typeof el.className==='string'?el.className:'')+' '+(el.getAttribute?el.getAttribute('src')||'':'');" +
  "if(/mate/i.test(sig))el.style.display='none';" +
  "}" +
  "}" +
  "hideMates();setTimeout(hideMates,800);setTimeout(hideMates,2500);setInterval(hideMates,4000);" +
  "})()"

const TAG: string = 'WebViewBrowser'


/**
 * Re-enable text selection and copy on sites that actively block it (CNKI,
 * Wanfang and many Chinese academic portals set `user-select:none`, assign
 * `document.oncontextmenu/oncopy = false` and swallow copy/key events).
 * Runs on every page: harmless where nothing blocks, and capture-phase
 * listeners run BEFORE the site's own document-level handlers so their
 * preventDefault() never executes. Ctrl+C/X/A and right-click menus work.
 */
const SELECTION_UNLOCK_SCRIPT: string = "(function(){" +
  "try{" +
  "var s=document.createElement('style');" +
  "s.textContent='*,*::before,*::after{-webkit-user-select:text !important;user-select:text !important;-webkit-touch-callout:default !important;}';" +
  "(document.head||document.documentElement).appendChild(s);" +
  "var d=document,b=d.body;" +
  "d.oncontextmenu=null;b&&(b.oncontextmenu=null);" +
  "d.onselectstart=null;b&&(b.onselectstart=null);" +
  "d.oncopy=null;d.oncut=null;d.ondragstart=null;" +
  "var stop=function(e){e.stopPropagation();};" +
  "d.addEventListener('contextmenu',stop,true);" +
  "d.addEventListener('selectstart',stop,true);" +
  "d.addEventListener('copy',stop,true);" +
  "d.addEventListener('cut',stop,true);" +
  "d.addEventListener('dragstart',stop,true);" +
  "d.addEventListener('keydown',function(e){" +
  "var k=(e.key||'').toLowerCase();" +
  "if((e.ctrlKey||e.metaKey)&&(k==='c'||k==='a'||k==='x')){e.stopPropagation();}" +
  "},true);" +
  "}catch(err){}" +
  '})()'

const PDF_REPAIR_MAX_BYTES: number = 16 * 1024 * 1024
const HTML_INSPECTION_MAX_BYTES: number = 64 * 1024

@Component
export struct WebViewBrowser {
  @StorageProp('layoutMetrics') ui: LayoutMetrics = new LayoutMetrics()
  @StorageLink('themeFontPrimary') fontPrimary: string = ''
  @StorageLink('themeFontDisabled') fontDisabled: string = ''
  @StorageLink('themeInputBackground') inputBackground: string = ''
  @StorageLink('themeFontOnBrand') fontOnBrand: string = ''
  @StorageLink('themeBrandPrimary') brandPrimary: string = ''
  @StorageLink('themeCardBackground') cardBackground: string = ''
  @StorageLink('themeDividerColor') dividerColor: string = ''
  @StorageLink('themeFontSecondary') fontSecondary: string = ''
  @StorageLink('themeComponentBackground') componentBackground: string = ''
  @Prop @Watch('onInitialUrlChanged') initialUrl: string = ''
  @Prop @Watch('onFetchPdfTriggered') fetchPdfTrigger: number = 0
  /** Active-tab guard: false → the three global trigger responses return early.
   * Keeps the default true so existing single-instance callers are unaffected. */
  @Prop @Watch('closeBrowserContextMenu') isActive: boolean = true
  private fetchPdfUrl: string = ''
  @State currentUrl: string = ''
  @State canGoBack: boolean = false
  @State canGoForward: boolean = false
  @State isLoading: boolean = false
  @State pageTitle: string = ''
  @State isFetchingPdf: boolean = false
  @State pageLoadError: boolean = false
  @State browserViewportWidth: number = 900

  private pdfFetchBridge: PdfFetchBridge | null = null
  private webController: webview.WebviewController = new webview.WebviewController()
  private pdfFetchCompletionHandled: boolean = false
  private downloadArticleId: number = 0
  private downloadHexId: string = ''
  /** A page-initiated PDF download triggers automatic import on completion. */
  private downloadOwner: BrowserImportRequest | null = null
  private manualImport: BrowserImportRequest | null = null
  private backgroundImports: BrowserImportRequest[] = []
  private controllerAttached: boolean = false
  // WebMessagePort for PDF extraction — replaces javaScriptProxy
  private messagePorts: webview.WebMessagePort[] = []
  private h5PortReady: boolean = false
  private messagePortSetup: Promise<void> | null = null
  private messagePortGeneration: number = 0
  private lifecycleGeneration: number = 0
  private disposed: boolean = false
  private navigateBackTimerId: number = -1
  private pdfNavigationTimer: number = -1
  private activeDownloadItem: webview.WebDownloadItem | null = null
  private incomingDownloadPath: string = ''
  // WebDownloadDelegate — Zotero-style: navigate WebView to PDF URL and intercept
  // the download response. This is the primary method for CF-protected sites
  // where JS fetch() fails because CF doesn't recognize it as a real browser
  // navigation. By using startDownload(), the WebView's full browser context
  // (cookies, UA, fingerprint) is used, which passes CF verification.
  private downloadDelegate: webview.WebDownloadDelegate = new webview.WebDownloadDelegate()
  private downloadDelegateRegistered: boolean = false
  // Flag: when loadUrl fallback navigates to a PDF URL, prevent
  // prepareWebsiteImport from firing on the PDF page (which would
  // open a second SmartImportDialog).
  private isPdfFetchNavigating: boolean = false
  // Flag: when startDownload() returns HTML, we retry via JS fetch (extractPdfViaMessagePort).
  // Prevents infinite retry loop if JS fetch also returns HTML.
  private htmlFallbackAttempted: boolean = false
  // Two-phase download: Phase 1 = loadUrl to follow 302, Phase 2 = startDownload on final URL
  private isAwaitingPdfRedirect: boolean = false
  // URL of the article page before PDF download — used to navigate back after download
  private urlBeforePdfFetch: string = ''
  // Cloudflare popup window controller for onWindowNew
  private cfPopupController: CustomDialogController | null = null
  // Chrome Android UA — verified by LinysBrowser_NEXT Issue #70 to pass CF Turnstile
  // ArkWeb's default UA contains "ArkWeb/<version>" which is NOT in CF's browser whitelist
  // → CF challenge script treats it as "unknown browser" → infinite verification loop.
  // Switching to Chrome Android UA makes CF recognize it as a known browser → passes.
  private readonly CF_COMPAT_UA: string =
    // Desktop UA: publisher sites (CNKI in particular) redirect mobile UAs to
    // their mobile portals, where the import extractors (citation_* metas,
    // download.aspx links) do not match. Desktop Chrome UA passes Cloudflare
    // just as well as the previous Android one did.
    'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 ' +
    '(KHTML, like Gecko) Chrome/130.0.0.0 Safari/537.36'

  onImportClicked: ((request: BrowserImportRequest) => Promise<number>) | null = null
  onUrlChanged: ((url: string) => void) | null = null
  onPdfFetchComplete: ((filePath: string, hexId: string, articleId: number, request: BrowserImportRequest | null) => void) | null = null
  onPdfFetchError: ((message: string) => void) | null = null
  /** Browser tab this instance renders — ownership/logging aid for multi-tab mode. */
  browserTabId: string = ''
  /** Fires when the loaded page's document.title changes (same source as the
   * address-bar sync: onPageEnd). */
  onTitleChanged: ((title: string) => void) | null = null

  // === Browser content right-click translation (browser-translate) ===
  /** Global translate switch — same AppStorage key as ArticleDetail. */
  @StorageLink('translateEnabled') translateEnabled: boolean = false
  /** Inline floating context-menu state (instance-local — one menu per tab,
   * multi-tab isolation by design, plan.md Decision 8). */
  @State ctxMenuVisible: boolean = false
  @State ctxMenuX: number = 0
  @State ctxMenuY: number = 0
  @State webAreaWidth: number = 0
  @State webAreaHeight: number = 0
  private menuWidth: number = 220
  private menuHeight: number = 172
  private anchorX: number = 0
  private anchorY: number = 0
  private menuRequest: number = 0
  private ctxSelectionText: string = ''
  /** Selection text captured for the translation result dialog (set before open()). */
  private translateRawText: string = ''
  private translateHeadingText: string = ''
  /** Per-instance dialog controller — every tab owns an independent dialog. */
  private translateResultController: CustomDialogController = new CustomDialogController({
    builder: TranslateResultDialog({
      getRawText: (): string => this.translateRawText,
      getHeadingText: (): string => this.translateHeadingText
    }),
    alignment: DialogAlignment.Center,
    customStyle: true,
    autoCancel: true
  })
  /** Whole-page translation phase: 'none' | 'collecting' | 'translating' |
   * 'translated' — drives the menu item text and toasts. */
  @State pageTranslationState: string = 'none'
  /** Navigation generation guard (mirrors the lifecycleGeneration pattern,
   * plan.md Decision 7): bumped in onPageBegin so in-flight page-translation
   * loops abort instead of bleeding into the next document. */
  private translateGeneration: number = 0
  /** Session counter that suppresses stale beginTranslation completions
   * (superseded by a restore or a navigation). */
  private pageTranslateSession: number = 0
  /** Whole-page translation orchestrator (collect → translate → apply),
   * bound to this instance's Web controller — one per tab. */
  private pageTranslator: BrowserPageTranslator = new BrowserPageTranslator(this.webController)

  private handleBack = (): boolean => {
    if (!this.isActive || this.disposed) return false
    if (this.ctxMenuVisible) {
      this.closeBrowserContextMenu()
      return true
    }
    try {
      if (!this.webController.accessBackward()) return false
      this.cancelPdfNavigation()
      this.webController.backward()
      return true
    } catch (_) {
      return false
    }
  }

  aboutToAppear(): void {
    this.disposed = false
    BrowserTabManager.attachBack(this.browserTabId, this.handleBack)
    this.lifecycleGeneration++
    this.pdfFetchCompletionHandled = false
    if (this.initialUrl.length > 0) {
      this.currentUrl = this.initialUrl
    }
    // === Critical: Cookie configuration MUST be set BEFORE Web component loads ===
    // Cloudflare verification scripts (challenges.cloudflare.com) are cross-origin,
    // requiring third-party Cookie support. Setting these in aboutToAppear ensures
    // they are active before any page loads, including CF challenge pages.
    try {
      webview.WebCookieManager.putAcceptCookieEnabled(true)
      webview.WebCookieManager.putAcceptThirdPartyCookieEnabled(true)
      hilog.info(DOMAIN, TAG, 'aboutToAppear: cookies + third-party cookies enabled')
    } catch (e) {
      hilog.error(DOMAIN, TAG, `aboutToAppear Cookie setup failed: ${(e as Error).message}`)
    }
    // === Set up WebDownloadDelegate for Zotero-style PDF download ===
    // When startDownload() is called, the WebView navigates to the PDF URL using
    // the full browser context (cookies, UA, CF clearance). The delegate intercepts
    // the PDF response and saves it to the specified path.
    this.setupDownloadDelegate()
    // Bind the whole-page translator to this instance's navigation generation.
    this.pageTranslator.attachGeneration(this.translateGeneration)
  }

  aboutToDisappear(): void {
    this.disposed = true
    BrowserTabManager.detachBack(this.browserTabId, this.handleBack)
    BrowserTabManager.releasePage(this.browserTabId)
    this.clearPdfNavigationTimer()
    this.lifecycleGeneration++
    this.messagePortGeneration++
    this.messagePortSetup = null
    if (this.navigateBackTimerId !== -1) {
      clearTimeout(this.navigateBackTimerId)
      this.navigateBackTimerId = -1
    }
    this.closeMessagePorts()
    this.pdfFetchBridge?.reset()
    this.pdfFetchBridge = null
    if (this.activeDownloadItem !== null) {
      const active = this.activeDownloadItem
      this.activeDownloadItem = null
      try {
        active.cancel()
      } catch (_e) {
      }
      this.discardPartialDownload()
    }
    if (this.cfPopupController !== null) {
      this.cfPopupController.close()
      this.cfPopupController = null
    }
    try {
      this.webController.stop()
    } catch (_e) {
    }
    this.controllerAttached = false
    this.downloadDelegateRegistered = false
    this.h5PortReady = false
    this.isAwaitingPdfRedirect = false
    this.isPdfFetchNavigating = false
    if (this.isFetchingPdf && this.downloadArticleId > 0) {
      AppStorage.setOrCreate<string>('browserPdfStatus', this.downloadArticleId.toString() + ':')
    }
    this.downloadOwner?.finishDownload(false)
    this.downloadOwner = null
    this.isFetchingPdf = false
    // Browser context-menu teardown (browser-translate): drop the inline
    // floating menu and the per-instance translation dialog. Bumping the
    // generation also aborts any in-flight whole-page translation loop
    // (tab closed/evicted — the Web controller is going away).
    this.pageTranslateSession++
    this.translateGeneration++
    this.pageTranslator.attachGeneration(this.translateGeneration)
    this.ctxMenuVisible = false
    try {
      this.translateResultController.close()
    } catch (_e) {
    }
  }

  private onInitialUrlChanged(): void {
    if (this.initialUrl.length === 0) {
      return
    }
    const targetUrl: string = this.normalizeNavigableUrl(this.initialUrl)
    if (targetUrl.length === 0) {
      this.pageLoadError = true
      return
    }
    this.currentUrl = targetUrl
    this.canGoBack = false
    this.canGoForward = false
    this.isLoading = true
    this.pageLoadError = false
    this.h5PortReady = false
    if (!this.controllerAttached) {
      return
    }
    try {
      this.webController.loadUrl(targetUrl)
      hilog.info(DOMAIN, TAG, `onInitialUrlChanged: loading ${targetUrl}`)
    } catch (e) {
      hilog.error(DOMAIN, TAG, `onInitialUrlChanged loadUrl failed: ${(e as Error).message}`)
    }
  }

  // Only this tab's bridge and download delegate can finish its download.
  private completePdfFetch(filePath: string, hexId: string,
    validatedPath: string = '', validatedStat: fs.Stat | null = null): void {
    if (this.disposed || this.pdfFetchCompletionHandled ||
      (this.downloadHexId.length > 0 && hexId !== this.downloadHexId)) {
      return
    }
    const source: number = this.downloadArticleId
    this.clearPdfNavigationTimer()
    this.incomingDownloadPath = ''
    this.isPdfFetchNavigating = false
    this.downloadArticleId = 0
    this.downloadHexId = ''
    this.pdfFetchCompletionHandled = true
    this.isFetchingPdf = false
    this.isAwaitingPdfRedirect = false
    // Navigate back to the article page after PDF download
    this.navigateBackAfterPdfFetch()
    const owner: BrowserImportRequest | null = this.downloadOwner ?? (validatedStat ? new BrowserImportRequest() : null)
    if (owner) {
      const context: common.UIAbilityContext | undefined = AppStorage.get<common.UIAbilityContext>('abilityContext')
      if (context) {
        owner.stagedAttachment = SmartImportService.captureBrowserDownload(
          filePath, hexId, context, validatedPath, validatedStat)
      }
    }
    owner?.finishDownload(true)
    this.downloadOwner = null
    if (this.onPdfFetchComplete !== null) {
      this.onPdfFetchComplete(filePath, hexId, source, owner)
    }
  }

  private failPdfFetch(message: string): void {
    if (this.disposed || this.pdfFetchCompletionHandled) {
      return
    }
    this.clearPdfNavigationTimer()
    this.discardPartialDownload()
    this.isPdfFetchNavigating = false
    if (this.downloadArticleId > 0) {
      AppStorage.setOrCreate<string>('browserPdfStatus', this.downloadArticleId.toString() + ':')
    }
    this.downloadArticleId = 0
    this.downloadHexId = ''
    this.pdfFetchCompletionHandled = true
    this.isFetchingPdf = false
    this.isAwaitingPdfRedirect = false
    // Navigate back to the article page after PDF download failure
    this.navigateBackAfterPdfFetch()
    this.downloadOwner?.finishDownload(false)
    this.downloadOwner = null
    if (this.onPdfFetchError !== null) {
      this.onPdfFetchError(message)
    }
  }

  private clearPdfNavigationTimer(): void {
    if (this.pdfNavigationTimer !== -1) clearTimeout(this.pdfNavigationTimer)
    this.pdfNavigationTimer = -1
  }

  private discardPartialDownload(): void {
    const path = this.incomingDownloadPath
    this.incomingDownloadPath = ''
    if (!path || !/^[0-9a-f]{8}$/i.test(this.downloadHexId)) return
    const relativePath = 'Storage/' + this.downloadHexId + '/original.pdf'
    const context = AppStorage.get<common.UIAbilityContext>('abilityContext')
    try {
      // A storage switch must never turn cleanup into a delete in a new library.
      if (context && StorageService.resolveIncomingFilePath(relativePath, context, true, true) === path) {
        StorageService.discardIncomingFile(relativePath, context)
      }
    } catch (_) {
      hilog.warn(DOMAIN, TAG, 'Unable to verify the interrupted download path')
    }
  }

  private watchDirectDownload(owner: BrowserImportRequest): void {
    this.clearPdfNavigationTimer()
    this.pdfNavigationTimer = setTimeout((): void => {
      if (this.downloadOwner !== owner || !this.activeDownloadItem || this.disposed) return
      const active = this.activeDownloadItem
      this.activeDownloadItem = null
      owner.timedOut = true
      try { active.cancel() } catch (_) {}
      this.failPdfFetch('Browser PDF download timed out')
    }, 90000)
  }

  // A delegate writing a file or a bridge already publishing a validated
  // PDF keeps its owner across redirects and user navigation.
  private cancelPdfNavigation(): void {
    if (!this.isFetchingPdf || this.activeDownloadItem !== null) return
    if (this.pdfFetchBridge) {
      if (this.pdfFetchBridge.status === 'complete') return
      this.pdfFetchBridge.reset()
      this.pdfFetchBridge = null
    } else if (this.pdfNavigationTimer === -1) return
    this.urlBeforePdfFetch = ''
    this.failPdfFetch('PDF navigation interrupted')
  }

  private async fetchPdfViaBridge(url: string, context: common.UIAbilityContext): Promise<void> {
    this.clearPdfNavigationTimer()
    const hexId: string = this.downloadHexId
    const bridge: PdfFetchBridge = new PdfFetchBridge()
    this.pdfFetchBridge = bridge
    let path: string = ''
    try {
      if (!this.h5PortReady && this.messagePortSetup) {
        const generation: number = this.messagePortGeneration
        let timer: number = -1
        const deadline: Promise<void> = new Promise<void>((resolve: () => void): void => {
          timer = setTimeout(resolve, 2000)
        })
        await Promise.race([this.messagePortSetup, deadline])
        clearTimeout(timer)
        if (this.disposed || this.pdfFetchBridge !== bridge) return
        if (generation !== this.messagePortGeneration) throw new Error('PDF document changed')
      }
      // An unavailable port or JS injection error resolves to an empty path
      // without a transfer callback. Keep the extractor's own callbacks intact.
      path = await PdfExtractor.extractPdfViaMessagePort(
        this.webController, bridge, url, context, hexId, 0, this.h5PortReady)
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'PDF extraction failed: ' + (e as Error).message)
    }
    if (this.disposed || this.pdfFetchBridge !== bridge) return
    this.pdfFetchBridge = null
    bridge.reset()
    if (path) this.completePdfFetch(path, hexId)
    else this.failPdfFetch('WebView PDF extraction failed')
  }

  /** Navigate back to the article page after PDF fetch completes or fails. */
  private navigateBackAfterPdfFetch(): void {
    if (this.urlBeforePdfFetch.length > 0) {
      const backUrl: string = this.urlBeforePdfFetch
      this.urlBeforePdfFetch = ''
      if (this.navigateBackTimerId !== -1) {
        clearTimeout(this.navigateBackTimerId)
      }
      const generation: number = this.lifecycleGeneration
      // Use setTimeout to avoid calling loadUrl during state transition
      this.navigateBackTimerId = setTimeout((): void => {
        this.navigateBackTimerId = -1
        if (this.disposed || generation !== this.lifecycleGeneration) {
          return
        }
        try {
          this.webController.loadUrl(backUrl)
          hilog.info(DOMAIN, TAG, `navigateBackAfterPdfFetch: returned to ${backUrl}`)
        } catch (e) {
          hilog.warn(DOMAIN, TAG, `navigateBackAfterPdfFetch: loadUrl failed: ${(e as Error).message}`)
          // Fallback: try backward()
          try {
            this.webController.backward()
          } catch (_e) {
            hilog.warn(DOMAIN, TAG, 'navigateBackAfterPdfFetch: backward() fallback failed')
          }
        }
      }, 100)
    }
  }

  /** NCPSSD: clicking the in-page 全文下载 button runs the site's own
   * attachmentDownload → blob download flow, which our delegate intercepts. */
  private onNcpssdDownloadTrigger(articleId: number, expectedDoi?: string): void {
    BrowserTabManager.setDownloadSource(this.browserTabId, articleId, expectedDoi)
    hilog.info(DOMAIN, TAG, 'onNcpssdDownloadTrigger: clicking in-page download button')
    const triggerJs: string = '(function(){' +
      'var btns=document.querySelectorAll("a,button,div,span");' +
      'for(var i=0;i<btns.length;i++){' +
      'var tx=(btns[i].textContent||"").replace(/\\s+/g,"");' +
      'if(tx==="全文下载"||tx==="原文下载"||tx==="PDF下载"||tx==="免费下载"){' +
      'btns[i].click();return "clicked:"+tx;}}' +
      'return "nobutton";})()'
    this.webController.runJavaScript(triggerJs).then((r: string): void => {
      if (r.indexOf('clicked:') < 0) BrowserTabManager.clearDownloadSource(this.browserTabId, articleId)
      hilog.info(DOMAIN, TAG, 'onNcpssdDownloadTrigger: result=' + r.substring(0, 40))
    }).catch((e: Error): void => {
      BrowserTabManager.clearDownloadSource(this.browserTabId, articleId)
      hilog.warn(DOMAIN, TAG, 'onNcpssdDownloadTrigger failed: ' + e.message)
    })
  }

  private showToastMessage(message: ResourceStr): void {
    try {
      this.getUIContext().getPromptAction().showToast({ message: message })
    } catch (_e) {
    }
  }

  private displayedDocument(): string {
    try {
      const address = this.webController.getUrl()
      if (address && /^https?:\/\//i.test(address)) return address
    } catch (_) {
      // The controller may be between the navigation and history callbacks.
    }
    return ''
  }

  // A late empty frame completion is not a top-level navigation. A real
  // navigation invalidates the previous generation in onPageBegin and we
  // still verify the controller's live address before writing.
  private placeholderEvent(url: string): boolean {
    return (!url || /^about:(blank|srcdoc)(?:[?#].*)?$/i.test(url)) &&
      /^https?:\/\//i.test(this.currentUrl)
  }

  private confirmImportAddress(request: BrowserImportRequest): boolean {
    if (request.pageChanged) return false
    const address = typeof this.webController.getUrl === 'function' ? this.displayedDocument() : this.currentUrl
    request.pageUnavailable = !address || !/^https?:\/\//i.test(request.url)
    if (request.pageUnavailable) return false
    if (!BrowserTabManager.sameDocument(address, request.url)) {
      request.pageChanged = true
      return false
    }
    return true
  }

  async prepareWebsiteImport(download: BrowserImportRequest | null = null,
    retryId: number = 0, retryDoi?: string): Promise<number> {
    const pageDownload: boolean = download !== null
    const request: BrowserImportRequest = download ?? new BrowserImportRequest()
    const submit = this.onImportClicked
    if (submit === null) return 0
    request.url = this.currentUrl
    request.pageTitle = this.pageTitle
    request.tabId = this.browserTabId
    request.pageDownload = pageDownload
    const generation: number = this.translateGeneration
    const controller = this.webController
    // Skip if we navigated to a PDF URL for fetch purposes — the PDF page
    // is not an article page and should not trigger a second import dialog.
    if (this.isPdfFetchNavigating || this.isAwaitingPdfRedirect) {
      hilog.info(DOMAIN, TAG, 'prepareWebsiteImport: skipping — PDF fetch navigation in progress')
      this.isPdfFetchNavigating = false
      return 0
    }
    // The browser can finish writing bytes before metadata lookup or
    // attachment publication completes. Keep both owners until they settle.
    this.backgroundImports = (this.backgroundImports ?? []).filter((job: BrowserImportRequest): boolean =>
      job.publishing || job.attaching)
    if (pageDownload) {
      // The download delegate owns this operation even if its tab disappears.
      this.backgroundImports.push(request)
      request.publishing = true
      const capturedVersion = BrowserTabManager.pageVersion(request.tabId)
      request.retryPage = (articleId: number): boolean => {
        if (this.disposed || !this.isActive || !BrowserTabManager.sameDocument(this.currentUrl, request.url) ||
          generation !== this.translateGeneration || request.tabId !== this.browserTabId ||
          this.webController !== controller || capturedVersion !== BrowserTabManager.pageVersion(request.tabId) ||
          !this.confirmImportAddress(request)) return false
        if (this.isFetchingPdf) {
          this.showToastMessage($r('app.string.msg_pdf_upload_busy'))
          return true
        }
        this.prepareWebsiteImport(null, articleId, request.expectedDoi)
        return true
      }
      try {
        if (!await this.captureWebsitePage(request, generation, 0)) return 0
        return await submit(request)
      } finally {
        request.publishing = false
      }
    }
    if (this.disposed || !this.isActive) return 0
    // At the click, the controller may already show the article while the
    // address bar still holds a placeholder or a previous history entry.
    const displayed = this.displayedDocument()
    if (retryId > 0 && typeof controller.getUrl === 'function' &&
      (!displayed || !BrowserTabManager.sameDocument(displayed, request.url))) return 0
    if (displayed && !BrowserTabManager.sameDocument(displayed, request.url)) {
      request.url = displayed
      this.currentUrl = displayed
      BrowserTabManager.pageChanged(request.tabId, displayed)
      if (this.onUrlChanged) this.onUrlChanged(displayed)
    }
    if (!request.url) return 0
    const version = BrowserTabManager.pageVersion(request.tabId)
    const active = this.manualImport
    if ((active && (active.live() || (active.publishing && BrowserTabManager.sameDocument(active.url, request.url)))) ||
      this.backgroundImports.some((job: BrowserImportRequest): boolean =>
        job.tabId === request.tabId && BrowserTabManager.sameDocument(job.url, request.url))) {
      this.showToastMessage($r('app.string.msg_pdf_upload_busy'))
      return 0
    }
    if (retryId > 0) {
      request.sourceId = retryId
      request.expectedDoi = retryDoi
    } else if (active && active.closed && !active.committed && active.sourceId > 0 &&
      BrowserTabManager.sameDocument(active.url, request.url) && active.currentPage?.()) {
      // The previous dialog claimed this tab's library target, then was
      // cancelled before its first write. Never hand it to another page.
      request.sourceId = active.sourceId
      request.expectedDoi = active.expectedDoi
    }
    this.manualImport = request
    request.currentPage = (): boolean => {
      if (this.disposed || !this.isActive || generation !== this.translateGeneration ||
        this.webController !== controller || this.browserTabId !== request.tabId ||
        version !== BrowserTabManager.pageVersion(request.tabId) ||
        !BrowserTabManager.sameDocument(this.currentUrl, request.url)) return false
      return !request.pageChanged && (!request.ready || this.confirmImportAddress(request))
    }
    request.prepare = (attempt: number): Promise<boolean> => this.captureWebsitePage(request, generation, attempt)
    const capture: Promise<boolean> = request.beginPreparation()
    try {
      // Index opens the dialog synchronously. ArkWeb starts on the next turn.
      const result: number = await submit(request)
      await capture
      return result
    } catch (_) {
      request.closed = true
      return 0
    }
  }

  // The publication site requires its own session. Start an asynchronous
  // request in the page and poll only this request's short-lived result.
  private async captureCnki(request: BrowserImportRequest, attempt: number): Promise<LiteratureItem | null> {
    const key: string = '__citeoraRef' + Date.now().toString() + '_' + attempt.toString()
    const script: string = "(function(){" +
      "var fn='',db='',dbn='';" +
      "var links=document.querySelectorAll('a[href*=\"download.aspx\"]');" +
      "for(var i=0;i<links.length;i++){" +
      "var href=links[i].getAttribute('href')||'';" +
      "var q=href.substring(href.indexOf('?')+1);var ps=q.split('&');" +
      "for(var j=0;j<ps.length;j++){var e=ps[j].indexOf('=');if(e>0){" +
      "var k=ps[j].substring(0,e).toLowerCase();var v=ps[j].substring(e+1);" +
      "if(k==='dbcode')db=v;else if(k==='filename')fn=v;else if(k==='dbname')dbn=v;}}" +
      "if(fn)break;}" +
      "if(!fn){var m=location.search.match(/filename=([^&]+)/);if(m)fn=m[1];" +
      "var m2=location.search.match(/dbcode=([^&]+)/);if(m2)db=m2[1];}" +
      "if(!fn)return 'none';" +
      "var key='" + key + "',start=location.href,x=new XMLHttpRequest();" +
      "x.open('POST','https://kns.cnki.net/kcms8s/Export/ExportArticle',true);" +
      "x.timeout=2800;x.setRequestHeader('Content-Type','application/x-www-form-urlencoded');" +
      "x.onloadend=function(){window[key]=x.status===200&&start===location.href?" +
      "encodeURIComponent(JSON.stringify({fn:fn,db:db,refworks:x.responseText.substring(0,20000)})):'none';" +
      "setTimeout(function(){delete window[key]},5000)};" +
      "x.send('filename='+encodeURIComponent(fn)+'&dbcode='+encodeURIComponent(db)+" +
      "'&dbname='+encodeURIComponent(dbn||db)+'&format=Refworks');return 'started';})()"
    let state: string = ''
    try {
      state = await BrowserImportRequest.bounded<string>(this.webController.runJavaScript(script), 1200)
    } catch (_) {
      return null
    }
    if (state.indexOf('started') < 0) return null
    const poll: string = "(function(){var k='" + key + "',s=window[k];if(s)delete window[k];return s||''})()"
    const until: number = Date.now() + 3200
    while (Date.now() < until) {
      await new Promise<void>((resolve: () => void): void => { setTimeout(resolve, 120) })
      if (this.disposed || !request.live(attempt) || (!request.currentPage && request.url !== this.currentUrl)) return null
      let raw: string = ''
      try {
        raw = await BrowserImportRequest.bounded<string>(this.webController.runJavaScript(poll), 700)
      } catch (_) {
        return null
      }
      const data: string = raw.replace(/^"|"$/g, '')
      if (!data) continue
      if (data === 'none') return null
      const fields: Record<string, string> = JSON.parse(decodeURIComponent(data)) as Record<string, string>
      const params: CnkiParams = new CnkiParams()
      params.filename = fields['fn']
      params.dbcode = fields['db']
      return CnkiService.parseRefWorks(fields['refworks'], params)
    }
    return null
  }

  private async captureWebsitePage(request: BrowserImportRequest, generation: number,
    attempt: number): Promise<boolean> {
    const pageDownload: boolean = request.pageDownload
    const script: string =
      '(function(){' +
      'var els=document.querySelectorAll("meta");' +
      'function one(name){' +
      'for(var i=0;i<els.length;i++){' +
      'if(els[i].getAttribute("name")===name||els[i].getAttribute("property")===name){return els[i].content||"";}}' +
      'return "";}' +
      'function many(name){' +
      'var out=[];for(var i=0;i<els.length;i++){' +
      'if(els[i].getAttribute("name")===name&&els[i].content){out.push(els[i].content);}}' +
      'return out;}' +
      'var metadata={};' +
      'var err="";' +
      'try{' +
      'var W=(typeof window!=="undefined")?window:{};' +
      'var ieee=(W.xplGlobal&&W.xplGlobal.document&&W.xplGlobal.document.metadata)||{};' +
      'var cnki={title:"",authors:"",abstractText:"",keywords:"",publicationTitle:"",doi:"",publicationDate:""};' +
      'var t=document.querySelector(".wx-tit h1")||document.querySelector("h1");' +
      'if(t){cnki.title=t.textContent.replace(String.fromCharCode(92)+"s+"," ").trim();' +
      'var lbl=["中文期刊文章","外文期刊文章","古籍","集刊","外文图书","学位论文"];' +
      'for(var li=0;li<lbl.length;li++){if(cnki.title.lastIndexOf(lbl[li])===cnki.title.length-lbl[li].length){cnki.title=cnki.title.substring(0,cnki.title.length-lbl[li].length).trim();}}}' +
      'var ab=document.querySelector("#ChDivSummary");' +
      'if(ab)cnki.abstractText=ab.textContent.trim();' +
      'var ks=document.querySelectorAll("p.keywords a,.keywords a");' +
      'var kw=[];for(var j=0;j<ks.length;j++){var x=ks[j].textContent.trim();if(x)kw.push(x);}' +
      'if(kw.length)cnki.keywords=kw.join("; ");' +
      'var jt=document.querySelector(".top-tip a");' +
      'if(jt)cnki.publicationTitle=jt.textContent.trim();' +
      'var body=(!one("citation_doi")&&!one("dc.identifier")&&!ieee.doi&&document.body)?document.body.innerText:"";' +
      'var di=body.indexOf("DOI");' +
      'if(di>=0){var seg=body.substring(di,di+60);' +
      'var m10=seg.indexOf("10.");' +
      'if(m10>=0){var rest=seg.substring(m10);' +
      'var stop=-1;for(var c=0;c<rest.length;c++){var ch=rest.charAt(c);' +
      'if(ch===" "||ch==="<"||ch===")"||ch==="，"||ch==="。"){stop=c;break;}}' +
      'if(stop>8)cnki.doi=rest.substring(0,stop);}}' +
      'var authors=many("citation_author");' +
      'if(!authors.length&&Array.isArray(ieee.authors)){authors=ieee.authors.map(function(a){return a.name||a.fullName||"";}).filter(Boolean);}' +
      'function inferType(){' +
      'if(one("citation_dissertation_institution"))return "thesis";' +
      'if(one("citation_technical_report_institution"))return "report";' +
      'if(one("citation_book_title"))return "bookSection";' +
      'if(one("citation_conference_title"))return "conferencePaper";' +
      'return "journalArticle";}' +
      'metadata={' +
      'sourceUrl:(typeof location!=="undefined")?location.href:"",' +
      'title:one("citation_title")||one("dc.title")||ieee.title||ieee.documentTitle||cnki.title||"",' +
      'doi:one("citation_doi")||one("dc.identifier")||ieee.doi||cnki.doi||"",' +
      'authors:authors.join("; ")||cnki.authors||"",' +
      'journal:one("citation_journal_title")||one("citation_conference_title")||ieee.publicationTitle||cnki.publicationTitle||"",' +
      'publicationDate:one("citation_publication_date")||one("citation_date")||String(ieee.publicationYear||""),' +
      'abstractText:one("citation_abstract")||one("description")||ieee.abstract||cnki.abstractText||"",' +
      'volume:one("citation_volume"),' +
      'issue:one("citation_issue"),' +
      'firstPage:one("citation_firstpage"),' +
      'lastPage:one("citation_lastpage"),' +
      'issn:one("citation_issn"),' +
      'isbn:one("citation_isbn"),' +
      'publisher:one("citation_publisher"),' +
      'language:one("citation_language"),' +
      'keywords:one("citation_keywords")||cnki.keywords||"",' +
      'pmid:one("citation_pmid"),' +
      'pii:one("citation_pii"),' +
      'itemType:inferType(),' +
      'pdfUrl:""};' +
      '}catch(e){err=String(e&&e.message||e).substring(0,120);}' +
      'var out=[err];' +
      'var keys=["sourceUrl","title","doi","authors","journal","publicationDate","abstractText","volume","issue","firstPage","lastPage","issn","isbn","publisher","language","keywords","pmid","pii","itemType","pdfUrl"];' +
      'for(var k2=0;k2<keys.length;k2++){out.push(String(metadata[keys[k2]]||""));}' +
      'return out.join(String.fromCharCode(126,126,35,126,126));' +
      '})()'
    const obj: Record<string, string> = {}
    try {
      const raw: string = await BrowserImportRequest.bounded<string>(this.webController.runJavaScript(script), 5000)
      const text: string = raw.startsWith('"') ? JSON.parse(raw) as string : raw
      const parts: string[] = text.split('~~#~~')
      if (parts.length === 21 && !parts[0]) {
        const keys: string[] = ['sourceUrl', 'title', 'doi', 'authors', 'journal',
          'publicationDate', 'abstractText', 'volume', 'issue', 'firstPage', 'lastPage',
          'issn', 'isbn', 'publisher', 'language', 'keywords', 'pmid', 'pii', 'itemType', 'pdfUrl']
        for (let k = 0; k < keys.length; k++) obj[keys[k]] = parts[k + 1]
      }
    } catch (error) {
      if (!pageDownload && (error as Error).message === 'Website import timeout') return false
      hilog.warn(DOMAIN, TAG, 'Website metadata unavailable')
    }

    // A validated download retains its captured owner even after tab disposal.
    request.detached = this.disposed
    if (this.disposed && !request.fileReady) return false
    const captured: string = obj['sourceUrl'] ?? ''
    const sameDocument: boolean = generation === this.translateGeneration &&
      BrowserTabManager.sameDocument(request.url, this.currentUrl)
    if (pageDownload && ((captured && !BrowserTabManager.sameDocument(captured, request.url)) ||
      (!sameDocument && !captured))) return true
    if (!pageDownload && (!sameDocument || !request.live(attempt))) return false
    if (!pageDownload && captured && !BrowserTabManager.sameDocument(captured, request.url)) {
      if (!/^https?:\/\//i.test(captured)) {
        request.pageUnavailable = true
        return false
      }
      // Never follow a different article between the click and the DOM
      // response, even if the history notification hasn't arrived yet.
      request.sourceId = 0
      request.expectedDoi = undefined
      request.url = captured
      request.pageChanged = true
      return false
    }
    const session = request.captureSession?.()
    let pdfUrl: string = ''
    if (!pageDownload) {
      request.stage = 'links'
      request.showStage?.(request.stage)
      try {
        pdfUrl = await BrowserImportRequest.bounded<string>(
          PdfUrlExtractor.extractFromCurrentPage(request.url, this.webController), 3000)
      } catch (_) {
        // The native importer can still resolve publishers without a WebView hint.
      }
    }
    if (session) await session
    if (!request.live(attempt)) return false
    if (!this.disposed && generation === this.translateGeneration &&
      BrowserTabManager.sameDocument(request.url, this.currentUrl) &&
      request.url.toLowerCase().includes('cnki')) {
      request.stage = 'citation'
      request.showStage?.(request.stage)
      try {
        const item = await this.captureCnki(request, attempt)
        if (item && item.title) {
          obj['sourceUrl'] = request.url
          obj['title'] = item.title
          obj['authors'] = item.author || obj['authors'] || ''
          obj['journal'] = item.publication || obj['journal'] || ''
          if (item.year > 0) obj['publicationDate'] = String(item.year)
          obj['abstractText'] = item.summary || obj['abstractText'] || ''
          obj['keywords'] = item.keywords || obj['keywords'] || ''
          obj['doi'] = item.doi || obj['doi'] || ''
          obj['publisher'] = item.publisher || obj['publisher'] || ''
          obj['itemType'] = 'journalArticle'
        }
      } catch (_) {
        hilog.warn(DOMAIN, TAG, 'Website citation export unavailable')
      }
    }
    if (!request.live(attempt)) return false
    if (pdfUrl) obj['pdfUrl'] = pdfUrl
    request.metadata = obj['sourceUrl'] ? SmartImportService.stringifySimpleJson(obj) : ''
    request.pdfUrl = pdfUrl || obj['pdfUrl'] || ''
    if (!pageDownload) {
      // Don't take the library association for an unverified or stale page.
      if (!this.confirmImportAddress(request)) {
        if (!request.pageUnavailable) return false
        await new Promise<void>((resolve: () => void): void => { setTimeout(resolve, 100) })
        if (!request.live(attempt) || !this.confirmImportAddress(request)) return false
      }
      const binding: BrowserPdfRequest | null = BrowserTabManager.takeDownloadBinding(request.tabId)
      if (binding) {
        request.sourceId = binding.articleId
        request.expectedDoi = binding.expectedDoi
      }
    }
    return true
  }

  /**
   * Initialize WebMessagePort for bidirectional communication.
   * Replaces javaScriptProxy (which injected window.PdfFetchBridge — a non-standard
   * window property that CF's fingerprinting detected as bot).
   */
  private async initMessagePorts(): Promise<void> {
    const generation: number = ++this.messagePortGeneration
    this.closeMessagePorts()
    if (this.disposed) {
      return
    }
    try {
      const setupScript: string =
        '(function() {' +
        '  if (window.__citeoraPortReady) return "already_ready";' +
        '  window.addEventListener("message", function(event) {' +
        '    if (event.data === "__init_port__") {' +
        '      if (event.ports && event.ports[0]) {' +
        '        window.__citeoraH5Port = event.ports[0];' +
        '        window.__citeoraPortReady = true;' +
        '        window.__citeoraH5Port.postMessage("__citeora_ready__");' +
        '      }' +
        '    }' +
        '  });' +
        '  return "listener_set";' +
        '})()'

      let setupResult: string = ''
      try {
        setupResult = await this.webController.runJavaScript(setupScript)
        hilog.info(DOMAIN, TAG, `initMessagePorts: listener setup result=${setupResult}`)
      } catch (e) {
        hilog.error(DOMAIN, TAG, `initMessagePorts: listener setup failed: ${(e as Error).message}`)
        return
      }

      if (this.disposed || generation !== this.messagePortGeneration) {
        return
      }
      const ports: webview.WebMessagePort[] = this.webController.createWebMessagePorts()
      if (ports.length >= 2) {
        // Posting a port does not mean the new document has received it.
        const ready: Promise<void> = new Promise<void>((resolve: () => void): void => {
          ports[1].onMessageEvent((result: webview.WebMessage) => {
            if (this.disposed || generation !== this.messagePortGeneration) return
            if (result === '__citeora_ready__') {
              this.h5PortReady = true
              resolve()
              return
            }
            this.handleH5Message(result)
          })
        })
        this.webController.postMessage('__init_port__', [ports[0]], '*')
        if (this.disposed || generation !== this.messagePortGeneration) {
          this.closePorts(ports)
          return
        }
        this.messagePorts = ports
        await ready
        hilog.info(DOMAIN, TAG, 'initMessagePorts: message ports created and sent to H5')
      } else {
        this.closePorts(ports)
      }
    } catch (e) {
      hilog.error(DOMAIN, TAG, `initMessagePorts failed: ${(e as Error).message}`)
    }
  }

  private closePorts(ports: webview.WebMessagePort[]): void {
    for (let i: number = 0; i < ports.length; i++) {
      try {
        ports[i].close()
      } catch (_e) {
      }
    }
  }

  private closeMessagePorts(): void {
    this.closePorts(this.messagePorts)
    this.messagePorts = []
    this.h5PortReady = false
  }

  /**
   * Handle messages from H5 page via WebMessagePort.
   */
  private handleH5Message(result: webview.WebMessage): void {
    if (this.disposed) {
      return
    }
    let msgStr: string = ''
    if (typeof result === 'string') {
      msgStr = result as string
    } else if (result instanceof ArrayBuffer) {
      hilog.warn(DOMAIN, TAG, 'handleH5Message: received ArrayBuffer, ignoring')
      return
    } else {
      hilog.warn(DOMAIN, TAG, 'handleH5Message: unexpected message type')
      return
    }

    try {
      const obj: Record<string, string> = SmartImportService.parseSimpleJson(msgStr)
      const msgType: string = obj['type'] ?? ''

      if (msgType === 'chunk') {
        const sessionId: string = obj['sessionId'] ?? ''
        const chunkIndex: number = parseInt(obj['chunkIndex'] ?? '0', 10)
        const totalChunks: number = parseInt(obj['totalChunks'] ?? '0', 10)
        const data: string = obj['data'] ?? ''
        this.pdfFetchBridge?.sendPdfChunk(sessionId, chunkIndex, totalChunks, data)
      } else if (msgType === 'result') {
        const sessionId: string = obj['sessionId'] ?? ''
        const status: string = obj['status'] ?? ''
        const message: string = obj['message'] ?? ''
        this.pdfFetchBridge?.notifyFetchResult(sessionId, status, message)
      } else {
        hilog.warn(DOMAIN, TAG, `handleH5Message: unknown type "${msgType}"`)
      }
    } catch (e) {
      hilog.error(DOMAIN, TAG, `handleH5Message parse error: ${(e as Error).message}`)
    }
  }

  // Native cancellation can call the delegate synchronously or throw when
  // the WebView has already discarded the item. Release our own request once.
  private stopIncomingDownload(item: webview.WebDownloadItem, failure: string = ''): void {
    const owned = !!failure && this.activeDownloadItem === item
    if (owned) this.activeDownloadItem = null
    try { item.cancel() } catch (_) {}
    if (owned && !this.activeDownloadItem) this.failPdfFetch(failure)
  }

  private async startIncomingDownload(
    webDownloadItem: webview.WebDownloadItem,
    context: common.UIAbilityContext
  ): Promise<void> {
    if (this.disposed) {
      this.stopIncomingDownload(webDownloadItem)
      return
    }
    let hexId: string = this.downloadHexId
    if (!new RegExp('^[0-9a-fA-F]{8}$').test(hexId)) {
      hexId = await StorageService.generateHexId()
    }
    if (this.disposed || this.activeDownloadItem !== webDownloadItem) {
      this.stopIncomingDownload(webDownloadItem)
      return
    }
    this.downloadHexId = hexId
    const hexDir: string = StorageService.ensureHexDirForImport(hexId, context)
    if (hexDir.length === 0) {
      hilog.error(DOMAIN, TAG, 'startIncomingDownload: failed to create HEXID directory')
      this.stopIncomingDownload(webDownloadItem, 'Unable to create attachment directory')
      return
    }
    const savePath: string = hexDir + '/original.pdf'
    let exists: boolean
    try {
      exists = fs.accessSync(savePath)
    } catch (_) {
      this.stopIncomingDownload(webDownloadItem, 'Unable to check PDF destination')
      return
    }
    if (exists) {
      this.stopIncomingDownload(webDownloadItem, 'PDF destination already exists')
      return
    }
    this.incomingDownloadPath = savePath
    hilog.info(DOMAIN, TAG, `startIncomingDownload: ${savePath}, hexId=${hexId}`)
    webDownloadItem.start(savePath)
  }

  private readFilePrefix(path: string, maxBytes: number): ArrayBuffer {
    let file: fs.File | null = null
    try {
      const fileSize: number = fs.statSync(path).size
      const readSize: number = Math.min(fileSize, maxBytes)
      const buffer: ArrayBuffer = new ArrayBuffer(readSize)
      file = fs.openSync(path, fs.OpenMode.READ_ONLY)
      const bytesRead: number = fs.readSync(file.fd, buffer)
      return bytesRead === readSize ? buffer : buffer.slice(0, bytesRead)
    } catch (e) {
      hilog.warn(DOMAIN, TAG, `readFilePrefix failed: ${(e as Error).message}`)
      return new ArrayBuffer(0)
    } finally {
      if (file !== null) {
        try {
          fs.closeSync(file.fd)
        } catch (_e) {
        }
      }
    }
  }

  private setupDownloadDelegate(): void {
    try {
      this.downloadDelegate.onBeforeDownload((webDownloadItem: webview.WebDownloadItem): void => {
        hilog.info(DOMAIN, TAG, `onBeforeDownload: url=${webDownloadItem.getUrl()}`)
        if (this.disposed || this.activeDownloadItem !== null || this.pdfFetchBridge) {
          this.stopIncomingDownload(webDownloadItem)
          return
        }
        // A delayed page callback must not open a second dialog and invalidate
        // the manual import that is already downloading this article.
        const manual = this.manualImport
        if (!this.isFetchingPdf && manual && (!manual.committed || manual.publishing) && manual.live()) {
          this.stopIncomingDownload(webDownloadItem)
          this.showToastMessage($r('app.string.msg_pdf_upload_busy'))
          return
        }
        const expected = this.downloadOwner?.expectedDownloadUrl ?? ''
        if (expected) {
          let original = ''
          try { original = webDownloadItem.getOriginalUrl() } catch (_) {}
          if (!BrowserTabManager.sameDocument(original || webDownloadItem.getUrl(), expected)) {
            this.stopIncomingDownload(webDownloadItem)
            return
          }
        }
        this.clearPdfNavigationTimer()
        this.isAwaitingPdfRedirect = false
        this.isPdfFetchNavigating = false
        // Downloads initiated by the page itself do not pass through
        // onFetchPdfTriggered. Reset the completion guard here as well.
        if (!this.isFetchingPdf) {
          if (this.controllerAttached) {
            try {
              const displayed: string = this.displayedDocument()
              if (displayed && !BrowserTabManager.sameDocument(displayed, this.currentUrl) &&
                displayed !== webDownloadItem.getUrl()) {
                this.currentUrl = displayed
                if (this.onUrlChanged) this.onUrlChanged(displayed)
              }
            } catch (_unavailable) {
              // Retain the last document reported by the navigation callbacks.
            }
          }
          const binding: BrowserPdfRequest | null = BrowserTabManager.takeDownloadBinding(this.browserTabId)
          this.downloadArticleId = binding?.articleId ?? 0
          this.downloadHexId = ''
          this.pdfFetchCompletionHandled = false
          this.isFetchingPdf = true
          this.htmlFallbackAttempted = false
          // A direct download did not navigate this tab. Reloading it could
          // interrupt the metadata capture or undo a subsequent user navigation.
          this.urlBeforePdfFetch = ''
          this.fetchPdfUrl = webDownloadItem.getUrl()
          // Keep the metadata result with this download, independent of
          // completion order, dialog confirmation, and subsequent navigation.
          const request: BrowserImportRequest = new BrowserImportRequest()
          this.downloadOwner = request
          if (binding !== null) {
            request.expectedDoi = binding.expectedDoi
          } else {
            request.stopDownload = (): void => {
              if (this.downloadOwner !== request || this.disposed) return
              const active = this.activeDownloadItem
              this.activeDownloadItem = null
              try {
                active?.cancel()
              } catch (_) {
                hilog.warn(DOMAIN, TAG, 'Timed out browser transfer already stopped')
              }
              this.failPdfFetch('Browser PDF download timed out')
            }
            request.owner = this.prepareWebsiteImport(request).catch((e: Error): number => {
              hilog.warn(DOMAIN, TAG, 'auto-import failed: ' + e.message)
              return 0
            })
          }
        }
        this.activeDownloadItem = webDownloadItem
        if (this.downloadOwner?.expectedDownloadUrl) this.watchDirectDownload(this.downloadOwner)
        // External mode downloads to .citeora-incoming; private mode uses
        // Storage/<hexId>. The callback keeps a stable relative DB path.
        const context: common.UIAbilityContext | undefined =
          AppStorage.get<common.UIAbilityContext>('abilityContext')
        if (!context) {
          hilog.error(DOMAIN, TAG, 'onBeforeDownload: no abilityContext')
          this.stopIncomingDownload(webDownloadItem, 'Unable to access the PDF storage context')
          return
        }
        this.startIncomingDownload(webDownloadItem, context).catch((e: Error): void => {
          if (this.activeDownloadItem !== webDownloadItem) return
          hilog.error(DOMAIN, TAG, `startIncomingDownload failed: ${e.message}`)
          this.stopIncomingDownload(webDownloadItem, 'Unable to start PDF download')
        })
      })

      this.downloadDelegate.onDownloadUpdated((webDownloadItem: webview.WebDownloadItem): void => {
        if (this.activeDownloadItem?.getGuid() !== webDownloadItem.getGuid()) return
        const percent: number = webDownloadItem.getPercentComplete()
        const owner = this.downloadOwner
        let received: number = 0
        try { received = webDownloadItem.getReceivedBytes() } catch (_) {}
        const advanced = owner && percent > owner.downloadPercent && percent <= 100
        if (owner && (advanced || received > owner.downloadBytes)) {
          if (advanced) owner.downloadPercent = percent
          owner.downloadBytes = Math.max(owner.downloadBytes, received)
          if (owner.expectedDownloadUrl) this.watchDirectDownload(owner)
          if (owner.stage === 'waiting') owner.report('waiting')
        }
        if (percent % 25 === 0 || percent === 100) {
          hilog.info(DOMAIN, TAG, `onDownloadUpdated: ${percent}%`)
        }
      })

      this.downloadDelegate.onDownloadFinish((webDownloadItem: webview.WebDownloadItem): void => {
        if (this.activeDownloadItem?.getGuid() !== webDownloadItem.getGuid()) return
        this.activeDownloadItem = null
        this.clearPdfNavigationTimer()
        if (this.disposed) {
          return
        }
        hilog.info(DOMAIN, TAG, `onDownloadFinish: guid=${webDownloadItem.getGuid()}`)
        // The file was saved to the path specified in onBeforeDownload
        // Build the relative path and call completePdfFetch
        const context: common.UIAbilityContext | undefined = AppStorage.get<common.UIAbilityContext>('abilityContext')
        if (!context) {
          this.failPdfFetch('no abilityContext in onDownloadFinish')
          return
        }
        const hexId: string = this.downloadHexId
        if (hexId.length !== 8) {
          this.failPdfFetch('invalid hexId in onDownloadFinish')
          return
        }
        const relativePath: string = 'Storage/' + hexId + '/original.pdf'
        const fullPath: string = StorageService.resolveIncomingFilePath(relativePath, context)
        if (this.incomingDownloadPath && fullPath !== this.incomingDownloadPath) {
          this.failPdfFetch('The PDF storage location changed')
          return
        }
        // Validate the saved file with full PdfValidator (6 checks)
        try {
          if (fullPath.length > 0 && fs.accessSync(fullPath)) {
            const stat: fs.Stat = fs.statSync(fullPath)
            let expectedBytes: number = 0
            try { expectedBytes = webDownloadItem.getTotalBytes() } catch (_) {}
            if (expectedBytes > 0 && stat.size !== expectedBytes) {
              this.failPdfFetch('Downloaded PDF size does not match the expected size')
              return
            }
            if (stat.size < 500) {
              hilog.warn(DOMAIN, TAG, `onDownloadFinish: file too small (${stat.size} bytes), likely not a PDF`)
              this.failPdfFetch('Downloaded file is too small to be a valid PDF')
              return
            }
            const validator: PdfValidator = new PdfValidator()
            // validateFile reads only bounded head/tail windows, so large PDFs
            // never create a second full-size ArrayBuffer on the ArkTS heap.
            const result = validator.validateFile(fullPath)
            if (result.valid) {
              hilog.info(DOMAIN, TAG, `onDownloadFinish: PDF valid, size=${stat.size} bytes`)
              this.completePdfFetch(relativePath, hexId, fullPath, stat)
              return
            }

            // Validation failed — try repair for truncated PDF
            hilog.warn(DOMAIN, TAG, `onDownloadFinish: validation failed: ${result.error}`)
            hilog.warn(DOMAIN, TAG, `  size=${result.details.size}, isHtml=${result.details.isHtml}, ` +
              `hasEof=${result.details.hasEof}, hasXref=${result.details.hasXref}`)

            // Repair needs the complete file. Keep that path explicitly bounded.
            if (stat.size <= PDF_REPAIR_MAX_BYTES) {
              const repairSource: ArrayBuffer = this.readFilePrefix(fullPath, stat.size)
              const repaired: ArrayBuffer | null = validator.tryRepair(repairSource)
              if (repaired !== null) {
                const repairResult = validator.validate(repaired)
                if (repairResult.valid) {
                  hilog.info(DOMAIN, TAG, 'onDownloadFinish: PDF repaired successfully')
                  let writeFile: fs.File | null = null
                  try {
                    writeFile = fs.openSync(fullPath, fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC)
                    fs.writeSync(writeFile.fd, repaired)
                  } finally {
                    if (writeFile !== null) {
                      try {
                        fs.closeSync(writeFile.fd)
                      } catch (_e) {
                      }
                    }
                  }
                  const repairedStat: fs.Stat = fs.statSync(fullPath)
                  if (repairedStat.size === repaired.byteLength && validator.validateFile(fullPath).valid) {
                    this.completePdfFetch(relativePath, hexId, fullPath, repairedStat)
                    return
                  }
                }
              }
            } else {
              hilog.warn(DOMAIN, TAG, `onDownloadFinish: repair skipped above ${PDF_REPAIR_MAX_BYTES} bytes`)
            }

            // A damaged download can be inspected manually. Never emit a
            // successful receipt or use it to replace a primary attachment.
            if (result.details.headerPreview.startsWith('%PDF')) {
              this.incomingDownloadPath = '' // The recovery handler takes ownership.
              const fragment: Attachment = new Attachment()
              fragment.id = hexId
              fragment.itemId = this.downloadArticleId
              fragment.relativePath = relativePath
              fragment.fileName = 'original.pdf'
              fragment.fileSize = 0
              this.failPdfFetch('Downloaded PDF failed validation: ' + result.error)
              SmartImportService.recoverDownload(fragment, context, undefined, true).then((warning: string): void => {
                const version: number = AppStorage.get<number>('localDataVersion') ?? 0
                AppStorage.setOrCreate<number>('localDataVersion', version + 1)
                if (!this.disposed && warning) this.showToastMessage(warning)
              }).catch((e: Error): void => {
                hilog.warn(DOMAIN, TAG, 'Cannot retain damaged PDF: ' + e.message)
              })
              return
            }

            // Not a PDF at all — check if it's HTML and retry via JS fetch
            hilog.warn(DOMAIN, TAG, `onDownloadFinish: not a valid PDF, header: ${result.details.headerPreview.substring(0, 30)}`)

            // === HTML fallback: ScienceDirect /pdfft returns HTML via startDownload ===
            // startDownload() may not follow HTTP 302 redirects, so it captures the
            // initial HTML response instead of the redirected PDF. JS fetch() inside
            // the WebView DOES follow redirects and carries full browser context.
            if (result.details.isHtml && !this.htmlFallbackAttempted) {
              hilog.info(DOMAIN, TAG, 'onDownloadFinish: HTML detected, retrying via JS fetch (follows 302 redirects)')
              this.htmlFallbackAttempted = true
              const htmlPrefix: ArrayBuffer = this.readFilePrefix(fullPath, HTML_INSPECTION_MAX_BYTES)
              // Clean up the invalid HTML file
              try { fs.unlinkSync(fullPath) } catch (_e) {}
              this.incomingDownloadPath = ''
              // Try to extract a real PDF URL from the HTML content
              let fetchUrl: string = PdfValidator.extractRealPdfUrlFromHtml(htmlPrefix, this.fetchPdfUrl)
              if (fetchUrl.length > 0) {
                hilog.info(DOMAIN, TAG, `onDownloadFinish: extracted PDF URL from HTML: ${fetchUrl}`)
              } else {
                // No PDF URL found in HTML — use original URL; JS fetch will follow 302
                fetchUrl = this.fetchPdfUrl
                hilog.info(DOMAIN, TAG, 'onDownloadFinish: no PDF URL in HTML, using original URL for JS fetch (302 redirect)')
              }
              // Retry via PdfExtractor (JS fetch inside WebView, follows redirects)
              const context2: common.UIAbilityContext | undefined = AppStorage.get<common.UIAbilityContext>('abilityContext')
              if (context2) {
                this.fetchPdfViaBridge(fetchUrl, context2)
                return
              }
            }

            // Clean up invalid file
            try {
              fs.unlinkSync(fullPath)
            } catch (_e) {}
            this.failPdfFetch(`Downloaded file is not a valid PDF: ${result.error}`)
            return
          }
        } catch (e) {
          hilog.error(DOMAIN, TAG, `onDownloadFinish: file validation failed: ${(e as Error).message}`)
        }
        this.failPdfFetch('PDF file validation failed after download')
      })

      this.downloadDelegate.onDownloadFailed((webDownloadItem: webview.WebDownloadItem): void => {
        if (this.activeDownloadItem?.getGuid() !== webDownloadItem.getGuid()) return
        this.activeDownloadItem = null
        if (this.disposed) {
          return
        }
        hilog.error(DOMAIN, TAG, `onDownloadFailed: guid=${webDownloadItem.getGuid()}`)
        this.failPdfFetch('WebView download failed')
      })

      hilog.info(DOMAIN, TAG, 'setupDownloadDelegate: delegate configured')
    } catch (e) {
      hilog.error(DOMAIN, TAG, `setupDownloadDelegate failed: ${(e as Error).message}`)
    }
  }

  private onFetchPdfTriggered(): void {
    if (this.disposed) {
      return
    }
    // Active-tab guard: only the active tab's instance navigates to the PDF URL;
    // hidden instances must not react to the same global trigger.
    if (!this.isActive) {
      hilog.info(DOMAIN, TAG, `onFetchPdfTriggered: skipped — tab ${this.browserTabId} not active`)
      return
    }
    if (this.fetchPdfTrigger === 0) {
      return
    }
    const request: BrowserPdfRequest | null =
      BrowserTabManager.takePdf(this.browserTabId, this.currentUrl, this.fetchPdfTrigger)
    if (request === null || this.isFetchingPdf) return
    if (typeof this.webController.getUrl === 'function' &&
      !BrowserTabManager.sameDocument(this.displayedDocument(), request.pageUrl)) return
    if (request.pdfUrl.length === 0 && request.pageUrl.toLowerCase().indexOf('ncpssd') >= 0) {
      this.onNcpssdDownloadTrigger(request.articleId, request.expectedDoi)
      return
    }
    this.fetchPdfUrl = request.pdfUrl
    const requestedUrl: string = this.normalizeNavigableUrl(request.pdfUrl)
    if (requestedUrl.length === 0) {
      hilog.warn(DOMAIN, TAG, 'onFetchPdfTriggered: PDF URL is empty or unsupported')
      return
    }
    hilog.info(DOMAIN, TAG, `onFetchPdfTriggered: trigger=${this.fetchPdfTrigger}, url=${this.fetchPdfUrl}`)
    this.downloadArticleId = request.articleId
    AppStorage.setOrCreate<string>('browserPdfStatus', request.articleId.toString() + ':pending')
    this.downloadOwner = new BrowserImportRequest()
    this.downloadOwner.expectedDoi = request.expectedDoi
    this.downloadHexId = request.hexId
    this.pdfFetchCompletionHandled = false
    this.isFetchingPdf = true
    this.htmlFallbackAttempted = false

    // === Two-phase PDF download for CF-protected sites ===
    // Phase 1: Use loadUrl() to navigate to the PDF URL. This lets WebView
    // fully process 302 redirects and CF verification. When onPageEnd fires,
    // the WebView will be on the final CDN PDF URL.
    // Phase 2: Call startDownload() on the redirected URL to actually save the file.
    //
    // Why not just startDownload() directly? Because startDownload() does NOT
    // follow HTTP 302 redirects on ScienceDirect — it captures the initial HTML
    // intermediate page instead of the redirected PDF.
    //
    // Why not just JS fetch()? Because CF-protected sites reject fetch() requests
    // with 403 even with credentials: "include" — CF needs real navigation context.
    if (!this.downloadDelegateRegistered) {
      try {
        this.webController.setDownloadDelegate(this.downloadDelegate)
        this.downloadDelegateRegistered = true
        hilog.info(DOMAIN, TAG, 'onFetchPdfTriggered: registered WebDownloadDelegate')
      } catch (e) {
        hilog.error(DOMAIN, TAG, `onFetchPdfTriggered: setDownloadDelegate failed: ${(e as Error).message}`)
        this.failPdfFetch('Failed to register download delegate')
        return
      }
    }

    // Phase 1: Navigate WebView to the PDF URL to follow redirects
    this.isPdfFetchNavigating = true
    this.isAwaitingPdfRedirect = true
    this.clearPdfNavigationTimer()
    this.pdfNavigationTimer = setTimeout((): void => {
      if (this.downloadHexId === request.hexId) this.cancelPdfNavigation()
    }, 60000)
    // This publisher's download delegate already has the article owner.
    // Do not replace the article page with a download endpoint.
    if (/^https:\/\/ieeexplore\.ieee\.org(?::443)?\/stampPDF\/getPDF\.jsp\?/i.test(requestedUrl) &&
      /^https:\/\/ieeexplore\.ieee\.org(?::443)?\//i.test(request.pageUrl)) {
      this.urlBeforePdfFetch = ''
      this.isPdfFetchNavigating = false
      this.isAwaitingPdfRedirect = false
      try {
        this.downloadOwner.expectedDownloadUrl = requestedUrl
        this.webController.startDownload(requestedUrl)
        hilog.info(DOMAIN, TAG, 'IEEE browser download requested on the article page')
        return
      } catch (_) {
        this.downloadOwner.expectedDownloadUrl = ''
        this.isPdfFetchNavigating = true
        this.isAwaitingPdfRedirect = true
      }
    }
    this.urlBeforePdfFetch = this.currentUrl // Save article URL to navigate back later
    try {
      this.webController.loadUrl(requestedUrl)
      hilog.info(DOMAIN, TAG, `onFetchPdfTriggered: Phase 1 — loadUrl to follow redirects: ${requestedUrl}`)
    } catch (e) {
      hilog.error(DOMAIN, TAG, `onFetchPdfTriggered: loadUrl failed: ${(e as Error).message}`)
      this.isPdfFetchNavigating = false
      this.isAwaitingPdfRedirect = false
      // Fallback: try startDownload directly
      try {
        this.webController.startDownload(requestedUrl)
        hilog.info(DOMAIN, TAG, `onFetchPdfTriggered: startDownload fallback for ${requestedUrl}`)
      } catch (e2) {
        hilog.error(DOMAIN, TAG, `onFetchPdfTriggered: startDownload also failed: ${(e2 as Error).message}`)
        this.failPdfFetch(`PDF download failed: ${(e as Error).message}`)
      }
    }
  }

  // === Browser content right-click translation (browser-translate) ===

  /** Web onContextMenuShow: convert the physical-pixel event position to vp,
   * close the native menu and open the app-drawn inline floating menu.
   * Mouse right-click and touch long-press are equivalent here. Mirrors the
   * proven PdfReaderView.handleContextMenuShow pattern (plan.md Decision 1). */
  private handleBrowserContextMenu(event: OnContextMenuShowEvent): void {
    if (!event || !event.param) {
      return
    }
    const physX: number = event.param.x()
    const physY: number = event.param.y()
    let density: number = 1
    try {
      density = display.getDefaultDisplaySync().densityPixels
    } catch (e) {
      hilog.warn(DOMAIN, TAG, `getDefaultDisplaySync failed: ${(e as Error).message}`)
    }
    const vpX: number = physX / density
    const vpY: number = physY / density
    try {
      event.result.closeContextMenu()
    } catch (e) {
      hilog.warn(DOMAIN, TAG, `close native context menu failed: ${(e as Error).message}`)
    }
    this.openBrowserContextMenu(vpX, vpY)
  }

  /** Position the inline menu and resolve the text selection asynchronously —
   * runJavaScript must round-trip before item visibility is known, and the
   * menu stays hidden when no item would render (plan.md Decision 3). */
  private openBrowserContextMenu(x: number, y: number): void {
    if (!this.isActive || this.disposed) return
    const request = ++this.menuRequest
    const page = this.translateGeneration
    const current = (): boolean => !this.disposed && this.isActive &&
      request === this.menuRequest && page === this.translateGeneration
    this.ctxSelectionText = ''
    this.anchorX = x
    this.anchorY = y
    this.positionBrowserMenu()
    this.ctxMenuVisible = false
    const queryScript: string =
      '(function(){try{return window.getSelection().toString();}catch(e){return "";}})()'
    try {
      this.webController.runJavaScript(queryScript).then((value: string): void => {
        if (!current()) return
        this.ctxSelectionText = this.unwrapJavaScriptString(value).trim()
        this.updateContextMenuVisibility()
      }).catch((e: Error): void => {
        if (!current()) return
        hilog.warn(DOMAIN, TAG, `selection query failed: ${e.message}`)
        this.ctxSelectionText = ''
        this.updateContextMenuVisibility()
      })
    } catch (e) {
      hilog.warn(DOMAIN, TAG, `selection query runJavaScript failed: ${(e as Error).message}`)
    }
  }

  /** runJavaScript wraps JS string return values in double quotes (and
   * returns 'null' for JS null/undefined) — unwrap per the project
   * round-trip convention (plan.md Decision 11). */
  private unwrapJavaScriptString(value: string): string {
    let str: string = value
    if (str === 'null' || str === 'undefined') {
      return ''
    }
    if (str.length >= 2 && str.charAt(0) === '"' && str.charAt(str.length - 1) === '"') {
      try {
        str = JSON.parse(str) as string
      } catch (_e) {
        str = str.substring(1, str.length - 1).replace(/\\"/g, '"')
      }
    }
    return str
  }

  /** The floating menu only appears when at least one item is available
   * (plan.md Decision 3): selection-driven items need a selection, the
   * whole-page item needs the translate stack ready and the page in its
   * original-text phase. */
  private updateContextMenuVisibility(): void {
    const hasSelection: boolean = this.ctxSelectionText.length > 0
    const translateReady: boolean = this.translateEnabled && TranslateManager.isReady()
    const hasTranslatePage: boolean = translateReady && this.pageTranslationState === 'none'
    const hasShowOriginal: boolean = this.pageTranslationState !== 'none'
    this.ctxMenuVisible = hasSelection || hasTranslatePage || hasShowOriginal
  }

  private positionBrowserMenu(): void {
    const maxX = Math.max(0, this.webAreaWidth - this.menuWidth - 6)
    const maxY = Math.max(0, this.webAreaHeight - this.menuHeight - 6)
    this.ctxMenuX = Math.min(maxX, Math.max(0, this.anchorX))
    this.ctxMenuY = Math.min(maxY, Math.max(0, this.anchorY > maxY ? this.anchorY - this.menuHeight : this.anchorY))
  }

  private closeBrowserContextMenu(): void {
    this.menuRequest++
    this.ctxMenuVisible = false
    this.ctxSelectionText = ''
  }

  /** Menu item: translate the current selection in the shared result dialog
   * (loading → result / error, with copy + retry — TranslateResultDialog). */
  private onMenuTranslateSelection(): void {
    const text: string = this.ctxSelectionText
    this.closeBrowserContextMenu()
    if (text.length === 0) {
      return
    }
    this.translateRawText = text
    this.translateHeadingText = text
    this.translateResultController.open()
  }

  /** Menu item: copy the current selection to the system pasteboard. */
  private async onMenuCopySelection(): Promise<void> {
    const text: string = this.ctxSelectionText
    this.closeBrowserContextMenu()
    if (text.length === 0) {
      return
    }
    try {
      const pasteData: pasteboard.PasteData = pasteboard.createData(
        pasteboard.MIMETYPE_TEXT_PLAIN, text)
      await pasteboard.getSystemPasteboard().setData(pasteData)
      this.showToastMessage($r('app.string.translate_result_copied'))
    } catch (e) {
      hilog.warn(DOMAIN, TAG, `copy selection failed: ${(e as Error).message}`)
    }
  }

  /** Menu item: translate the whole page — the BrowserPageTranslator drives
   * the phase machine through onPhase (collecting → translating →
   * translated) while toasts report start and completion; a false result
   * means nothing was collected and the phase falls back to 'none'. */
  private onMenuTranslatePage(): void {
    this.closeBrowserContextMenu()
    if (this.pageTranslationState !== 'none') {
      return
    }
    const session: number = ++this.pageTranslateSession
    this.pageTranslator.attachGeneration(this.translateGeneration)
    this.pageTranslator.beginTranslation((phase: string): void => {
      if (session !== this.pageTranslateSession) {
        return
      }
      this.pageTranslationState = phase
      if (phase === 'translating') {
        this.showToastMessage($r('app.string.browser_page_translating'))
      }
    }).then((translated: boolean): void => {
      if (session !== this.pageTranslateSession) {
        return
      }
      if (translated) {
        this.showToastMessage($r('app.string.browser_page_translated'))
      } else {
        this.pageTranslationState = 'none'
        this.showToastMessage($r('app.string.browser_page_no_text'))
      }
    }).catch((e: Error): void => {
      hilog.warn(DOMAIN, TAG, `page translation failed: ${e.message}`)
      if (session === this.pageTranslateSession) {
        this.pageTranslationState = 'none'
        this.showToastMessage($r('app.string.browser_page_no_text'))
      }
    })
  }

  /** Menu item: restore the original page text. Also acts as the cancel
   * path while a translation is in flight (collecting/translating phases)
   * — the session counter bump suppresses the stale completion and the
   * service aborts its worker pool before rewriting the originals. */
  private onMenuShowOriginal(): void {
    this.closeBrowserContextMenu()
    this.pageTranslateSession++
    this.pageTranslationState = 'none'
    this.pageTranslator.restoreOriginal().catch((e: Error): void => {
      hilog.warn(DOMAIN, TAG, `restore original failed: ${e.message}`)
    })
  }

  @Builder
  private browserContextMenuBuilder() {
    Menu() {
      if (this.ctxSelectionText.length > 0 && this.translateEnabled && TranslateManager.isReady()) {
        MenuItem({ content: $r('app.string.browser_ctx_translate_selection') })
          .onClick(() => {
            this.onMenuTranslateSelection()
          })
      }
      if (this.ctxSelectionText.length > 0) {
        MenuItem({ content: $r('app.string.translate_result_copy') })
          .onClick(() => {
            this.onMenuCopySelection()
          })
      }
      if (this.translateEnabled && TranslateManager.isReady() &&
        this.pageTranslationState === 'none') {
        MenuItem({ content: $r('app.string.browser_ctx_translate_page') })
          .onClick(() => {
            this.onMenuTranslatePage()
          })
      }
      // Translated (or in-flight) phase: "translate whole page" is replaced
      // by "show original" (FR-005) — deliberately NOT gated on
      // translateEnabled so the user always keeps an exit back to the
      // original text, even if the translate switch was turned off
      // mid-translation.
      if (this.pageTranslationState !== 'none') {
        MenuItem({ content: $r('app.string.browser_ctx_show_original') })
          .onClick(() => {
            this.onMenuShowOriginal()
          })
      }
    }
  }

  build() {
    Column() {
      Row() {
        Text('\u2190')
          .fontSize(this.ui.heading)
          .fontColor(this.canGoBack ? this.fontPrimary : this.fontDisabled)
          .padding({ left: 8, right: 8, top: 4, bottom: 4 })
          .bindTips($r('app.string.tip_web_back'))
          .accessibilityText($r('app.string.tip_web_back'))
          .onClick(() => {
            if (this.canGoBack) {
              try {
                this.cancelPdfNavigation()
                this.webController.backward()
              } catch (e) {
                hilog.error(DOMAIN, TAG, `backward failed: ${(e as Error).message}`)
              }
            }
          })

        Text('\u2192')
          .fontSize(this.ui.heading)
          .fontColor(this.canGoForward ? this.fontPrimary : this.fontDisabled)
          .padding({ left: 8, right: 8, top: 4, bottom: 4 })
          .bindTips($r('app.string.tip_web_forward'))
          .accessibilityText($r('app.string.tip_web_forward'))
          .onClick(() => {
            if (this.canGoForward) {
              try {
                this.cancelPdfNavigation()
                this.webController.forward()
              } catch (e) {
                hilog.error(DOMAIN, TAG, `forward failed: ${(e as Error).message}`)
              }
            }
          })

        Text('\u21BB')
          .fontSize(this.ui.heading)
              .fontColor(this.fontPrimary)
          .padding({ left: 8, right: 8, top: 4, bottom: 4 })
          .bindTips($r('app.string.tip_web_refresh'))
          .accessibilityText($r('app.string.tip_web_refresh'))
          .onClick(() => {
            try {
              this.cancelPdfNavigation()
              this.webController.refresh()
            } catch (e) {
              hilog.error(DOMAIN, TAG, `refresh failed: ${(e as Error).message}`)
            }
          })

        if (this.browserViewportWidth >= 520) {
          TextInput({ text: this.currentUrl, placeholder: $r('app.string.ph_enter_url') ?? '' })
            .fontSize(this.ui.secondary)
            .layoutWeight(1)
            .height(32)
            .borderRadius(6)
            .backgroundColor(this.inputBackground)
            .onChange((value: string) => {
              this.currentUrl = value
            })
            .onSubmit(() => {
              this.navigateToUrl(this.currentUrl)
            })
            .margin({ left: 8, right: 8 })
        } else {
          Blank()
            .layoutWeight(1)
        }

        Button(this.isFetchingPdf ? $r('app.string.btn_download') : $r('app.string.btn_import'))
          .fontSize(this.ui.secondary)
          .height(32)
          .padding({ left: 12, right: 12 })
          .backgroundColor(this.isFetchingPdf ? this.fontDisabled : this.brandPrimary)
           .fontColor(this.fontOnBrand)
          .borderRadius(6)
          .enabled(!this.isFetchingPdf)
          .onClick(() => {
            this.prepareWebsiteImport()
          })

        if (this.isLoading || this.isFetchingPdf) {
          LoadingProgress()
            .width(20)
            .height(20)
            .margin({ left: 8 })
        }
      }
      .width('100%')
      .height(44)
      .padding({ left: 8, right: 8 })
      .alignItems(VerticalAlign.Center)
      .backgroundColor(this.cardBackground)
      .border({ width: { bottom: 1 }, color: this.dividerColor })

      Stack({ alignContent: Alignment.Center }) {
         // src='' — load URL AFTER setCustomUserAgent in onControllerAttached to ensure
         // the first page load uses the Chrome Android UA, not the default ArkWeb UA.
         // Per official docs: "If src is set to a URL, setCustomUserAgent MUST be called
         // in onControllerAttached, otherwise the loaded page may use a different UA."
         Web({ src: '', controller: this.webController, incognitoMode: false })
           .width('100%')
           .height('100%')

           // === Cloudflare-compatible WebView configuration ===
           // Based on LinysBrowser_NEXT Issue #70 verified solution + CF Turnstile mobile docs.
           //
           // ROOT CAUSE: ArkWeb default UA contains "ArkWeb/<version>" which is NOT in
           // Cloudflare's browser whitelist. CF challenge script treats it as "unknown
           // browser" → infinite verification loop. Verified by LinysBrowser developer:
           // "试出来了，是被 UA 坑了。切换成 Chrome Android 就能够通过！"
           //
           // CONFIG 1: UA — MUST be set in onControllerAttached before loadUrl
           // CONFIG 2: domStorageAccess — CF challenge depends on localStorage
           // CONFIG 3: multiWindowAccess + onWindowNew — CF opens blob: URLs in new windows
           // Untrusted pages cannot access local files/location, downgrade HTTPS,
           // or silently accept script-created dialogs.
           // CONFIG 5: Cookie persistence — cf_clearance must persist across navigations
           .javaScriptAccess(true)
           .domStorageAccess(true)
           .databaseAccess(true)
           .fileAccess(false)
           .imageAccess(true)
           .onlineImageAccess(true)
           .geolocationAccess(false)
           .mixedMode(MixedMode.None)
           .cacheMode(CacheMode.Default)
           // Allow CF to open new windows (blob: challenge URLs)
           .multiWindowAccess(true)
           .allowWindowOpenMethod(true)
           .onControllerAttached(() => {
             if (this.disposed) {
               return
             }
             this.controllerAttached = true
             try {
               this.webController.setDownloadDelegate(this.downloadDelegate)
               this.downloadDelegateRegistered = true
               hilog.info(DOMAIN, TAG, 'onControllerAttached: registered WebDownloadDelegate')
             } catch (e) {
               this.downloadDelegateRegistered = false
               hilog.error(DOMAIN, TAG, `setDownloadDelegate failed: ${(e as Error).message}`)
             }
             // === CONFIG 1: Set Chrome Android UA ===
             // MUST be done BEFORE loadUrl. The UA must remain consistent for the
             // entire session — changing UA mid-session triggers CF re-challenge.
             try {
               this.webController.setCustomUserAgent(this.CF_COMPAT_UA)
               const verifyUA: string = this.webController.getUserAgent()
               hilog.info(DOMAIN, TAG, `onControllerAttached: UA set to Chrome Android (${verifyUA.length} chars)`)
               hilog.info(DOMAIN, TAG, `onControllerAttached: UA startsWith="Mozilla/5.0 (Linux"=${verifyUA.startsWith('Mozilla/5.0 (Linux')}`)
             } catch (e) {
               hilog.error(DOMAIN, TAG, `UA setup failed: ${(e as Error).message}`)
             }
             // === Verify incognito mode ===
             try {
               const isIncognito: boolean = this.webController.isIncognitoMode()
               hilog.info(DOMAIN, TAG, `onControllerAttached: isIncognitoMode=${isIncognito}`)
             } catch (e) {
               hilog.warn(DOMAIN, TAG, `isIncognitoMode check failed: ${(e as Error).message}`)
             }
             // Now load the URL with the correct UA already set
             if (this.initialUrl.length > 0) {
               const targetUrl: string = this.normalizeNavigableUrl(this.initialUrl)
               if (targetUrl.length === 0) {
                 this.pageLoadError = true
                 return
               }
               this.currentUrl = targetUrl
               try {
                 this.webController.loadUrl(targetUrl)
                 hilog.info(DOMAIN, TAG, `onControllerAttached: loaded ${targetUrl}`)
               } catch (e) {
                 hilog.error(DOMAIN, TAG, `onControllerAttached loadUrl failed: ${(e as Error).message}`)
               }
             }
           })
           // === CONFIG 3: Handle CF new window requests (blob: URLs) ===
           // CF challenge opens blob:https://challenges.cloudflare.com/<uuid> in new
           // windows. Without onWindowNew handler, the system tries to find an app to
           // handle the blob: URL → "找不到打开应用" error.
           .onWindowNew((event: OnWindowNewEvent) => {
             if (this.disposed) {
               return
             }
             hilog.info(DOMAIN, TAG, `onWindowNew: targetUrl=${event.targetUrl}`)
             // Cloudflare challenges open blob: URLs in new windows — those
             // need the popup with a real new-window controller. Everything
             // else (CNKI articles, publisher links) opens via window.open
             // and must COVER THIS PAGE instead: opening them in a popup
             // trapped articles inside a floating panel and broke imports.
             // Both branches must attach a controller to the new window —
             // an unattached new window wedges its render process and swallows
             // all subsequent navigations in the whole WebView.
             const isBlobChallenge: boolean = event.targetUrl.startsWith('blob:')
             if (this.cfPopupController !== null) {
               this.cfPopupController.close()
             }
             const popController: webview.WebviewController = new webview.WebviewController()
             // Normal links still need a controller attached to satisfy the
             // engine, but the holder dialog renders 1x1 px transparent at the
             // screen corner instead of an 80%-height white panel.
             this.cfPopupController = new CustomDialogController({
               builder: CfChallengePopup({
                 innerController: popController,
                 fullSize: isBlobChallenge
               }),
               isModal: false
             })
             this.cfPopupController.open()
             event.handler.setWebController(popController)
             if (isBlobChallenge) {
               // Cloudflare challenge: runs inside the popup by design.
               hilog.info(DOMAIN, TAG, 'onWindowNew: blob challenge in popup')
             } else {
               // Normal link (CNKI articles etc.): cover this page with the
               // target URL, then dismiss the invisible holder.
               this.cancelPdfNavigation()
               this.webController.loadUrl(event.targetUrl)
               setTimeout((): void => {
                 try {
                   if (this.cfPopupController !== null) {
                     this.cfPopupController.close()
                     this.cfPopupController = null
                   }
                 } catch (_e) {
                 }
               }, 500)
             }
           })
           // Script dialogs are cancelled instead of being silently trusted.
           .onAlert((event: OnAlertEvent) => {
             hilog.info(DOMAIN, TAG, `onAlert: ${event.message}`)
             event.result.handleCancel()
             return true
           })
           .onConfirm((event: OnConfirmEvent) => {
             hilog.info(DOMAIN, TAG, `onConfirm: ${event.message}`)
             event.result.handleCancel()
             return true
           })
           .onPrompt((event: OnPromptEvent) => {
             hilog.info(DOMAIN, TAG, `onPrompt: ${event.message}`)
             event.result.handleCancel()
             return true
           })
            .onOverrideUrlLoading((request: WebResourceRequest): boolean => {
              if (request.isMainFrame() && request.isRequestGesture() && !request.isRedirect() &&
                request.getRequestUrl() !== this.fetchPdfUrl) this.cancelPdfNavigation()
              return false
            })
            .onRefreshAccessedHistory((event: OnRefreshAccessedHistoryEvent) => {
              // Embedded ads and sign-in frames also navigate while the
              // top-level article is downloading. Only the main frame owns the tab.
              if (this.disposed || !event || event.isMainFrame === false || !event.url || event.url === this.currentUrl ||
                this.placeholderEvent(event.url)) return
              this.currentUrl = event.url
              if (this.onUrlChanged !== null) this.onUrlChanged(event.url)
            })
            .onPageBegin((event: OnPageBeginEvent) => {
              if (this.disposed) {
                return
              }
             this.pageLoadError = false
             this.messagePortGeneration++
             this.messagePortSetup = null
             this.closeMessagePorts()
             // Whole-page translation reset (FR-006, plan.md Decision 7): a
             // new document invalidates the in-page session — bump the
             // generation so in-flight translation loops abort (the JS-side
             // window.__ct* state dies with the old document naturally) and
             // reset the instance phase to the original-text baseline.
             this.translateGeneration++
             this.pageTranslateSession++
             this.pageTranslator.attachGeneration(this.translateGeneration)
             this.pageTranslationState = 'none'
             this.ctxMenuVisible = false
             if (event) {
              this.currentUrl = event.url
              if (this.onUrlChanged !== null) {
                this.onUrlChanged(event.url)
              }
              hilog.info(DOMAIN, TAG, `onPageBegin: ${event.url}`)
              // Log Cookie state for CF debugging — cf_clearance Cookie presence
              // indicates whether CF verification has completed previously
              try {
                const cookies: string = webview.WebCookieManager.fetchCookieSync(event.url)
                if (cookies.length > 0) {
                  const hasCfClearance: boolean = cookies.indexOf('cf_clearance') >= 0
                  hilog.info(DOMAIN, TAG, `onPageBegin: cookies present, cf_clearance=${hasCfClearance}`)
                } else {
                  hilog.info(DOMAIN, TAG, 'onPageBegin: no cookies for this URL')
                }
              } catch (e) {
                hilog.warn(DOMAIN, TAG, `onPageBegin: fetchCookieSync failed: ${(e as Error).message}`)
              }
            }
          })
            .onPageEnd((event: OnPageEndEvent) => {
              if (this.disposed || (event && this.placeholderEvent(event.url))) {
                return
              }
              if (event) {
                this.currentUrl = event.url
                // Hide the CNKI "研学 Mate" promo panel after the page loads.
                // (javaScriptOnDocumentStart injection black-screened the
                // whole WebView on this build, so injection happens here.)
                if (event.url.toLowerCase().indexOf('cnki') >= 0) {
                  try {
                    this.webController.runJavaScript(CNKI_HIDE_WIDGET_SCRIPT)
                  } catch (_hideError) {
                  }
                }
                // Re-enable selection/copy on anti-copy sites (CNKI etc.).
                // javaScriptOnDocumentStart black-screens this build, so —
                // same as the CNKI script — injection happens at onPageEnd.
                try {
                  this.webController.runJavaScript(SELECTION_UNLOCK_SCRIPT)
                } catch (_unlockError) {
                }
                if (this.onUrlChanged !== null) {
                  this.onUrlChanged(event.url)
                }
                hilog.info(DOMAIN, TAG, `onPageEnd: ${event.url}`)
              }
              // Clear PDF fetch navigation flag — the page has loaded
              this.isPdfFetchNavigating = false

              // Redirects also replace the document. Bind its port before
              // startDownload can fail synchronously and fall back to JS.
              this.messagePortSetup = this.initMessagePorts()
              // === Phase 2 of two-phase PDF download ===
              // After loadUrl() navigates to the PDF URL, WebView may go through
              // multiple page loads: CF challenge → redirect → final CDN PDF.
              // We only call startDownload() when the final URL looks like a PDF.
              // If the page hasn't reached the PDF URL yet, we keep waiting.
              if (this.isAwaitingPdfRedirect) {
                const finalUrl: string = event ? event.url : ''
                // Check if the redirected URL looks like a PDF (CDN URL with .pdf or known PDF patterns)
                const isPdfLikeUrl: boolean = finalUrl.indexOf('.pdf') >= 0 ||
                  finalUrl.indexOf('sciencedirectassets') >= 0 ||
                  finalUrl.indexOf('els-cdn') >= 0 ||
                  finalUrl.indexOf('elpub') >= 0 ||
                  (finalUrl.indexOf('/pdf/') >= 0 && finalUrl.indexOf('pdfft') < 0)

                if (isPdfLikeUrl && this.isFetchingPdf) {
                  this.isAwaitingPdfRedirect = false
                  hilog.info(DOMAIN, TAG, `onPageEnd: Phase 2 — startDownload on final CDN URL: ${finalUrl}`)
                  try {
                    this.webController.startDownload(finalUrl)
                    hilog.info(DOMAIN, TAG, `onPageEnd: startDownload called for ${finalUrl}`)
                  } catch (e) {
                    hilog.error(DOMAIN, TAG, `onPageEnd: startDownload failed: ${(e as Error).message}`)
                    // Last resort: try JS fetch on the final URL
                    const context2: common.UIAbilityContext | undefined = AppStorage.get<common.UIAbilityContext>('abilityContext')
                    if (context2) {
                      this.fetchPdfViaBridge(finalUrl, context2)
                    } else {
                      this.failPdfFetch(`startDownload failed on redirected URL: ${(e as Error).message}`)
                    }
                  }
                  return // Don't run prepareWebsiteImport on the PDF page
                } else {
                  // Not a PDF URL yet — CF challenge page or intermediate redirect.
                  // Keep waiting for the next onPageEnd.
                  hilog.info(DOMAIN, TAG, `onPageEnd: Phase 1 — still waiting for PDF URL, current=${finalUrl}`)
                  // Don't reset isPdfFetchNavigating — keep blocking prepareWebsiteImport
                  this.isPdfFetchNavigating = true
                  return
                }
              }

              this.updateNavigationState()
              this.refreshPageTitle()
            })
          .onErrorReceive((event: OnErrorReceiveEvent) => {
            if (this.disposed) {
              return
            }
            if (event) {
              const isMain: boolean = event.request.isMainFrame()
              hilog.error(DOMAIN, TAG, `onErrorReceive: code=${event.error.getErrorCode()}, isMainFrame=${isMain}`)
              if (isMain) {
                this.cancelPdfNavigation()
                this.pageLoadError = true
              }
            }
            this.isLoading = false
          })
          .onHttpErrorReceive((event: OnHttpErrorReceiveEvent) => {
            if (!this.disposed && event && event.request.isMainFrame()) {
              const code: number = event.response.getResponseCode()
              // A 403 or 503 may still resolve through the page challenge.
              if (code === 404 || code === 410) this.cancelPdfNavigation()
            }
          })
          .onSslErrorEventReceive((event: OnSslErrorEventReceiveEvent) => {
            if (event) {
              hilog.warn(DOMAIN, TAG, `onSslErrorEvent: ${event.error}`)
              event.handler.handleCancel()
            }
          })
          .onProgressChange((event: OnProgressChangeEvent) => {
            if (this.disposed) {
              return
            }
            if (event) {
              this.isLoading = event.newProgress < 100
            }
          })
            // Browser content right-click translation (browser-translate):
            // mouse right-click and touch long-press are equivalent; the
            // native menu is replaced by the app-drawn inline floating menu.
            .onContextMenuShow((event: OnContextMenuShowEvent) => {
              this.handleBrowserContextMenu(event)
              return true
            })

        if (this.pageLoadError) {
          Column({ space: 10 }) {
            Text($r('app.string.empty_page_load_failed'))
              .fontSize(this.ui.heading)
              .fontWeight(FontWeight.Medium)
          .fontColor(this.fontPrimary)
            Text(this.currentUrl)
              .fontSize(this.ui.caption)
              .fontColor(this.fontSecondary)
              .maxLines(2)
              .textAlign(TextAlign.Center)
            Button($r('app.string.btn_reload'))
              .fontSize(this.ui.secondary)
              .height(32)
              .onClick(() => {
                this.pageLoadError = false
                this.navigateToUrl(this.currentUrl)
              })
          }
          .width('100%')
          .height('100%')
          .justifyContent(FlexAlign.Center)
          .alignItems(HorizontalAlign.Center)
           .backgroundColor(this.cardBackground)
            .padding(24)
        }

        if (this.ctxMenuVisible) {
          // Inline overlay instead of bindPopup: the popup manager on some
          // builds silently drops show requests and leaves stale hit-test
          // layers behind (PdfReaderView precedent, plan.md Decision 2).
          // Full-screen transparent layer dismisses the menu on outside click.
          Column()
            .width('100%')
            .height('100%')
            .onClick(() => {
              this.closeBrowserContextMenu()
            })
          Column() {
            this.browserContextMenuBuilder()
          }
          .position({ x: this.ctxMenuX, y: this.ctxMenuY })
          .constraintSize({ maxWidth: Math.max(1, this.webAreaWidth - 6),
            maxHeight: Math.max(1, this.webAreaHeight - 6) })
          .onAreaChange((_old: Area, area: Area) => {
            this.menuWidth = Number(area.width)
            this.menuHeight = Number(area.height)
            this.positionBrowserMenu()
          })
          .backgroundColor(this.componentBackground)
          .borderRadius(10)
          .border({ width: 1, color: this.dividerColor })
          .shadow({ radius: 12, color: 'rgba(0,0,0,0.18)' })
          .padding(6)
        }
      }
      .layoutWeight(1)
      .width('100%')
      .onAreaChange((_old: Area, area: Area) => {
        this.webAreaWidth = Number(area.width)
        this.webAreaHeight = Number(area.height)
        this.positionBrowserMenu()
      })
    }
    .width('100%')
    .height('100%')
    .backgroundColor(this.componentBackground)
    .onAreaChange((_oldArea: Area, newArea: Area) => {
      if (typeof newArea.width === 'number' && this.browserViewportWidth !== newArea.width) {
        this.browserViewportWidth = newArea.width
      }
    })
  }

  private navigateToUrl(url: string): void {
    const targetUrl: string = this.normalizeNavigableUrl(url)
    if (targetUrl.length === 0) {
      this.pageLoadError = true
      return
    }
    this.cancelPdfNavigation()
    this.currentUrl = targetUrl
    try {
      this.webController.loadUrl(targetUrl)
    } catch (e) {
      hilog.error(DOMAIN, TAG, `loadUrl failed: ${(e as Error).message}`)
    }
  }

  private normalizeNavigableUrl(url: string): string {
    const trimmed: string = url.trim()
    if (trimmed.length === 0) {
      return ''
    }
    if (trimmed.startsWith('https://') || trimmed.startsWith('http://')) {
      return trimmed
    }
    if (trimmed.indexOf('://') >= 0 || trimmed.startsWith('javascript:') ||
      trimmed.startsWith('data:') || trimmed.startsWith('file:')) {
      return ''
    }
    return 'https://' + trimmed
  }

  private updateNavigationState(): void {
    try {
      this.canGoBack = this.webController.accessBackward()
      this.canGoForward = this.webController.accessForward()
    } catch (e) {
      hilog.error(DOMAIN, TAG, `updateNavigationState failed: ${(e as Error).message}`)
    }
  }

  /** Reads document.title from the loaded page and fires onTitleChanged.
   * Same source as the address-bar sync (onPageEnd) so title and URL move together. */
  refreshPageTitle(): void {
    if (this.disposed) {
      return
    }
    try {
      this.webController.runJavaScript('document.title').then((value: string): void => {
        // runJavaScript serializes JS string return values wrapped in double
        // quotes and returns the string 'null' for JS null/undefined.
        let title: string = value === 'null' ? '' : value
        if (title.length >= 2 && title.startsWith('"') && title.endsWith('"')) {
          title = title.substring(1, title.length - 1)
        }
        title = title.trim()
        if (title.length > 0 && title !== this.pageTitle) {
          this.pageTitle = title
          if (this.onTitleChanged !== null) {
            this.onTitleChanged(title)
          }
        }
      }).catch((e: Error): void => {
        hilog.warn(DOMAIN, TAG, `refreshPageTitle failed: ${e.message}`)
      })
    } catch (e) {
      hilog.warn(DOMAIN, TAG, `refreshPageTitle: runJavaScript failed: ${(e as Error).message}`)
    }
  }

  getCurrentUrl(): string {
    return this.currentUrl
  }
}

/**
 * Popup dialog for Cloudflare challenge new-window requests.
 * CF challenge opens blob:https://challenges.cloudflare.com/<uuid> in new windows.
 * Without this handler, the system shows "找不到打开的应用" error.
 * The inner Web component uses multiWindowAccess(false) to prevent recursive popups.
 */
@CustomDialog
struct CfChallengePopup {
  @StorageProp('foldInsets') fold: FoldInsets = new FoldInsets()
  controller?: CustomDialogController
  innerController: webview.WebviewController = new webview.WebviewController()
  /** true = visible CF challenge panel; false = invisible transitional holder. */
  fullSize: boolean = true

  aboutToDisappear(): void {
    try {
      this.innerController.stop()
    } catch (_e) {
    }
  }

  build() {
    Column() {
      Web({ src: '', controller: this.innerController })
        .javaScriptAccess(true)
        .domStorageAccess(true)
        .databaseAccess(false)
        .fileAccess(false)
        .geolocationAccess(false)
        .mixedMode(MixedMode.None)
        .multiWindowAccess(false)
        .onWindowExit(() => {
          if (this.controller) {
            this.controller.close()
          }
        })
        .onAlert((event: OnAlertEvent) => {
          event.result.handleCancel()
          return true
        })
        .onConfirm((event: OnConfirmEvent) => {
          event.result.handleCancel()
          return true
        })
        .onPrompt((event: OnPromptEvent) => {
          event.result.handleCancel()
          return true
        })
        .onSslErrorEventReceive((event: OnSslErrorEventReceiveEvent) => {
          if (event) {
            event.handler.handleCancel()
          }
        })
    }
    .width(this.fullSize ? '100%' : 1)
    .height(this.fullSize ? (this.fold.top || this.fold.bottom ? '100%' : '80%') : 1)
    .padding({ left: this.fullSize ? this.fold.left : 0, top: this.fullSize ? this.fold.top : 0,
      right: this.fullSize ? this.fold.right : 0, bottom: this.fullSize ? this.fold.bottom : 0 })
    .opacity(this.fullSize ? 1 : 0)
    .backgroundColor(Color.Transparent)
  }
}
