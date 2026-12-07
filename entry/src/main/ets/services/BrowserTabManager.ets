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

/** Browser-style tab session inside the websites workspace context.
 * Static class mirroring the WorkspaceSessionManager service pattern. */
export class BrowserTabManager {
  private static tabs: Array<BrowserTab> = []
  private static activeTabId: string = ''
  private static onTabsChangedCallback: (() => void) | null = null
  private static onActiveTabChangedCallback: (() => void) | null = null
  private static idSeq: number = 0
  private static limitNotifyAt: number = 0
  private static limitNotifyConsumed: boolean = true

  static setCallbacks(onTabsChanged: (() => void) | null, onActiveTabChanged: (() => void) | null): void {
    BrowserTabManager.onTabsChangedCallback = onTabsChanged
    BrowserTabManager.onActiveTabChangedCallback = onActiveTabChanged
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
  static async init(): Promise<void> {
    const restored: Array<BrowserTab> = await PreferencesUtil.getBrowserTabs()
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
    BrowserTabManager.saveState()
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
      if (BrowserTabManager.tabs[i].url === url && url.length > 0) {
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
