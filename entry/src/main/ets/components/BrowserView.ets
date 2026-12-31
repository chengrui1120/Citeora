import { LayoutMetrics } from '../utils/LayoutMetrics'
import { BrowserImportRequest } from '../services/SmartImportService'
import { BrowserTab } from '../model/BrowserTab'
import { BrowserTabManager } from '../services/BrowserTabManager'
import { BrowserTabStrip } from './BrowserTabStrip'
import { WebViewBrowser } from './WebViewBrowser'
import { hilog } from '@kit.PerformanceAnalysisKit'

const DOMAIN: number = 0xA000
const TAG: string = 'BrowserView'

/** Browser-style multi-tab container for the websites workspace context:
 * a second-level tab strip on top + a content stack holding one
 * WebViewBrowser instance per keep-alive tab (active visible, others hidden)
 * plus the start-page body for tabs without a URL yet. */
@Component
export struct BrowserView {
  @StorageProp('layoutMetrics') ui: LayoutMetrics = new LayoutMetrics()
  @StorageLink('themeFontPrimary') fontPrimary: string = ''
  @StorageLink('themeFontSecondary') fontSecondary: string = ''
  @StorageLink('themeFontTertiary') fontTertiary: string = ''
  @StorageLink('themeInputBackground') inputBackground: string = ''
  @StorageLink('themeComponentBackground') componentBackground: string = ''
  @StorageLink('themeCardBackground') cardBackground: string = ''
  /** Forwarded from Index: PDF-fetch trigger (global channel, guarded by isActive). */
  @Prop fetchPdfTrigger: number = 0
  onImportClicked: ((request: BrowserImportRequest) => Promise<number>) | null = null
  onActiveTabUrlChanged: ((url: string) => void) | null = null
  onPdfFetchComplete: ((filePath: string, hexId: string, articleId: number, request: BrowserImportRequest | null) => void) | null = null
  onPdfFetchError: ((message: string) => void) | null = null

  /** Full tab list (drives the strip). */
  @State tabs: Array<BrowserTab> = []
  /** Alive tabs only (drives the content ForEach — eviction removes the key
   * and unmounts the WebViewBrowser instance). */
  @State renderedTabs: Array<BrowserTab> = []
  @State activeId: string = ''

  /** URL each mounted WebViewBrowser instance was created with. Re-renders
   * re-read this record so instance mounts never reload a kept-alive tab,
   * while evicted tabs reload their current URL on re-mount. */
  private mountedInitialUrls: Map<string, string> = new Map()
  /** Start-page address input text per tab. */
  private startInputs: Map<string, string> = new Map()
  private detachTabs?: () => void

  aboutToAppear(): void {
    this.detachTabs = BrowserTabManager.setCallbacks(
      (): void => { this.refreshFromManager() },
      (): void => { this.refreshFromManager() }
    )
    // Defensive: never render an empty session (e.g. init failed to restore).
    if (BrowserTabManager.getTabs().length === 0) {
      BrowserTabManager.newBlankTab()
    }
    this.refreshFromManager()
    hilog.info(DOMAIN, TAG,
      `aboutToAppear: tabs=${this.tabs.length}, rendered=${this.renderedTabs.length}, active=${this.activeId}`)
  }

  aboutToDisappear(): void {
    this.detachTabs?.()
    this.detachTabs = undefined
    hilog.info(DOMAIN, TAG, 'aboutToDisappear: manager callbacks released')
  }

  /** Pulls the latest session state into the render state. Manager callbacks
   * (array reassignment + stable ForEach keys) are the refresh trigger. */
  private refreshFromManager(): void {
    const all: Array<BrowserTab> = BrowserTabManager.getTabs()
    const liveIds: Set<string> = new Set<string>()
    const renderedIds: Set<string> = new Set<string>()
    for (let i = 0; i < all.length; i++) {
      liveIds.add(all[i].id)
      if (all[i].alive) {
        renderedIds.add(all[i].id)
      }
    }
    // Drop records of closed tabs.
    this.startInputs.forEach((_value: string, id: string): void => {
      if (!liveIds.has(id)) {
        this.startInputs.delete(id)
      }
    })
    // Drop mount records of unmounted (evicted or closed) tabs, and record
    // the URL at mount time for newly mounted tabs. A start page that gains
    // its URL (first navigation) updates its record so the new WebView
    // instance mounts with the submitted URL.
    this.mountedInitialUrls.forEach((_url: string, id: string): void => {
      if (!renderedIds.has(id)) {
        this.mountedInitialUrls.delete(id)
      }
    })
    for (let i = 0; i < all.length; i++) {
      const tab: BrowserTab = all[i]
      if (!tab.alive) {
        continue
      }
      const recorded: string = this.mountedInitialUrls.get(tab.id) ?? ''
      if (recorded.length === 0 && tab.url.length > 0) {
        this.mountedInitialUrls.set(tab.id, tab.url)
      }
    }
    // Emit the active tab's URL whenever the active tab changes so the
    // address-bar/import target never goes stale across switches.
    const prevActiveId: string = this.activeId
    const nextActiveId: string = BrowserTabManager.getActiveTabId()
    this.tabs = all.slice()
    const rendered: Array<BrowserTab> = []
    for (let i = 0; i < all.length; i++) {
      if (all[i].alive) {
        rendered.push(all[i])
      }
    }
    this.renderedTabs = rendered
    this.activeId = nextActiveId
    if (nextActiveId !== prevActiveId && this.onActiveTabUrlChanged !== null) {
      const activeTab: BrowserTab | null = BrowserTabManager.getActiveTab()
      if (activeTab !== null) {
        const url: string = BrowserTabManager.currentUrl(activeTab)
        this.onActiveTabUrlChanged(url)
      }
    }
    // Consume a pending tab-limit notification (both "+" and external entries).
    const limitNotifyAt: number = BrowserTabManager.consumeLimitNotify()
    if (limitNotifyAt > 0) {
      this.showLimitToast()
    }
  }

