import { BrowserTab } from '../model/BrowserTab'
import { PreferencesUtil } from '../utils/PreferencesUtil'
import { hilog } from '@kit.PerformanceAnalysisKit'

const DOMAIN: number = 0xA000
const TAG: string = 'BrowserTabManager'
/** Hybrid keep-alive: the alive set = active tab + most recently used others,
 * at most this many tabs keep live WebViewBrowser instances. */
const KEEP_ALIVE_WINDOW: number = 3
/** Hard cap on open browser tabs; further opens are rejected with a toast. */
const MAX_BROWSER_TABS: number = 12

export class BrowserPdfRequest {
  tabId: string = ''
  pageUrl: string = ''
  articleId: number = 0
  pdfUrl: string = ''
  hexId: string = ''
  expectedDoi?: string
  trigger: number = 0
}

/** Browser-style tab session inside the websites workspace context.
 * Static class mirroring the WorkspaceSessionManager service pattern. */
export class BrowserTabManager {
  private static tabs: Array<BrowserTab> = []
  private static activeTabId: string = ''
  private static backHandlers: Map<string, () => boolean> = new Map<string, () => boolean>()

  static attachBack(id: string, handler: () => boolean): void {
    if (id) BrowserTabManager.backHandlers.set(id, handler)
  }

  static detachBack(id: string, handler: () => boolean): void {
    if (BrowserTabManager.backHandlers.get(id) === handler) BrowserTabManager.backHandlers.delete(id)
  }

  static goBack(): boolean {
    const handler = BrowserTabManager.backHandlers.get(BrowserTabManager.activeTabId)
    return handler ? handler() : false
  }
  // One-shot association, never persisted across a navigation or restart.
  private static downloadSources: Map<string, BrowserPdfRequest> = new Map<string, BrowserPdfRequest>()
  // Redirect targets may contain temporary access tokens. Track the live URL
  // for ownership and tab lookup without persisting it in the saved session.
  private static currentUrls: Map<string, string> = new Map<string, string>()
  private static pageVersions: Map<string, number> = new Map<string, number>()
  private static pageSequence: number = 0

  static currentUrl(tab: BrowserTab): string {
    return BrowserTabManager.currentUrls.get(tab.id) ?? tab.url
  }

