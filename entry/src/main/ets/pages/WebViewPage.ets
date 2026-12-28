import { LayoutMetrics } from '../utils/LayoutMetrics'
import { webview } from '@kit.ArkWeb'
import { WebViewParams } from '../model/WebViewParams'
import { PdfFetchBridge } from '../services/PdfFetchBridge'
import { PdfExtractor } from '../services/PdfExtractor'
import { PdfUrlExtractor } from '../services/PdfUrlExtractor'
import { SmartImportService } from '../services/SmartImportService'
import { hilog } from '@kit.PerformanceAnalysisKit'
import { SmartImportDialog } from '../components/SmartImportDialog'

const DOMAIN: number = 0xA000
const TAG: string = 'WebViewPage'

@Component
struct WebViewPage {
  @StorageProp('layoutMetrics') ui: LayoutMetrics = new LayoutMetrics()
  @State currentUrl: string = ''
  @State canGoBack: boolean = false
  @State canGoForward: boolean = false
  @State isLoading: boolean = false
  @State isFetchingPdf: boolean = false
  @State pageLoadError: boolean = false
  @StorageLink('pdfFetchResult') @Watch('onPdfFetchResultChanged') pdfFetchResult: string = ''
  @StorageLink('fetchPdfUrl') fetchPdfUrl: string = ''
  @StorageLink('fetchPdfHexId') fetchPdfHexId: string = ''
  @State fetchPdfTrigger: number = 0
  @StorageLink('themeFontPrimary') fontPrimary: string = ''
  @StorageLink('themeFontDisabled') fontDisabled: string = ''
  @StorageLink('themeInputBackground') inputBackground: string = ''
  @StorageLink('themeFontOnBrand') fontOnBrand: string = ''
  @StorageLink('themeBrandPrimary') brandPrimary: string = ''
  @StorageLink('themeCardBackground') cardBackground: string = ''
  @StorageLink('themeDividerColor') dividerColor: string = ''
  @StorageLink('themeFontSecondary') fontSecondary: string = ''

  private url: string = ''
  private controller: webview.WebviewController = new webview.WebviewController()
  private pdfFetchBridge: PdfFetchBridge = new PdfFetchBridge()
  private pdfFetchCompletionHandled: boolean = false
  private controllerAttached: boolean = false
  private messagePorts: webview.WebMessagePort[] = []
  private h5PortReady: boolean = false
  private messagePortGeneration: number = 0
  private disposed: boolean = false
  private cfPopupController: CustomDialogController | null = null
  // Chrome Android UA — verified by LinysBrowser_NEXT Issue #70 to pass CF Turnstile
  // Desktop UA: publisher sites (CNKI) redirect mobile UAs to their mobile
  // portals, where the import extractors do not match. Default to desktop.
  private readonly CF_COMPAT_UA: string =
    'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 ' +
    '(KHTML, like Gecko) Chrome/130.0.0.0 Safari/537.36'

  private smartImportController: CustomDialogController | null = null

  onBackPress(): boolean {
    try {
      if (!this.controller.accessBackward()) return false
      this.controller.backward()
      return true
    } catch (_) {
      return false
    }
  }

  aboutToAppear(): void {
    this.disposed = false
    const params: WebViewParams = this.getUIContext().getRouter().getParams() as WebViewParams
    if (params !== null && params !== undefined) {
      this.url = params.url
      this.currentUrl = params.url
    }
    // === Cookie configuration BEFORE Web component loads ===
    try {
      webview.WebCookieManager.putAcceptCookieEnabled(true)
      webview.WebCookieManager.putAcceptThirdPartyCookieEnabled(true)
      hilog.info(DOMAIN, TAG, 'aboutToAppear: cookies + third-party cookies enabled')
    } catch (e) {
      hilog.error(DOMAIN, TAG, `aboutToAppear Cookie setup failed: ${(e as Error).message}`)
    }
    this.pdfFetchBridge.onTransferComplete = (filePath: string, hexId: string): void => {
      this.completePdfFetch(filePath, hexId)
    }
    this.pdfFetchBridge.onTransferError = (message: string): void => {
      this.failPdfFetch(message)
    }
  }

  aboutToDisappear(): void {
    this.disposed = true
    this.messagePortGeneration++
    this.closeMessagePorts()
    this.pdfFetchBridge.reset()
    if (this.cfPopupController !== null) {
      this.cfPopupController.close()
      this.cfPopupController = null
    }
    try {
      this.controller.stop()
    } catch (_e) {
    }
    this.controllerAttached = false
    this.isFetchingPdf = false
  }

