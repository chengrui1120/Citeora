import { WorkspaceTab } from '../model/WorkspaceTab'
import { PreferencesUtil } from '../utils/PreferencesUtil'
import { DBHelper } from '../model/DBHelper'
import { BrowserTabManager } from '../services/BrowserTabManager'
import { hilog } from '@kit.PerformanceAnalysisKit'

const DOMAIN: number = 0xA000
const TAG: string = 'WorkspaceSession'

/** One navigation context followed by zero or more PDF document tabs. */
export class WorkspaceSessionManager {
  private static tabs: Array<WorkspaceTab> = [WorkspaceTab.library()]
  private static activeTabId: string = 'library'
  private static onTabsChangedCallback: (() => void) | null = null
  private static onActiveTabChangedCallback: (() => void) | null = null
  private static initialized: boolean = false
  private static closed: WorkspaceTab[] = []
  private static closedFocus: string = ''
  private static nextFocus: string = ''
  private static revision: number = 0

  static setCallbacks(onTabsChanged: () => void, onActiveTabChanged: () => void): () => void {
    WorkspaceSessionManager.onTabsChangedCallback = onTabsChanged
    WorkspaceSessionManager.onActiveTabChangedCallback = onActiveTabChanged
    // An ability can finish restoring before ArkUI mounts, or replace its window
    // while the session survives. Replay the snapshot without mutating undo/revision.
    if (WorkspaceSessionManager.initialized) {
      onTabsChanged()
      onActiveTabChanged()
    }
    return (): void => {
      if (WorkspaceSessionManager.onActiveTabChangedCallback !== onActiveTabChanged) return
      WorkspaceSessionManager.onTabsChangedCallback = null
      WorkspaceSessionManager.onActiveTabChangedCallback = null
    }
  }

  static getTabs(): Array<WorkspaceTab> {
    return WorkspaceSessionManager.tabs
  }

  static getPdfTabs(): Array<WorkspaceTab> {
    const result: Array<WorkspaceTab> = []
    for (let i: number = 0; i < WorkspaceSessionManager.tabs.length; i++) {
      if (WorkspaceSessionManager.tabs[i].type === 'pdf') {
        result.push(WorkspaceSessionManager.tabs[i])
      }
    }
    return result
  }

  static getCurrentContext(): WorkspaceTab {
    for (let i: number = 0; i < WorkspaceSessionManager.tabs.length; i++) {
      if (WorkspaceSessionManager.tabs[i].type !== 'pdf') {
        return WorkspaceSessionManager.tabs[i]
      }
    }
    return WorkspaceTab.library()
  }

  static getActiveTabId(): string {
    return WorkspaceSessionManager.activeTabId
  }

  static getActiveTab(): WorkspaceTab | null {
    for (let i: number = 0; i < WorkspaceSessionManager.tabs.length; i++) {
      if (WorkspaceSessionManager.tabs[i].id === WorkspaceSessionManager.activeTabId) {
        return WorkspaceSessionManager.tabs[i]
      }
    }
    return null
  }

