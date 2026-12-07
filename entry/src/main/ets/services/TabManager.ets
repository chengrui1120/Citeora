import { WorkspaceTab } from '../model/WorkspaceTab'
import { PreferencesUtil } from '../utils/PreferencesUtil'
import { DBHelper } from '../model/DBHelper'
import { hilog } from '@kit.PerformanceAnalysisKit'

const DOMAIN: number = 0xA000
const TAG: string = 'TabManager'

export class TabManager {
  private static tabs: Array<WorkspaceTab> = []
  private static activeTabId: string = 'library'
  private static onTabsChangedCallback: (() => void) | null = null
  private static onActiveTabChangedCallback: (() => void) | null = null

  static setCallbacks(onTabsChanged: () => void, onActiveTabChanged: () => void): void {
    TabManager.onTabsChangedCallback = onTabsChanged
    TabManager.onActiveTabChangedCallback = onActiveTabChanged
  }

  static getTabs(): Array<WorkspaceTab> {
    return TabManager.tabs
  }

  static getActiveTabId(): string {
    return TabManager.activeTabId
  }

  static getActiveTab(): WorkspaceTab | null {
    for (let i = 0; i < TabManager.tabs.length; i++) {
      if (TabManager.tabs[i].id === TabManager.activeTabId) {
        return TabManager.tabs[i]
      }
    }
    return null
  }

  static async init(): Promise<void> {
    TabManager.tabs = await PreferencesUtil.getWorkspaceTabs()
    TabManager.activeTabId = PreferencesUtil.getActiveTabId()
    const hasLibrary: boolean = TabManager.findTabIndex('library') >= 0
    if (!hasLibrary) {
      TabManager.tabs.unshift(WorkspaceTab.library())
    }
    if (TabManager.activeTabId.length === 0) {
      TabManager.activeTabId = 'library'
    }
    TabManager.validateTabs()
    hilog.info(DOMAIN, TAG, `init: ${TabManager.tabs.length} tabs, active=${TabManager.activeTabId}`)
  }

  static openTab(tab: WorkspaceTab): void {
    const idx: number = TabManager.findTabIndex(tab.id)
    if (idx >= 0) {
      TabManager.activeTabId = tab.id
      TabManager.notifyActiveChanged()
      TabManager.saveState()
      return
    }
    TabManager.tabs.push(tab)
    TabManager.activeTabId = tab.id
    TabManager.notifyTabsChanged()
    TabManager.notifyActiveChanged()
    TabManager.saveState()
    hilog.info(DOMAIN, TAG, `openTab: ${tab.id} (${tab.type}), total=${TabManager.tabs.length}`)
  }

  static closeTab(id: string): void {
    const idx: number = TabManager.findTabIndex(id)
    if (idx < 0) {
      return
    }
    const tab: WorkspaceTab = TabManager.tabs[idx]
    if (!tab.isCloseable) {
      return
    }
    TabManager.tabs.splice(idx, 1)
    if (TabManager.activeTabId === id) {
      const newIdx: number = idx < TabManager.tabs.length ? idx : TabManager.tabs.length - 1
      TabManager.activeTabId = newIdx >= 0 ? TabManager.tabs[newIdx].id : 'library'
    }
    TabManager.notifyTabsChanged()
    TabManager.notifyActiveChanged()
    TabManager.saveState()
    hilog.info(DOMAIN, TAG, `closeTab: ${id}, remaining=${TabManager.tabs.length}`)
  }

  static switchTab(id: string): void {
    const idx: number = TabManager.findTabIndex(id)
    if (idx < 0) {
      return
    }
    if (TabManager.activeTabId !== id) {
      TabManager.activeTabId = id
      TabManager.notifyActiveChanged()
      TabManager.saveState()
    }
  }

  static isTabOpen(id: string): boolean {
    return TabManager.findTabIndex(id) >= 0
  }

  static updateTabLabel(id: string, label: string): void {
    const idx: number = TabManager.findTabIndex(id)
    if (idx >= 0) {
      TabManager.tabs[idx].label = label
      TabManager.notifyTabsChanged()
      TabManager.saveState()
    }
  }

  static removeTabsByType(type: string): void {
    const newTabs: Array<WorkspaceTab> = []
    for (let i = 0; i < TabManager.tabs.length; i++) {
      if (TabManager.tabs[i].type !== type) {
        newTabs.push(TabManager.tabs[i])
      }
    }
    TabManager.tabs = newTabs
    const activeIdx: number = TabManager.findTabIndex(TabManager.activeTabId)
    if (activeIdx < 0) {
      TabManager.activeTabId = TabManager.tabs.length > 0 ? TabManager.tabs[0].id : 'library'
    }
    TabManager.notifyTabsChanged()
    TabManager.notifyActiveChanged()
    TabManager.saveState()
  }

  private static findTabIndex(id: string): number {
    for (let i = 0; i < TabManager.tabs.length; i++) {
      if (TabManager.tabs[i].id === id) {
        return i
      }
    }
    return -1
  }

  private static async validateTabs(): Promise<void> {
    const toRemove: string[] = []
    for (let i = 0; i < TabManager.tabs.length; i++) {
      const tab: WorkspaceTab = TabManager.tabs[i]
      if (tab.type === 'collection') {
        const colId: number = parseInt(tab.id.replace('col_', ''))
        const col = await DBHelper.queryCollectionById(colId)
        if (col === null) {
          toRemove.push(tab.id)
        }
      } else if (tab.type === 'feed') {
        const feedId: number = parseInt(tab.id.replace('feed_', ''))
        const feeds = await DBHelper.queryAllFeeds()
        let found: boolean = false
        for (let j = 0; j < feeds.length; j++) {
          if (feeds[j].id === feedId) {
            found = true
            break
          }
        }
        if (!found) {
          toRemove.push(tab.id)
        }
      } else if (tab.type === 'pdf') {
        const article = await DBHelper.queryLocalArticleById(tab.articleId)
        if (article === null) {
          toRemove.push(tab.id)
        }
      } else if (tab.type === 'website') {
        const siteId: number = parseInt(tab.id.replace('website_', ''))
        const websites = await DBHelper.queryAllWebsites()
        let found: boolean = false
        for (let j = 0; j < websites.length; j++) {
          if (websites[j].id === siteId) {
            found = true
            break
          }
        }
        if (!found) {
          toRemove.push(tab.id)
        }
      }
    }
    if (toRemove.length > 0) {
      const newTabs: Array<WorkspaceTab> = []
      for (let i = 0; i < TabManager.tabs.length; i++) {
        let remove: boolean = false
        for (let j = 0; j < toRemove.length; j++) {
          if (TabManager.tabs[i].id === toRemove[j]) {
            remove = true
            break
          }
        }
        if (!remove) {
          newTabs.push(TabManager.tabs[i])
        }
      }
      TabManager.tabs = newTabs
    }
  }

  private static notifyTabsChanged(): void {
    if (TabManager.onTabsChangedCallback !== null) {
      TabManager.onTabsChangedCallback()
    }
  }

  private static notifyActiveChanged(): void {
    if (TabManager.onActiveTabChangedCallback !== null) {
      TabManager.onActiveTabChangedCallback()
    }
  }

  static saveState(): void {
    PreferencesUtil.setWorkspaceTabs(TabManager.tabs)
    PreferencesUtil.setActiveTabId(TabManager.activeTabId)
  }
}