  // ArkWeb and location.href may serialize the same address differently.
  // Never decode reserved characters, reorder a query or discard a SPA route.
  private static documentKey(url: string): string {
    const parts = url.match(/^(https?):\/\/([a-z0-9.-]+)(:\d+)?(\/[^?#]*)?(\?[^#]*)?(#.*)?$/i)
    if (!parts) return url
    const scheme = parts[1].toLowerCase()
    const port = parts[3] ?? ''
    const standard = scheme === 'https' ? ':443' : ':80'
    const values: string[] = (parts[5] ? parts[5].substring(1).split('&') : [])
      .filter((part: string): boolean => !/^utm_[a-z0-9_]+=/i.test(part))
    const route = parts[6] && parts[6] !== '#' ? parts[6] : ''
    const path = (parts[4] || '/') + (values.length > 0 ? '?' + values.join('&') : '') + route
    return scheme + '://' + parts[2].toLowerCase() + (port === standard ? '' : port) +
      path.replace(/%[0-9a-f]{2}/gi, (escape: string): string => escape.toUpperCase())
  }

  static sameDocument(left: string, right: string): boolean {
    return left === right || (Boolean(left) && Boolean(right) &&
      BrowserTabManager.documentKey(left) === BrowserTabManager.documentKey(right))
  }

  // A -> B -> A during an async lookup must not import B's PDF into A.
  static pageVersion(id: string): number {
    return BrowserTabManager.pageVersions.get(id) ?? 0
  }

  static pageChanged(id: string, url: string): void {
    const idx: number = BrowserTabManager.findTabIndex(id)
    if (idx < 0) return
    const previous: string = BrowserTabManager.currentUrl(BrowserTabManager.tabs[idx])
    if (!BrowserTabManager.sameDocument(previous, url)) {
      BrowserTabManager.releasePage(id)
      BrowserTabManager.pageVersions.set(id, ++BrowserTabManager.pageSequence)
    }
    BrowserTabManager.currentUrls.set(id, url)
  }

  static releasePage(id: string): void {
    BrowserTabManager.currentUrls.delete(id)
    BrowserTabManager.pageVersions.delete(id)
    BrowserTabManager.downloadSources.delete(id)
    if (BrowserTabManager.pendingPdf?.tabId === id) BrowserTabManager.pendingPdf = null
  }

  private static pendingPdf: BrowserPdfRequest | null = null
  private static pdfSequence: number = 0

  static queuePdf(tabId: string, pageUrl: string, articleId: number, pdfUrl: string, hexId: string,
    expectedDoi?: string): number {
    const request: BrowserPdfRequest = new BrowserPdfRequest()
    request.tabId = tabId
    request.pageUrl = pageUrl
    request.articleId = articleId
    request.expectedDoi = expectedDoi
    request.pdfUrl = pdfUrl
    request.hexId = hexId
    request.trigger = ++BrowserTabManager.pdfSequence
    BrowserTabManager.pendingPdf = request
    return request.trigger
  }

  static takePdf(tabId: string, pageUrl: string, trigger: number): BrowserPdfRequest | null {
    const request: BrowserPdfRequest | null = BrowserTabManager.pendingPdf
    if (!request || request.tabId !== tabId || request.trigger !== trigger) return null
    BrowserTabManager.pendingPdf = null
    return BrowserTabManager.sameDocument(request.pageUrl, pageUrl) ? request : null
  }

  static setDownloadSource(tabId: string, articleId: number, expectedDoi?: string): void {
    if (tabId.length === 0) return
    if (articleId <= 0) {
      BrowserTabManager.downloadSources.delete(tabId)
      return
    }
    const binding: BrowserPdfRequest = new BrowserPdfRequest()
    binding.tabId = tabId
    binding.articleId = articleId
    binding.expectedDoi = expectedDoi
    BrowserTabManager.downloadSources.set(tabId, binding)
  }

  static takeDownloadBinding(tabId: string): BrowserPdfRequest | null {
    const source: BrowserPdfRequest | null = BrowserTabManager.downloadSources.get(tabId) ?? null
    BrowserTabManager.downloadSources.delete(tabId)
    return source
  }

  static takeDownloadSource(tabId: string): number {
    return BrowserTabManager.takeDownloadBinding(tabId)?.articleId ?? 0
  }

  static clearDownloadSource(tabId: string, articleId: number): void {
    if (BrowserTabManager.downloadSources.get(tabId)?.articleId === articleId) BrowserTabManager.downloadSources.delete(tabId)
  }
  private static onTabsChangedCallback: (() => void) | null = null
  private static onActiveTabChangedCallback: (() => void) | null = null
  private static idSeq: number = 0
  private static limitNotifyAt: number = 0
  private static limitNotifyConsumed: boolean = true

  static setCallbacks(onTabsChanged: (() => void) | null, onActiveTabChanged: (() => void) | null): () => void {
    BrowserTabManager.onTabsChangedCallback = onTabsChanged
    BrowserTabManager.onActiveTabChangedCallback = onActiveTabChanged
    return (): void => {
      if (BrowserTabManager.onActiveTabChangedCallback !== onActiveTabChanged) return
      BrowserTabManager.onTabsChangedCallback = null
      BrowserTabManager.onActiveTabChangedCallback = null
    }
  }

  static getTabs(): Array<BrowserTab> {
    return BrowserTabManager.tabs
  }

  static getActiveTabId(): string {
    return BrowserTabManager.activeTabId
  }

  static getActiveTab(): BrowserTab | null {
    for (let i = 0; i < BrowserTabManager.tabs.length; i++) {
      if (BrowserTabManager.tabs[i].id === BrowserTabManager.activeTabId) {
        return BrowserTabManager.tabs[i]
      }
    }
    return null
  }

  /** Restores the persisted browser session; empty sessions get a start-page tab. */
  static async init(active: () => boolean = (): boolean => true): Promise<void> {
    const restored: Array<BrowserTab> = await PreferencesUtil.getBrowserTabs()
    if (!active()) return
    const restoredActiveId: string = PreferencesUtil.getBrowserActiveTabId()
    if (BrowserTabManager.tabs.length === 0) {
      BrowserTabManager.tabs = restored
    } else {
      // Defensive merge: the legacy-website migration may have routed tabs here
      // (via activateOrOpen) before this init ran. Merge instead of overwrite.
      for (let i = 0; i < restored.length; i++) {
        const candidate: BrowserTab = restored[i]
        if (BrowserTabManager.findTabIndex(candidate.id) < 0 &&
          BrowserTabManager.findTabIndexByUrl(candidate.url) < 0) {
          BrowserTabManager.tabs.push(candidate)
        }
      }
      hilog.info(DOMAIN, TAG, 'init: merged pre-populated tabs (migration ran first)')
    }
    BrowserTabManager.syncIdSeq()
    BrowserTabManager.activeTabId = restoredActiveId
    if (BrowserTabManager.findTabIndex(BrowserTabManager.activeTabId) < 0) {
      BrowserTabManager.activeTabId = BrowserTabManager.tabs.length > 0 ? BrowserTabManager.tabs[0].id : ''
    }
    if (BrowserTabManager.tabs.length === 0) {
      const tab: BrowserTab = BrowserTab.blank(BrowserTabManager.nextId())
      BrowserTabManager.tabs.push(tab)
      BrowserTabManager.activeTabId = tab.id
      hilog.info(DOMAIN, TAG, 'init: empty session, created start-page tab')
    }
    BrowserTabManager.recomputeAlive()
    // Opening a session is read-only. A transient preference read failure
    // must never replace existing tabs with a freshly created blank page.
    BrowserTabManager.notifyTabsChanged()
    BrowserTabManager.notifyActiveChanged()
    hilog.info(DOMAIN, TAG,
      `init: ${BrowserTabManager.tabs.length} tabs, active=${BrowserTabManager.activeTabId}`)
  }

  /** Activates the tab already showing this URL, or opens a new one.
   * Returns false (and toasts) when the tab limit is reached. */
  static activateOrOpen(url: string, title: string): boolean {
    if (url.length === 0) {
      return false
    }
    const idx: number = BrowserTabManager.findTabIndexByUrl(url)
    if (idx >= 0) {
      const tab: BrowserTab = BrowserTabManager.tabs[idx]
      // Upgrade a placeholder title (URL shown as title) with the caller's label.
      if (title.length > 0 && tab.title === tab.url && tab.title !== title) {
        tab.title = title
      }
      if (BrowserTabManager.activeTabId !== tab.id) {
        BrowserTabManager.activeTabId = tab.id
        BrowserTabManager.touchTab(tab.id)
        BrowserTabManager.recomputeAlive()
        BrowserTabManager.notifyTabsChanged()
        BrowserTabManager.notifyActiveChanged()
        BrowserTabManager.saveState()
        hilog.info(DOMAIN, TAG, `activateOrOpen: activated existing tab ${tab.id} for ${url}`)
      } else {
        BrowserTabManager.touchTab(tab.id)
        BrowserTabManager.recomputeAlive()
        BrowserTabManager.saveState()
      }
      return true
    }
    if (BrowserTabManager.tabs.length >= MAX_BROWSER_TABS) {
      BrowserTabManager.notifyLimitReached()
      return false
    }
    const tab: BrowserTab = BrowserTab.fromUrl(BrowserTabManager.nextId(), url, title)
    BrowserTabManager.tabs.push(tab)
    BrowserTabManager.activeTabId = tab.id
    BrowserTabManager.recomputeAlive()
    BrowserTabManager.notifyTabsChanged()
    BrowserTabManager.notifyActiveChanged()
    BrowserTabManager.saveState()
    hilog.info(DOMAIN, TAG, `activateOrOpen: opened tab ${tab.id} for ${url}, total=${BrowserTabManager.tabs.length}`)
    return true
  }

  /** Opens a new start-page tab (empty URL). Returns false at the tab limit. */
  static newBlankTab(): boolean {
    if (BrowserTabManager.tabs.length >= MAX_BROWSER_TABS) {
      BrowserTabManager.notifyLimitReached()
      return false
    }
    const tab: BrowserTab = BrowserTab.blank(BrowserTabManager.nextId())
    BrowserTabManager.tabs.push(tab)
    BrowserTabManager.activeTabId = tab.id
    BrowserTabManager.recomputeAlive()
    BrowserTabManager.notifyTabsChanged()
    BrowserTabManager.notifyActiveChanged()
    BrowserTabManager.saveState()
    hilog.info(DOMAIN, TAG, `newBlankTab: ${tab.id}, total=${BrowserTabManager.tabs.length}`)
    return true
  }

  static closeTab(id: string): void {
    const idx: number = BrowserTabManager.findTabIndex(id)
    if (idx < 0) {
      return
    }
    BrowserTabManager.releasePage(id)
    BrowserTabManager.tabs.splice(idx, 1)
    if (BrowserTabManager.tabs.length === 0) {
      // Last tab closed → always keep at least one (start-page tab).
      const tab: BrowserTab = BrowserTab.blank(BrowserTabManager.nextId())
      BrowserTabManager.tabs.push(tab)
      BrowserTabManager.activeTabId = tab.id
      hilog.info(DOMAIN, TAG, `closeTab: last tab closed, created start-page tab ${tab.id}`)
    } else if (BrowserTabManager.activeTabId === id) {
      // Focus falls to the adjacent tab, preferring the one on the right.
      const newIdx: number = idx < BrowserTabManager.tabs.length ? idx : BrowserTabManager.tabs.length - 1
      BrowserTabManager.activeTabId = BrowserTabManager.tabs[newIdx].id
      BrowserTabManager.touchTab(BrowserTabManager.activeTabId)
    }
    BrowserTabManager.recomputeAlive()
    BrowserTabManager.notifyTabsChanged()
    BrowserTabManager.notifyActiveChanged()
    BrowserTabManager.saveState()
    hilog.info(DOMAIN, TAG, `closeTab: ${id}, remaining=${BrowserTabManager.tabs.length}, active=${BrowserTabManager.activeTabId}`)
  }

  static switchTab(id: string): void {
    const idx: number = BrowserTabManager.findTabIndex(id)
    if (idx < 0) {
      return
    }
    if (BrowserTabManager.activeTabId !== id) {
      BrowserTabManager.activeTabId = id
      BrowserTabManager.touchTab(id)
      BrowserTabManager.recomputeAlive()
      BrowserTabManager.notifyTabsChanged()
      BrowserTabManager.notifyActiveChanged()
      BrowserTabManager.saveState()
      hilog.info(DOMAIN, TAG, `switchTab: ${id}`)
    }
  }

  /** Updates a tab's url/title; an empty argument leaves that field unchanged. */
  static updateTab(id: string, url: string, title: string): void {
    const idx: number = BrowserTabManager.findTabIndex(id)
    if (idx < 0) {
      return
    }
    const tab: BrowserTab = BrowserTabManager.tabs[idx]
    let changed: boolean = false
    if (url.length > 0 && tab.url !== url) {
      BrowserTabManager.releasePage(id)
      tab.url = url
      // First navigation from the start page — this tab now owns a WebView.
      BrowserTabManager.touchTab(id)
      changed = true
    }
    if (title.length > 0 && tab.title !== title) {
      tab.title = title
      changed = true
    }
    if (changed) {
      BrowserTabManager.recomputeAlive()
      BrowserTabManager.notifyTabsChanged()
      BrowserTabManager.saveState()
      hilog.info(DOMAIN, TAG, `updateTab: ${id}, url=${tab.url}, title=${tab.title}`)
    }
  }

  /** Returns the timestamp of an unconsumed limit notification, or 0.
   * The notification is consumed exactly once — covers both the in-view "+"
   * path and external entries that hit the limit before the view mounted. */
  static consumeLimitNotify(): number {
    if (BrowserTabManager.limitNotifyConsumed) {
      return 0
    }
    BrowserTabManager.limitNotifyConsumed = true
    return BrowserTabManager.limitNotifyAt
  }

  private static touchTab(id: string): void {
    const idx: number = BrowserTabManager.findTabIndex(id)
    if (idx >= 0) {
      BrowserTabManager.tabs[idx].lastUsedAt = Date.now()
    }
  }

  /** Recomputes the alive set: active tab + most recently used others
   * (KEEP_ALIVE_WINDOW total). Start-page tabs (empty URL) have no WebView
   * instance and are always alive. Returns whether any flag flipped. */
  private static recomputeAlive(): boolean {
    const keepSet: Set<string> = new Set<string>()
    const activeTab: BrowserTab | null = BrowserTabManager.getActiveTab()
    if (activeTab !== null && activeTab.url.length > 0) {
      keepSet.add(activeTab.id)
    }
    const withUrl: Array<BrowserTab> = []
    for (let i = 0; i < BrowserTabManager.tabs.length; i++) {
      if (BrowserTabManager.tabs[i].url.length > 0) {
        withUrl.push(BrowserTabManager.tabs[i])
      }
    }
    withUrl.sort((a: BrowserTab, b: BrowserTab): number => b.lastUsedAt - a.lastUsedAt)
    for (let i = 0; i < withUrl.length; i++) {
      if (keepSet.size >= KEEP_ALIVE_WINDOW) {
        break
      }
      keepSet.add(withUrl[i].id)
    }
    let changed: boolean = false
    for (let i = 0; i < BrowserTabManager.tabs.length; i++) {
      const tab: BrowserTab = BrowserTabManager.tabs[i]
      const shouldBeAlive: boolean = tab.url.length === 0 ? true : keepSet.has(tab.id)
      if (tab.alive !== shouldBeAlive) {
        tab.alive = shouldBeAlive
        changed = true
        hilog.info(DOMAIN, TAG,
          `recomputeAlive: tab ${tab.id} alive=${shouldBeAlive.toString()} (evicted/revoked by LRU)`)
      }
    }
    return changed
  }

  private static findTabIndex(id: string): number {
    for (let i = 0; i < BrowserTabManager.tabs.length; i++) {
      if (BrowserTabManager.tabs[i].id === id) {
        return i
      }
    }
    return -1
  }

  private static findTabIndexByUrl(url: string): number {
    for (let i = 0; i < BrowserTabManager.tabs.length; i++) {
      if (BrowserTabManager.currentUrl(BrowserTabManager.tabs[i]) === url && url.length > 0) {
        return i
      }
    }
    return -1
  }

  private static nextId(): string {
    BrowserTabManager.idSeq++
    return 'bt_' + BrowserTabManager.idSeq.toString()
  }

  /** Keeps the id sequence beyond any restored `bt_<n>` id. */
  private static syncIdSeq(): void {
    for (let i = 0; i < BrowserTabManager.tabs.length; i++) {
      const id: string = BrowserTabManager.tabs[i].id
      if (id.startsWith('bt_')) {
        const n: number = parseInt(id.substring(3))
        if (!isNaN(n) && n > BrowserTabManager.idSeq) {
          BrowserTabManager.idSeq = n
        }
      }
    }
  }

  private static notifyLimitReached(): void {
    BrowserTabManager.limitNotifyAt = Date.now()
    BrowserTabManager.limitNotifyConsumed = false
    hilog.info(DOMAIN, TAG, `limit reached: ${MAX_BROWSER_TABS} tabs, rejecting open`)
    // Refresh a mounted BrowserView so it consumes the notification and toasts.
    BrowserTabManager.notifyTabsChanged()
  }

  private static notifyTabsChanged(): void {
    if (BrowserTabManager.onTabsChangedCallback !== null) {
      BrowserTabManager.onTabsChangedCallback()
    }
  }

  private static notifyActiveChanged(): void {
    if (BrowserTabManager.onActiveTabChangedCallback !== null) {
      BrowserTabManager.onActiveTabChangedCallback()
    }
  }

  static saveState(): void {
    PreferencesUtil.setBrowserTabs(BrowserTabManager.tabs)
    PreferencesUtil.setBrowserActiveTabId(BrowserTabManager.activeTabId)
  }
}