  /** Migrate the legacy mixed tab list without losing open PDFs. */
  static async init(active: () => boolean = (): boolean => true): Promise<void> {
    if (WorkspaceSessionManager.initialized) return
    const restoredTabs: Array<WorkspaceTab> = await PreferencesUtil.getWorkspaceTabs()
    if (!active()) return
    const restoredActiveId: string = PreferencesUtil.getActiveTabId()
    const selectedNodeId: string = PreferencesUtil.getSelectedNodeId()
    let context: WorkspaceTab = WorkspaceTab.library()
    let fallbackContext: WorkspaceTab | null = null
    const pdfTabs: Array<WorkspaceTab> = []
    const seenPdfTabs = new Set<string>()
    const legacyWebsites: Array<WorkspaceTab> = []

    for (let i: number = 0; i < restoredTabs.length; i++) {
      const tab: WorkspaceTab = restoredTabs[i]
      if (tab.type === 'pdf') {
        if (Number.isSafeInteger(tab.articleId) && tab.articleId > 0 && !seenPdfTabs.has(tab.id)) {
          seenPdfTabs.add(tab.id)
          pdfTabs.push(tab)
        }
      } else if (tab.type === 'website') {
        // Legacy website context tabs migrate into the browser session below.
        legacyWebsites.push(tab)
      } else {
        fallbackContext = tab
        if (tab.id === restoredActiveId || WorkspaceSessionManager.matchesSelectedNode(tab, selectedNodeId)) {
          context = tab
        }
      }
    }
    if (context.id === 'library' && fallbackContext !== null && selectedNodeId !== 'root_library') {
      context = fallbackContext
    }
    // The old session's context was a website tab → land in the websites hub
    // so the migrated browser tabs are immediately reachable.
    if (legacyWebsites.length > 0 && fallbackContext === null) {
      context = WorkspaceTab.websites()
    }

    context.isCloseable = false
    // Do not expose partial validation to a new window. Another ability can
    // take over the process while a PDF availability query is suspended.
    const validated = await WorkspaceSessionManager.validateTabs([context, ...pdfTabs], active)
    if (!active() || WorkspaceSessionManager.initialized) return
    WorkspaceSessionManager.tabs = validated
    WorkspaceSessionManager.activeTabId =
      WorkspaceSessionManager.findTabIndex(restoredActiveId) >= 0 ? restoredActiveId : context.id

    WorkspaceSessionManager.ensureWorkspaceShape()

    // Migrate legacy website tabs into the browser session. Both historical id
    // schemes (website_<dbId> and website_<urlHash>) are handled by relying
    // only on the url field. Requires BrowserTabManager.init() to have run
    // first (chained in EntryAbility.startWorkspaceSessionWhenReady).
    if (legacyWebsites.length > 0) {
      for (let i: number = 0; i < legacyWebsites.length; i++) {
        const legacy: WorkspaceTab = legacyWebsites[i]
        if (legacy.url.length === 0) {
          continue
        }
        const title: string = legacy.label.length > 0 ? legacy.label : legacy.url
        BrowserTabManager.activateOrOpen(legacy.url, title)
      }
      // Persist the migrated workspace once so the legacy website context tab
      // does not re-migrate (and re-activate) on every launch.
      WorkspaceSessionManager.saveState()
      hilog.info(DOMAIN, TAG,
        `init: migrated ${legacyWebsites.length} legacy website tab(s) into browser session`)
    }

    // Keep startup read-only otherwise. A temporarily unavailable or malformed
    // preference store must never be overwritten with the fallback workspace
    // state (the one-time migration write above only happens after a
    // successful read). Notify Index so it can load the correct content for
    // the restored tab
    WorkspaceSessionManager.notifyTabsChanged()
    WorkspaceSessionManager.notifyActiveChanged()
    WorkspaceSessionManager.initialized = true
    hilog.info(DOMAIN, TAG,
      `init: context=${WorkspaceSessionManager.getCurrentContext().id}, ` +
      `pdfTabs=${WorkspaceSessionManager.getPdfTabs().length}, active=${WorkspaceSessionManager.activeTabId}`)
  }

  static openTab(tab: WorkspaceTab): void {
    if (tab.type === 'website') {
      // Website tabs live in the browser multi-tab session, not the workspace.
      WorkspaceSessionManager.routeWebsiteToBrowser(tab)
      return
    }
    if (tab.type !== 'pdf') {
      WorkspaceSessionManager.setContext(tab)
      return
    }
    const idx: number = WorkspaceSessionManager.findTabIndex(tab.id)
    if (idx >= 0) {
      WorkspaceSessionManager.activeTabId = tab.id
      WorkspaceSessionManager.notifyActiveChanged()
      WorkspaceSessionManager.saveState()
      return
    }
    tab.isCloseable = true
    WorkspaceSessionManager.tabs.push(tab)
    WorkspaceSessionManager.activeTabId = tab.id
    WorkspaceSessionManager.notifyTabsChanged()
    WorkspaceSessionManager.notifyActiveChanged()
    WorkspaceSessionManager.saveState()
    hilog.info(DOMAIN, TAG, `openPdf: ${tab.id}, total=${WorkspaceSessionManager.getPdfTabs().length}`)
  }