  private onPdfFetchResultChanged(): void {
    if (this.pdfFetchResult.length === 0) {
      return
    }
    const result: string = this.pdfFetchResult
    this.pdfFetchResult = ''
    AppStorage.setOrCreate<string>('pdfFetchResult', '')

    if (result.indexOf('complete:') === 0) {
      const payload: string = result.substring('complete:'.length)
      const separatorIndex: number = payload.lastIndexOf(':')
      const filePath: string = separatorIndex > 0 ? payload.substring(0, separatorIndex) : payload
      const hexId: string = separatorIndex > 0 ? payload.substring(separatorIndex + 1) : this.fetchPdfHexId
      this.completePdfFetch(filePath, hexId)
    } else if (result === 'error') {
      this.failPdfFetch($r('app.string.err_pdf_download_failed'))
    }
  }

  private completePdfFetch(filePath: string, hexId: string): void {
    if (this.disposed || this.pdfFetchCompletionHandled) {
      return
    }
    this.pdfFetchCompletionHandled = true
    this.isFetchingPdf = false
    hilog.info(DOMAIN, TAG, `completePdfFetch: ${filePath}`)
  }

  private failPdfFetch(message: ResourceStr): void {
    if (this.disposed || this.pdfFetchCompletionHandled) {
      return
    }
    this.pdfFetchCompletionHandled = true
    this.isFetchingPdf = false
    if (typeof message === 'string') {
      hilog.error(DOMAIN, TAG, `failPdfFetch: ${message}`)
    } else {
      hilog.error(DOMAIN, TAG, 'failPdfFetch: PDF download failed')
    }
  }