  private handleTabUrlChanged(tabId: string, url: string): void {
    BrowserTabManager.pageChanged(tabId, url)
    if (tabId === BrowserTabManager.getActiveTabId() && this.onActiveTabUrlChanged !== null) {
      this.onActiveTabUrlChanged(url)
    }
  }

  private handleStartSubmit(tabId: string, rawValue: string): void {
    const url: string = this.normalizeUrl(rawValue)
    if (url.length === 0) {
      hilog.warn(DOMAIN, TAG, `handleStartSubmit: unsupported input for tab ${tabId}`)
      return
    }
    // First navigation from the start page: writing the URL transitions the
    // tab's ForEach key (…_start → …_web) and mounts a WebViewBrowser.
    BrowserTabManager.updateTab(tabId, url, url)
  }

  /** Mirrors WebViewBrowser.normalizeNavigableUrl. */
  private normalizeUrl(url: string): string {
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

  private showLimitToast(): void {
    // Defer to the next tick: refreshFromManager can run from aboutToAppear,
    // before the UI context is fully attached.
    setTimeout((): void => {
      try {
        this.getUIContext().getPromptAction().showToast({
          message: $r('app.string.browser_tab_limit_toast')
        })
      } catch (e) {
        hilog.warn(DOMAIN, TAG, `limit toast failed: ${(e as Error).message}`)
      }
    }, 0)
  }

  /** Start-page body for a tab without a URL: centered address input +
   * website-library hint (first navigation writes the tab's URL). */
  @Builder
  private startPageBody(tab: BrowserTab) {
    Column({ space: 14 }) {
      SymbolGlyph($r('sys.symbol.doc_text'))
        .fontSize(40)
        .fontColor([this.fontTertiary])

      TextInput({
        text: this.startInputs.get(tab.id) ?? '',
        placeholder: $r('app.string.ph_enter_url')
      })
        .fontSize(this.ui.body)
        .height(40)
        .borderRadius(8)
        .backgroundColor(this.inputBackground)
        .constraintSize({ maxWidth: 420 })
        .width('80%')
        .onChange((value: string) => {
          this.startInputs.set(tab.id, value)
        })
        .onSubmit(() => {
          this.handleStartSubmit(tab.id, this.startInputs.get(tab.id) ?? '')
        })

      Text($r('app.string.browser_start_page_hint'))
        .fontSize(this.ui.secondary)
        .fontColor(this.fontTertiary)
        .textAlign(TextAlign.Center)
        .width('80%')
    }
    .width('100%')
    .height('100%')
    .justifyContent(FlexAlign.Center)
    .alignItems(HorizontalAlign.Center)
    .backgroundColor(this.componentBackground)
    .visibility(this.activeId === tab.id ? Visibility.Visible : Visibility.Hidden)
  }

  build() {
    Column() {
      BrowserTabStrip({
        tabs: this.tabs,
        activeId: this.activeId,
        onSwitch: (id: string): void => {
          BrowserTabManager.switchTab(id)
        },
        onClose: (id: string): void => {
          BrowserTabManager.closeTab(id)
        },
        onNewTab: (): void => {
          BrowserTabManager.newBlankTab()
        }
      })

      Stack() {
        ForEach(this.renderedTabs, (tab: BrowserTab) => {
          if (tab.url.length === 0) {
            this.startPageBody(tab)
          } else {
            WebViewBrowser({
              initialUrl: this.mountedInitialUrls.get(tab.id) ?? tab.url,
              fetchPdfTrigger: this.fetchPdfTrigger,
              isActive: this.activeId === tab.id,
              browserTabId: tab.id,
              onImportClicked: this.onImportClicked,
              onTitleChanged: (title: string): void => {
                BrowserTabManager.updateTab(tab.id, '', title)
              },
              onUrlChanged: (url: string): void => {
                this.handleTabUrlChanged(tab.id, url)
              },
              onPdfFetchComplete: this.onPdfFetchComplete,
              onPdfFetchError: this.onPdfFetchError
            })
              .width('100%')
              .height('100%')
              .visibility(this.activeId === tab.id ? Visibility.Visible : Visibility.Hidden)
          }
        }, (tab: BrowserTab) => tab.id + (tab.url.length === 0 ? '_start' : '_web'))
      }
      .layoutWeight(1)
      .width('100%')
    }
    .width('100%')
    .height('100%')
  }
}