  static setContext(tab: WorkspaceTab, keepActivePdf: boolean = false): void {
    if (tab.type === 'website') {
      // Website tabs live in the browser multi-tab session, not the workspace.
      WorkspaceSessionManager.routeWebsiteToBrowser(tab)
      return
    }
    if (tab.type === 'pdf') {
      WorkspaceSessionManager.openTab(tab)
      return
    }
    tab.isCloseable = false
    const stayInReader = keepActivePdf && WorkspaceSessionManager.getActiveTab()?.type === 'pdf'
    const contextIndex: number = WorkspaceSessionManager.findContextIndex()
    if (contextIndex >= 0) {
      WorkspaceSessionManager.tabs[contextIndex] = tab
      if (contextIndex !== 0) {
        WorkspaceSessionManager.tabs.splice(contextIndex, 1)
        WorkspaceSessionManager.tabs.unshift(tab)
      }
    } else {
      WorkspaceSessionManager.tabs.unshift(tab)
    }
    if (!stayInReader) WorkspaceSessionManager.activeTabId = tab.id
    WorkspaceSessionManager.notifyTabsChanged()
    if (!stayInReader) WorkspaceSessionManager.notifyActiveChanged()
    WorkspaceSessionManager.saveState()
    hilog.info(DOMAIN, TAG, `setContext: ${tab.id} (${tab.type})`)
  }

  /** Routes a website-type tab into the browser session: ensure the websites
   * workspace context is active (switching into it when needed), then
   * open/activate the URL as a browser tab. Interception here covers every
   * legacy entry point (CollectionTree node clicks, AddWebsiteDialog,
   * openUrl) without touching their call sites. */
  private static routeWebsiteToBrowser(tab: WorkspaceTab): void {
    const currentContext: WorkspaceTab = WorkspaceSessionManager.getCurrentContext()
    if (currentContext.type !== 'websites') {
      WorkspaceSessionManager.setContext(WorkspaceTab.websites())
    } else {
      const activeTab: WorkspaceTab | null = WorkspaceSessionManager.getActiveTab()
      if (activeTab !== null && activeTab.type === 'pdf') {
        WorkspaceSessionManager.switchToContext()
      }
    }
    if (tab.url.length > 0) {
      const title: string = tab.label.length > 0 ? tab.label : tab.url
      BrowserTabManager.activateOrOpen(tab.url, title)
    } else {
      hilog.warn(DOMAIN, TAG, `routeWebsiteToBrowser: tab ${tab.id} has no URL, skipped`)
    }
    hilog.info(DOMAIN, TAG, `routeWebsiteToBrowser: ${tab.id} → ${tab.url}`)
  }

  static switchToContext(): void {
    WorkspaceSessionManager.switchTab(WorkspaceSessionManager.getCurrentContext().id)
  }

  static movePdf(id: string, target: number, expected: string[]): boolean {
    const order = WorkspaceSessionManager.getPdfTabs()
    const from = order.findIndex((tab: WorkspaceTab) => tab.id === id)
    if (!Number.isInteger(target) || target < 0 || target >= order.length || from < 0 || from === target ||
      expected.length !== order.length || order.some((tab: WorkspaceTab, i: number) => tab.id !== expected[i])) return false
    const moved = order.splice(from, 1)[0]
    order.splice(target, 0, moved)
    WorkspaceSessionManager.tabs = [WorkspaceSessionManager.getCurrentContext()].concat(order)
    WorkspaceSessionManager.notifyTabsChanged()
    WorkspaceSessionManager.saveState()
    return true
  }

  // Only explicit user closes are reversible. Trash, purge and sync invalidations
  // must never put a deleted document back into the history.
  static dismissPdfs(id: string, action: string): number {
    const tabs = WorkspaceSessionManager.getPdfTabs()
    if (!tabs.length || (action !== 'all' && !tabs.some((tab: WorkspaceTab) => tab.id === id))) return 0
    const prior = WorkspaceSessionManager.activeTabId
    if (action === 'all') WorkspaceSessionManager.closeAllPdfs()
    else if (action === 'others') WorkspaceSessionManager.closeOtherPdfs(id)
    else WorkspaceSessionManager.closeTab(id)
    const removed = tabs.length - WorkspaceSessionManager.getPdfTabs().length
    if (removed > 0) {
      WorkspaceSessionManager.closed = tabs
      WorkspaceSessionManager.closedFocus = prior
      WorkspaceSessionManager.nextFocus = WorkspaceSessionManager.activeTabId
    }
    return removed
  }

  static clearClosed(): void {
    WorkspaceSessionManager.closed = []
  }

  static async undoDismiss(): Promise<boolean> {
    const before = WorkspaceSessionManager.closed
    const revision = WorkspaceSessionManager.revision
    if (!before.length) return false
    try {
      // Keep validation and applying the order in the same committed read.
      // A trash or sync writer must not invalidate a previously checked row.
      return await DBHelper.readCommittedImport<boolean>(() => WorkspaceSessionManager.restoreClosed(before, revision))
    } catch (_) {
      return false
    }
  }

