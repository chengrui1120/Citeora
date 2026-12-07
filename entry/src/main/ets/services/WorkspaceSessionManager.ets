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

  static setCallbacks(onTabsChanged: () => void, onActiveTabChanged: () => void): void {
    WorkspaceSessionManager.onTabsChangedCallback = onTabsChanged
    WorkspaceSessionManager.onActiveTabChangedCallback = onActiveTabChanged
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
  static async init(): Promise<void> {
    if (WorkspaceSessionManager.initialized) return
    const restoredTabs: Array<WorkspaceTab> = await PreferencesUtil.getWorkspaceTabs()
    const restoredActiveId: string = PreferencesUtil.getActiveTabId()
    const selectedNodeId: string = PreferencesUtil.getSelectedNodeId()
    let context: WorkspaceTab = WorkspaceTab.library()
    let fallbackContext: WorkspaceTab | null = null
    const pdfTabs: Array<WorkspaceTab> = []
    const legacyWebsites: Array<WorkspaceTab> = []

    for (let i: number = 0; i < restoredTabs.length; i++) {
      const tab: WorkspaceTab = restoredTabs[i]
      if (tab.type === 'pdf') {
        pdfTabs.push(tab)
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
    WorkspaceSessionManager.tabs = [context]
    for (let i: number = 0; i < pdfTabs.length; i++) {
      WorkspaceSessionManager.tabs.push(pdfTabs[i])
    }
    WorkspaceSessionManager.activeTabId =
      WorkspaceSessionManager.findTabIndex(restoredActiveId) >= 0 ? restoredActiveId : context.id

    await WorkspaceSessionManager.validateTabs()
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

  static setContext(tab: WorkspaceTab): void {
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
    WorkspaceSessionManager.activeTabId = tab.id
    WorkspaceSessionManager.notifyTabsChanged()
    WorkspaceSessionManager.notifyActiveChanged()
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
    if (WorkspaceSessionManager.activeTabId === id) {
      const newIdx: number = idx < WorkspaceSessionManager.tabs.length ?
        idx : WorkspaceSessionManager.tabs.length - 1
      WorkspaceSessionManager.activeTabId = newIdx >= 0 ?
        WorkspaceSessionManager.tabs[newIdx].id : WorkspaceSessionManager.getCurrentContext().id
    }
    WorkspaceSessionManager.notifyTabsChanged()
    WorkspaceSessionManager.notifyActiveChanged()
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
    if (idx >= 0) {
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

  private static async validateTabs(): Promise<void> {
    const validTabs: Array<WorkspaceTab> = []
    for (let i: number = 0; i < WorkspaceSessionManager.tabs.length; i++) {
      const tab: WorkspaceTab = WorkspaceSessionManager.tabs[i]
      let isValid: boolean = true
      if (tab.type === 'collection') {
        const colId: number = parseInt(tab.id.replace('col_', ''))
        isValid = await DBHelper.queryCollectionById(colId) !== null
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
        isValid = await DBHelper.queryActiveLiteratureItemById(tab.articleId) !== null
      }
      // Website tabs no longer enter the workspace session (they route into
      // the browser session), so no website validation branch is needed.
      if (isValid) {
        validTabs.push(tab)
      }
    }
    WorkspaceSessionManager.tabs = validTabs
  }

  private static notifyTabsChanged(): void {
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