  /** Capture publisher metadata and open SmartImportDialog */
  private async prepareImport(): Promise<void> {
    // Step 1: Capture enhanced metadata (20+ citation_* fields + itemType inference)
    // IMPORTANT: Use single quotes for JS strings to avoid runJavaScript double-quote wrapping issues.
    const script: string =
      '(function(){' +
      'function one(name){var n=document.querySelector(\'meta[name="\'+name+\'"],meta[property="\'+name+\'"]\');return n?(n.content||""):"";}' +
      'function many(name){return Array.from(document.querySelectorAll(\'meta[name="\'+name+\'"]\')).map(function(n){return n.content||"";}).filter(Boolean);}' +
      'var ieee=(window.xplGlobal&&window.xplGlobal.document&&window.xplGlobal.document.metadata)||{};' +
      'var authors=many("citation_author");' +
      'if(!authors.length&&Array.isArray(ieee.authors)){authors=ieee.authors.map(function(a){return a.name||a.fullName||"";}).filter(Boolean);}' +
      // Infer item type from meta tags
      'function inferType(){' +
      '  if(one("citation_dissertation_institution"))return "thesis";' +
      '  if(one("citation_technical_report_institution"))return "report";' +
      '  if(one("citation_book_title"))return "bookSection";' +
      '  if(one("citation_conference_title"))return "conferencePaper";' +
      '  return "journalArticle";' +
      '}' +
      'return JSON.stringify({' +
      'sourceUrl:location.href,' +
      'title:one("citation_title")||one("dc.title")||ieee.title||ieee.documentTitle||"",' +
      'doi:one("citation_doi")||one("dc.identifier")||ieee.doi||"",' +
      'authors:authors.join("; "),' +
      'journal:one("citation_journal_title")||one("citation_conference_title")||ieee.publicationTitle||"",' +
      'publicationDate:one("citation_publication_date")||one("citation_date")||String(ieee.publicationYear||""),' +
      'abstractText:one("citation_abstract")||one("description")||ieee.abstract||"",' +
      'volume:one("citation_volume"),' +
      'issue:one("citation_issue"),' +
      'firstPage:one("citation_firstpage"),' +
      'lastPage:one("citation_lastpage"),' +
      'issn:one("citation_issn"),' +
      'isbn:one("citation_isbn"),' +
      'publisher:one("citation_publisher"),' +
      'language:one("citation_language"),' +
      'keywords:one("citation_keywords"),' +
      'pmid:one("citation_pmid"),' +
      'pii:one("citation_pii"),' +
      'itemType:inferType(),' +
      'pdfUrl:""' +
      '});' +
      '})()'
    let metadataJson: string = ''
    try {
      const rawMeta: string = await this.controller.runJavaScript(script)
      // runJavaScript wraps JS string return values in quotes and escapes internal quotes.
      // Strip outer quotes and unescape \" → "
      if (rawMeta.length >= 2 && rawMeta.charAt(0) === '"' && rawMeta.charAt(rawMeta.length - 1) === '"') {
        metadataJson = rawMeta.substring(1, rawMeta.length - 1)
        metadataJson = metadataJson.replace(/\\"/g, '"')
      } else {
        metadataJson = rawMeta
      }
      if (metadataJson === 'null' || metadataJson === 'undefined') {
        metadataJson = ''
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, `prepareImport metadata capture failed: ${(e as Error).message}`)
    }

    // Step 2: Use PdfUrlExtractor for per-site PDF URL extraction
    let pdfUrl: string = ''
    try {
      pdfUrl = await PdfUrlExtractor.extractFromCurrentPage(this.currentUrl, this.controller)
      hilog.info(DOMAIN, TAG, `prepareImport: PdfUrlExtractor returned: ${pdfUrl.length > 0 ? pdfUrl : '(empty)'}`)
    } catch (e) {
      hilog.warn(DOMAIN, TAG, `prepareImport PdfUrlExtractor failed: ${(e as Error).message}`)
    }

    // Step 3: Merge pdfUrl into metadata
    if (pdfUrl.length > 0 && metadataJson.length > 0) {
      try {
        const obj: Record<string, string> = SmartImportService.parseSimpleJson(metadataJson)
        obj['pdfUrl'] = pdfUrl
        metadataJson = SmartImportService.stringifySimpleJson(obj)
      } catch (_e) {
        hilog.warn(DOMAIN, TAG, 'prepareImport: metadata merge failed, pdfUrl not attached')
      }
    }

    AppStorage.setOrCreate<string>('smartImportBrowserMetadata', metadataJson)
    if (pdfUrl.length > 0) {
      AppStorage.setOrCreate<string>('smartImportWebViewPdfUrl', pdfUrl)
    }
    const url: string = this.currentUrl
    AppStorage.setOrCreate<string>('smartImportDoi', url)
    AppStorage.setOrCreate<number>('smartImportCollectionId', 0)
    AppStorage.setOrCreate<string>('smartImportFromWebsite', 'true')
    hilog.info(DOMAIN, TAG, `prepareImport: captured metadata, pdfUrl=${pdfUrl.length > 0 ? pdfUrl : '(none)'}`)
    this.smartImportController = new CustomDialogController({
      builder: SmartImportDialog({
        onImported: (_articleId: number, _hexId: string): void => {}
      }),
      alignment: this.ui.compactWindow ? DialogAlignment.Bottom : DialogAlignment.Center,
      customStyle: true
    })
    this.smartImportController.open()
  }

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
        '      }' +
        '    }' +
        '  });' +
        '  return "listener_set";' +
        '})()'

      let setupResult: string = ''
      try {
        setupResult = await this.controller.runJavaScript(setupScript)
        hilog.info(DOMAIN, TAG, `initMessagePorts: listener setup result=${setupResult}`)
      } catch (e) {
        hilog.error(DOMAIN, TAG, `initMessagePorts: listener setup failed: ${(e as Error).message}`)
        return
      }

      if (this.disposed || generation !== this.messagePortGeneration) {
        return
      }
      const ports: webview.WebMessagePort[] = this.controller.createWebMessagePorts()
      if (ports.length >= 2) {
        ports[1].onMessageEvent((result: webview.WebMessage) => {
          if (this.disposed || generation !== this.messagePortGeneration) {
            return
          }
          this.handleH5Message(result)
        })
        this.controller.postMessage('__init_port__', [ports[0]], '*')
        if (this.disposed || generation !== this.messagePortGeneration) {
          this.closePorts(ports)
          return
        }
        this.messagePorts = ports
        this.h5PortReady = true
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
        this.pdfFetchBridge.sendPdfChunk(sessionId, chunkIndex, totalChunks, data)
      } else if (msgType === 'result') {
        const sessionId: string = obj['sessionId'] ?? ''
        const status: string = obj['status'] ?? ''
        const message: string = obj['message'] ?? ''
        this.pdfFetchBridge.notifyFetchResult(sessionId, status, message)
      } else {
        hilog.warn(DOMAIN, TAG, `handleH5Message: unknown type "${msgType}"`)
      }
    } catch (e) {
      hilog.error(DOMAIN, TAG, `handleH5Message parse error: ${(e as Error).message}`)
    }
  }

  private navigateToUrl(url: string): void {
    if (url.length === 0) {
      return
    }
    let targetUrl: string = url
    if (!targetUrl.startsWith('http://') && !targetUrl.startsWith('https://')) {
      targetUrl = 'https://' + targetUrl
      this.currentUrl = targetUrl
    }
    try {
      this.controller.loadUrl(targetUrl)
    } catch (e) {
      hilog.error(DOMAIN, TAG, `loadUrl failed: ${(e as Error).message}`)
    }
  }

  private updateNavigationState(): void {
    try {
      this.canGoBack = this.controller.accessBackward()
      this.canGoForward = this.controller.accessForward()
    } catch (e) {
      hilog.error(DOMAIN, TAG, `updateNavigationState failed: ${(e as Error).message}`)
    }
  }

  build() {
    Column() {
      Row() {
        Text('\u2190')
          .fontSize(18)
          .fontColor(this.canGoBack ? this.fontPrimary : this.fontDisabled)
          .padding({ left: 8, right: 8, top: 4, bottom: 4 })
          .onClick(() => {
            if (this.canGoBack) {
              try {
                this.controller.backward()
              } catch (e) {
                hilog.error(DOMAIN, TAG, `backward failed: ${(e as Error).message}`)
              }
            }
          })

        Text('\u2192')
          .fontSize(18)
          .fontColor(this.canGoForward ? this.fontPrimary : this.fontDisabled)
          .padding({ left: 8, right: 8, top: 4, bottom: 4 })
          .onClick(() => {
            if (this.canGoForward) {
              try {
                this.controller.forward()
              } catch (e) {
                hilog.error(DOMAIN, TAG, `forward failed: ${(e as Error).message}`)
              }
            }
          })

        Text('\u21BB')
          .fontSize(18)
          .fontColor(this.fontPrimary)
          .padding({ left: 8, right: 8, top: 4, bottom: 4 })
          .onClick(() => {
            try {
              this.controller.refresh()
            } catch (e) {
              hilog.error(DOMAIN, TAG, `refresh failed: ${(e as Error).message}`)
            }
          })

         TextInput({ text: this.currentUrl, placeholder: $r('app.string.ph_enter_url') })
          .fontSize(this.ui.secondary)
          .layoutWeight(1)
          .height(this.ui.control)
          .borderRadius(6)
          .backgroundColor(this.inputBackground)
          .onChange((value: string) => {
            this.currentUrl = value
          })
          .onSubmit(() => {
            this.navigateToUrl(this.currentUrl)
          })
          .margin({ left: 8, right: 8 })

         Button(this.isFetchingPdf ? $r('app.string.btn_download') : $r('app.string.btn_import'))
          .fontSize(this.ui.secondary)
          .height(this.ui.control)
          .padding({ left: 12, right: 12 })
          .backgroundColor(this.isFetchingPdf ? this.fontDisabled : this.brandPrimary)
           .fontColor(this.fontOnBrand)
          .borderRadius(6)
          .enabled(!this.isFetchingPdf)
          .onClick(() => {
            this.prepareImport()
          })

        if (this.isLoading || this.isFetchingPdf) {
          LoadingProgress()
            .width(20)
            .height(20)
            .margin({ left: 8 })
        }
      }
      .width('100%')
      .height(this.ui.toolbar)
      .padding({ left: 8, right: 8 })
      .alignItems(VerticalAlign.Center)
      .backgroundColor(this.cardBackground)
      .border({ width: { bottom: 1 }, color: this.dividerColor })

      Stack({ alignContent: Alignment.Center }) {
        // src='' — load URL AFTER setCustomUserAgent in onControllerAttached
        Web({ src: '', controller: this.controller, incognitoMode: false })
          .width('100%')
          .height('100%')
          // === Cloudflare-compatible WebView configuration ===
          // ROOT CAUSE: ArkWeb default UA contains "ArkWeb/<version>" → NOT in CF's
          // browser whitelist → infinite verification loop.
          // Fix: Set Chrome Android UA in onControllerAttached before loadUrl.
          .javaScriptAccess(true)
          .domStorageAccess(true)
          .databaseAccess(true)
          .fileAccess(false)
          .imageAccess(true)
          .onlineImageAccess(true)
          .geolocationAccess(false)
          .mixedMode(MixedMode.None)
          .cacheMode(CacheMode.Default)
          .multiWindowAccess(true)
          .allowWindowOpenMethod(true)
          .onControllerAttached(() => {
            if (this.disposed) {
              return
            }
            this.controllerAttached = true
            // Set Chrome Android UA BEFORE loadUrl
            try {
              this.controller.setCustomUserAgent(this.CF_COMPAT_UA)
              const verifyUA: string = this.controller.getUserAgent()
              hilog.info(DOMAIN, TAG, `onControllerAttached: UA set to Chrome Android (${verifyUA.length} chars)`)
            } catch (e) {
              hilog.error(DOMAIN, TAG, `UA setup failed: ${(e as Error).message}`)
            }
            // Verify incognito mode
            try {
              const isIncognito: boolean = this.controller.isIncognitoMode()
              hilog.info(DOMAIN, TAG, `onControllerAttached: isIncognitoMode=${isIncognito}`)
            } catch (e) {
              hilog.warn(DOMAIN, TAG, `isIncognitoMode check failed: ${(e as Error).message}`)
            }
            // Load URL with correct UA already set
            if (this.url.length > 0) {
              this.currentUrl = this.url
              try {
                this.controller.loadUrl(this.url)
                hilog.info(DOMAIN, TAG, `onControllerAttached: loaded ${this.url}`)
              } catch (e) {
                hilog.error(DOMAIN, TAG, `onControllerAttached loadUrl failed: ${(e as Error).message}`)
              }
            }
          })
          // Handle CF new window requests (blob: challenge URLs)
          .onWindowNew((event: OnWindowNewEvent) => {
            if (this.disposed) {
              return
            }
            hilog.info(DOMAIN, TAG, `onWindowNew: targetUrl=${event.targetUrl}`)
            if (this.cfPopupController !== null) {
              this.cfPopupController.close()
            }
            const popController: webview.WebviewController = new webview.WebviewController()
            this.cfPopupController = new CustomDialogController({
              builder: WebViewPageCfPopup({ innerController: popController }),
              isModal: false
            })
            this.cfPopupController.open()
            event.handler.setWebController(popController)
          })
          // Handle JS dialogs — prevent blocking CF challenge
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
          .onPageBegin((event: OnPageBeginEvent) => {
            if (this.disposed) {
              return
            }
            this.pageLoadError = false
            if (event) {
              this.currentUrl = event.url
              hilog.info(DOMAIN, TAG, `onPageBegin: ${event.url}`)
              // Log Cookie state for CF debugging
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
            if (this.disposed) {
              return
            }
            if (event) {
              this.currentUrl = event.url
            }
            this.updateNavigationState()
            this.h5PortReady = false
            this.initMessagePorts()
          })
          .onErrorReceive((event: OnErrorReceiveEvent) => {
            if (this.disposed) {
              return
            }
            if (event) {
              const isMain: boolean = event.request.isMainFrame()
              hilog.error(DOMAIN, TAG, `onErrorReceive: code=${event.error.getErrorCode()}, isMainFrame=${isMain}`)
              if (isMain) {
                this.pageLoadError = true
              }
            }
            this.isLoading = false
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

        if (this.pageLoadError) {
          Column({ space: 10 }) {
             Text($r('app.string.empty_page_load_failed'))
              .fontSize(18)
              .fontWeight(FontWeight.Medium)
              .fontColor(this.fontPrimary)
            Text(this.currentUrl)
              .fontSize(this.ui.caption)
              .fontColor(this.fontSecondary)
              .maxLines(2)
              .textAlign(TextAlign.Center)
             Button($r('app.string.btn_reload'))
              .fontSize(this.ui.secondary)
              .height(this.ui.control)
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
      }
      .layoutWeight(1)
      .width('100%')
    }
     .width('100%')
     .height('100%')
   }
}

/** Popup dialog for Cloudflare challenge new-window requests. */
@CustomDialog
struct WebViewPageCfPopup {
  controller?: CustomDialogController
  innerController: webview.WebviewController = new webview.WebviewController()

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
    .width('100%')
    .height('80%')
  }
}