  private static async restoreClosed(before: WorkspaceTab[], revision: number): Promise<boolean> {
    const restored: WorkspaceTab[] = []
    for (const tab of before) {
      if (before !== WorkspaceSessionManager.closed || revision !== WorkspaceSessionManager.revision) return false
      if (WorkspaceSessionManager.isTabOpen(tab.id)) {
        restored.push(tab)
        continue
      }
      const item = await DBHelper.queryActiveLiteratureItemById(tab.articleId)
      if (item) restored.push(WorkspaceTab.pdf(item.id, item.title))
    }
    if (before !== WorkspaceSessionManager.closed || revision !== WorkspaceSessionManager.revision ||
      restored.length <= WorkspaceSessionManager.getPdfTabs().length) return false
    const current = WorkspaceSessionManager.activeTabId
    const previous = WorkspaceSessionManager.closedFocus
    WorkspaceSessionManager.tabs = [WorkspaceSessionManager.getCurrentContext()].concat(restored)
    if (current === WorkspaceSessionManager.nextFocus && WorkspaceSessionManager.isTabOpen(previous)) {
      WorkspaceSessionManager.activeTabId = previous
    }
    WorkspaceSessionManager.notifyTabsChanged()
    if (current !== WorkspaceSessionManager.activeTabId) WorkspaceSessionManager.notifyActiveChanged()
    WorkspaceSessionManager.saveState()
    return true
  }

  static closeTab(id: string): void {
    const idx: number = WorkspaceSessionManager.findTabIndex(id)
    if (idx < 0) {
      return
    }
    const tab: WorkspaceTab = WorkspaceSessionManager.tabs[idx]
    if (tab.type !== 'pdf') {
      // CollectionTree calls closeTab after deleting the selected context.
      WorkspaceSessionManager.setContext(WorkspaceTab.library())
      return
    }

    WorkspaceSessionManager.tabs.splice(idx, 1)
    const closingActive = WorkspaceSessionManager.activeTabId === id
    if (closingActive) {
      const newIdx: number = idx < WorkspaceSessionManager.tabs.length ?
        idx : WorkspaceSessionManager.tabs.length - 1
      WorkspaceSessionManager.activeTabId = newIdx >= 0 ?
        WorkspaceSessionManager.tabs[newIdx].id : WorkspaceSessionManager.getCurrentContext().id
    }
    WorkspaceSessionManager.notifyTabsChanged()
    if (closingActive) WorkspaceSessionManager.notifyActiveChanged()
    WorkspaceSessionManager.saveState()
    hilog.info(DOMAIN, TAG,
      `closePdf: ${id}, remaining=${WorkspaceSessionManager.getPdfTabs().length}`)
  }

  static closeOtherPdfs(keepId: string): void {
    const keepIndex: number = WorkspaceSessionManager.findTabIndex(keepId)
    if (keepIndex < 0 || WorkspaceSessionManager.tabs[keepIndex].type !== 'pdf') {
      return
    }
    const retained: Array<WorkspaceTab> = []
    for (let i: number = 0; i < WorkspaceSessionManager.tabs.length; i++) {
      const tab: WorkspaceTab = WorkspaceSessionManager.tabs[i]
      if (tab.type !== 'pdf' || tab.id === keepId) {
        retained.push(tab)
      }
    }
    WorkspaceSessionManager.tabs = retained
    WorkspaceSessionManager.activeTabId = keepId
    WorkspaceSessionManager.notifyTabsChanged()
    WorkspaceSessionManager.notifyActiveChanged()
    WorkspaceSessionManager.saveState()
  }

  static closeAllPdfs(): void {
    const context: WorkspaceTab = WorkspaceSessionManager.getCurrentContext()
    WorkspaceSessionManager.tabs = [context]
    WorkspaceSessionManager.activeTabId = context.id
    WorkspaceSessionManager.notifyTabsChanged()
    WorkspaceSessionManager.notifyActiveChanged()
    WorkspaceSessionManager.saveState()
  }

  static switchTab(id: string): void {
    if (WorkspaceSessionManager.findTabIndex(id) < 0) {
      return
    }
    if (WorkspaceSessionManager.activeTabId !== id) {
      WorkspaceSessionManager.activeTabId = id
      WorkspaceSessionManager.notifyActiveChanged()
      WorkspaceSessionManager.saveState()
    }
  }

  static isTabOpen(id: string): boolean {
    return WorkspaceSessionManager.findTabIndex(id) >= 0
  }

  static updateTabLabel(id: string, label: string): void {
    const idx: number = WorkspaceSessionManager.findTabIndex(id)
    if (idx >= 0 && WorkspaceSessionManager.tabs[idx].label !== label) {
      WorkspaceSessionManager.tabs[idx].label = label
      WorkspaceSessionManager.notifyTabsChanged()
      WorkspaceSessionManager.saveState()
    }
  }

  static removeTabsByType(type: string): void {
    if (type === 'pdf') {
      WorkspaceSessionManager.closeAllPdfs()
      return
    }
    if (WorkspaceSessionManager.getCurrentContext().type === type) {
      WorkspaceSessionManager.setContext(WorkspaceTab.library())
    }
  }

  private static matchesSelectedNode(tab: WorkspaceTab, selectedNodeId: string): boolean {
    return tab.id === selectedNodeId || (tab.id === 'library' && selectedNodeId === 'root_library')
  }

  private static findTabIndex(id: string): number {
    for (let i: number = 0; i < WorkspaceSessionManager.tabs.length; i++) {
      if (WorkspaceSessionManager.tabs[i].id === id) {
        return i
      }
    }
    return -1
  }

  private static findContextIndex(): number {
    for (let i: number = 0; i < WorkspaceSessionManager.tabs.length; i++) {
      if (WorkspaceSessionManager.tabs[i].type !== 'pdf') {
        return i
      }
    }
    return -1
  }

  private static ensureWorkspaceShape(): void {
    let contextIndex: number = WorkspaceSessionManager.findContextIndex()
    if (contextIndex < 0) {
      WorkspaceSessionManager.tabs.unshift(WorkspaceTab.library())
      contextIndex = 0
    }
    const context: WorkspaceTab = WorkspaceSessionManager.tabs[contextIndex]
    context.isCloseable = false
    if (contextIndex !== 0) {
      WorkspaceSessionManager.tabs.splice(contextIndex, 1)
      WorkspaceSessionManager.tabs.unshift(context)
    }
    if (WorkspaceSessionManager.findTabIndex(WorkspaceSessionManager.activeTabId) < 0) {
      WorkspaceSessionManager.activeTabId = context.id
    }
  }

  private static async validateTabs(tabs: WorkspaceTab[], active: () => boolean): Promise<WorkspaceTab[]> {
    const validTabs: Array<WorkspaceTab> = []
    const pdfIds: number[] = []
    for (const tab of tabs) {
      if (tab.type === 'pdf') pdfIds.push(tab.articleId)
    }
    const available = new Set<number>()
    for (let i: number = 0; i < pdfIds.length; i += 500) {
      if (!active()) return []
      const batch = await DBHelper.queryActiveLiteratureIds(pdfIds.slice(i, i + 500))
      batch.forEach((id: number): void => { available.add(id) })
    }
    for (const tab of tabs) {
      if (!active()) break
      let isValid: boolean = true
      if (tab.type === 'collection') {
        const colId: number = Number(tab.id.replace('col_', ''))
        isValid = Number.isSafeInteger(colId) && colId > 0 && await DBHelper.queryCollectionById(colId) !== null
      } else if (tab.type === 'feed') {
        const feedId: number = parseInt(tab.id.replace('feed_', ''))
        const feeds = await DBHelper.queryAllFeeds()
        isValid = false
        for (let j: number = 0; j < feeds.length; j++) {
          if (feeds[j].id === feedId) {
            isValid = true
            break
          }
        }
      } else if (tab.type === 'pdf') {
        isValid = available.has(tab.articleId)
      }
      // Website tabs no longer enter the workspace session (they route into
      // the browser session), so no website validation branch is needed.
      if (isValid) {
        validTabs.push(tab)
      }
    }
    return validTabs
  }

  private static notifyTabsChanged(): void {
    WorkspaceSessionManager.revision++
    WorkspaceSessionManager.clearClosed()
    if (WorkspaceSessionManager.onTabsChangedCallback !== null) {
      WorkspaceSessionManager.onTabsChangedCallback()
    }
  }

  private static notifyActiveChanged(): void {
    if (WorkspaceSessionManager.onActiveTabChangedCallback !== null) {
      WorkspaceSessionManager.onActiveTabChangedCallback()
    }
  }

  static saveState(): void {
    PreferencesUtil.setWorkspaceTabs(WorkspaceSessionManager.tabs)
    PreferencesUtil.setActiveTabId(WorkspaceSessionManager.activeTabId)
  }
}
