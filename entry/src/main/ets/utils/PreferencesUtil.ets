import { preferences } from '@kit.ArkData'
import { util } from '@kit.ArkTS'
import { common } from '@kit.AbilityKit'
import { hilog } from '@kit.PerformanceAnalysisKit'
import { i18n } from '@kit.LocalizationKit'
import { WorkspaceTab } from '../model/WorkspaceTab'
import { BrowserTab } from '../model/BrowserTab'
import { Sha256Compat } from './Sha256Compat'
import { SCHEME_IDS } from './ThemePalette'

const DOMAIN: number = 0xA000
const TAG: string = 'PreferencesUtil'
const PREFERENCES_NAME: string = 'citeora_prefs'
const KEY_IS_LEFT_OPEN: string = 'isLeftOpen'
const KEY_IS_RIGHT_OPEN: string = 'isRightOpen'
const KEY_SELECTED_FEED_ID: string = 'selectedFeedId'
const KEY_EXPANDED_IDS: string = 'expandedIds'
const KEY_SIDEBAR_ORDER: string = 'layout.sidebarOrder'
const KEY_RECENT_IMPORT_COLLECTIONS: string = 'recentImportCollections'
const KEY_SELECTED_NODE_ID: string = 'selectedNodeId'
const KEY_SELECTED_LOCAL_ARTICLE_ID: string = 'selectedLocalArticleId'
const KEY_FIRST_LAUNCH: string = 'firstLaunch'
const KEY_STORAGE_SETUP_DONE: string = 'storageSetupDone'
const KEY_HELP_GUIDE_SEEN: string = 'helpGuideSeenV1'
const KEY_WORKSPACE_TABS: string = 'workspaceTabs'
const KEY_ACTIVE_TAB_ID: string = 'activeTabId'
const KEY_PROXY_PREFIX: string = 'proxyPrefix'
const KEY_PROBE_URL: string = 'probeUrl'
const KEY_IS_ON_CAMPUS: string = 'isOnCampus'
const KEY_COOKIE_JSON: string = 'cookieJson'
const KEY_STORAGE_URI: string = 'storageUri'
const KEY_STORAGE_MODE: string = 'storageMode'
const KEY_MIGRATION_V2_DONE: string = 'migrationV2Done'
const KEY_EXTERNAL_VIEW_ROOT: string = 'externalViewRoot'
const KEY_EXTERNAL_COLLECTION_DIRS: string = 'externalCollectionDirs'
const KEY_EXTERNAL_ITEM_DIRS: string = 'externalItemDirs'
const KEY_READER_THEME_ID: string = 'readerThemeId'
const KEY_READER_THEME_NAME: string = 'readerThemeName'
const KEY_READER_THEME_BACKGROUND: string = 'readerThemeBackground'
const KEY_READER_THEME_FOREGROUND: string = 'readerThemeForeground'
const KEY_READER_CUSTOM_THEME_SAVED: string = 'readerCustomThemeSaved'
const KEY_LAST_LIBRARY_MAINTENANCE: string = 'lastLibraryMaintenance'
const KEY_COLOR_MODE: string = 'colorMode'
const KEY_COLOR_SCHEME: string = 'colorScheme'
const KEY_APP_LANGUAGE: string = 'appLanguage'
const KEY_STORAGE_NO_PERSIST: string = 'storageNoPersist'
const KEY_TRANSLATE_ENABLED: string = 'translateEnabled'
const KEY_AI_ENABLED: string = 'aiEnabled'
const KEY_BROWSER_TABS: string = 'browser_tabs'
const KEY_BROWSER_ACTIVE_TAB_ID: string = 'browser_active_tab_id'

export class PreferencesUtil {
  private static prefs: preferences.Preferences | null = null

  private static persist(key: string, value: preferences.ValueType): void {
    if (!PreferencesUtil.prefs) {
      hilog.error(DOMAIN, TAG, `Preference write skipped before initialization: ${key}`)
      return
    }
    try {
      PreferencesUtil.prefs.putSync(key, value)
      PreferencesUtil.prefs.flush().catch((e: Error): void => {
        hilog.error(DOMAIN, TAG, `Preference flush failed for ${key}: ${e.message}`)
      })
    } catch (e) {
      hilog.error(DOMAIN, TAG, `Preference write failed for ${key}: ${(e as Error).message}`)
    }
  }

  private static async persistCritical(key: string, value: preferences.ValueType): Promise<void> {
    if (!PreferencesUtil.prefs) {
      throw new Error(`Preferences are not initialized: ${key}`)
    }
    try {
      PreferencesUtil.prefs.putSync(key, value)
      await PreferencesUtil.prefs.flush()
      const persisted: preferences.ValueType = PreferencesUtil.prefs.getSync(key, value)
      if (persisted !== value) {
        throw new Error(`Preference verification failed: ${key}`)
      }
    } catch (e) {
      const message: string = (e as Error).message
      hilog.error(DOMAIN, TAG, `Critical preference write failed for ${key}: ${message}`)
      throw new Error(`Critical preference write failed for ${key}: ${message}`)
    }
  }

  static async init(context: common.UIAbilityContext): Promise<void> {
    try {
      PreferencesUtil.prefs = await preferences.getPreferences(context, PREFERENCES_NAME)
      // Authentication cookies used by publisher WebViews are session data.
      // Erase values written by older versions instead of restoring secrets
      // from an unencrypted Preferences file.
      PreferencesUtil.prefs.putSync(KEY_COOKIE_JSON, '')
      PreferencesUtil.scopeWebDavPreferences()
      await PreferencesUtil.prefs.flush()
      // US5 feature toggles: load the persisted enable flags into AppStorage
      // right after preferences are ready so any @StorageLink binding reads
      // an initialized memory state. Missing keys default to false (toggles
      // ship disabled, SC-010).
      AppStorage.setOrCreate<boolean>(KEY_TRANSLATE_ENABLED, PreferencesUtil.getTranslateEnabled())
      AppStorage.setOrCreate<boolean>(KEY_AI_ENABLED, PreferencesUtil.getAiEnabled())
      AppStorage.setOrCreate<string>('sidebarOrder', PreferencesUtil.getSidebarOrder())
    } catch (e) {
      PreferencesUtil.prefs = null
      const message: string = (e as Error).message
      hilog.error(DOMAIN, TAG, `Preferences initialization failed: ${message}`)
      throw new Error(`Preferences initialization failed: ${message}`)
    }
  }

  static getLayoutNumber(key: string, fallback: number): number {
    try {
      const value = PreferencesUtil.prefs?.getSync('layout.' + key, fallback)
      return typeof value === 'number' && Number.isFinite(value) ? value : fallback
    } catch (_) {
      return fallback
    }
  }

  static setLayoutNumber(key: string, value: number): void {
    PreferencesUtil.persist('layout.' + key, value)
  }

  // A layout or rotation preference is specific to this device. Publish it
  // to the workspace only after the local preferences operation succeeds.
  static async saveDisplaySetting(key: 'deviceLayout' | 'screenDirection', value: number): Promise<boolean> {
    const prefs = PreferencesUtil.prefs
    if (!prefs || !Number.isInteger(value)) return false
    const name = 'layout.' + key
    const previous = PreferencesUtil.getLayoutNumber(key, 0)
    try {
      prefs.putSync(name, value)
      await prefs.flush()
      if (prefs.getSync(name, -1) !== value) throw new Error('Display preference changed')
    } catch (_) {
      try {
        if (prefs.getSync(name, -1) === value) {
          prefs.putSync(name, previous)
          await prefs.flush()
        }
      } catch (_rollback) {
        hilog.warn(DOMAIN, TAG, 'Cannot restore display setting after a save failure')
      }
      return false
    }
    AppStorage.setOrCreate<number>(key, value)
    return true
  }

  // Keep the presentation order local. Category sortOrder, expansion and
  // the workspace/PDF tab order have independent persistence and identities.
  static readonly defaultSidebarOrder: string = 'root_websites,root_library,root_subscriptions'
  private static savingSidebarOrder: boolean = false

  private static normalizeSidebarOrder(value: preferences.ValueType): string {
    const fallback = PreferencesUtil.defaultSidebarOrder
    if (typeof value !== 'string' || value.length !== fallback.length) return fallback
    const keys = value.split(',')
    const roots = fallback.split(',')
    return keys.length === roots.length && roots.every((id: string): boolean => keys.includes(id)) ? value : fallback
  }

  static getSidebarOrder(): string {
    const fallback = PreferencesUtil.defaultSidebarOrder
    try {
      return PreferencesUtil.normalizeSidebarOrder(PreferencesUtil.prefs?.getSync(KEY_SIDEBAR_ORDER, fallback) ?? fallback)
    } catch (_) {
      return fallback
    }
  }

  static async saveSidebarOrder(expected: string, next: string): Promise<boolean> {
    const prefs = PreferencesUtil.prefs
    if (!prefs || PreferencesUtil.savingSidebarOrder || PreferencesUtil.normalizeSidebarOrder(next) !== next) return false
    PreferencesUtil.savingSidebarOrder = true
    try {
      const current = PreferencesUtil.normalizeSidebarOrder(prefs.getSync(KEY_SIDEBAR_ORDER, PreferencesUtil.defaultSidebarOrder))
      if (current !== expected) return false
      if (current === next) return true
      try {
        prefs.putSync(KEY_SIDEBAR_ORDER, next)
        await prefs.flush()
        if (prefs.getSync(KEY_SIDEBAR_ORDER, '') !== next) throw new Error('Sidebar order not persisted')
      } catch (_) {
        // putSync updates a shared in-memory cache even if flush rejects.
        prefs.putSync(KEY_SIDEBAR_ORDER, current)
        await prefs.flush()
        return false
      }
      AppStorage.setOrCreate<string>('sidebarOrder', next)
      return true
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'Sidebar order update failed: ' + (e as Error).message)
      return false
    } finally {
      PreferencesUtil.savingSidebarOrder = false
    }
  }

  static recentBackups(): string[] {
    try {
      const raw = PreferencesUtil.prefs?.getSync('recentLibraryBackups', '[]') as string
      const items = JSON.parse(raw) as string[]
      return Array.isArray(items) ? items.filter((uri: string) => typeof uri === 'string' && !!uri).slice(0, 5) : []
    } catch (_) {
      return []
    }
  }

  static rememberBackup(uri: string): void {
    const list = PreferencesUtil.recentBackups().filter((entry: string) => entry !== uri)
    list.unshift(uri)
    PreferencesUtil.persist('recentLibraryBackups', JSON.stringify(list.slice(0, 5)))
  }

  static getBibKeyRule(): string {
    try {
      return (PreferencesUtil.prefs?.getSync('bibKeyRuleV1', '') as string) ?? ''
    } catch (_) {
      return ''
    }
  }

  static async setBibKeyRule(value: string): Promise<void> {
    const previous: string = PreferencesUtil.getBibKeyRule()
    try {
      await PreferencesUtil.persistCritical('bibKeyRuleV1', value)
    } catch (error) {
      PreferencesUtil.persist('bibKeyRuleV1', previous)
      throw error as Error
    }
  }

  static getCitationFormat(): number {
    try {
      return (PreferencesUtil.prefs?.getSync('citationFormat', 0) as number) ?? 0
    } catch (_) {
      return 0
    }
  }

  static setCitationFormat(value: number): void {
    PreferencesUtil.persist('citationFormat', value)
  }

  static getIsLeftOpen(): boolean {
    if (!PreferencesUtil.prefs) {
      return true
    }
    try {
      return PreferencesUtil.prefs.getSync(KEY_IS_LEFT_OPEN, true) as boolean
    } catch (_e) {
      return true
    }
  }

  static setIsLeftOpen(value: boolean): void {
    PreferencesUtil.persist(KEY_IS_LEFT_OPEN, value)
  }

  static getIsRightOpen(): boolean {
    if (!PreferencesUtil.prefs) {
      return false
    }
    try {
      return PreferencesUtil.prefs.getSync(KEY_IS_RIGHT_OPEN, false) as boolean
    } catch (_e) {
      return false
    }
  }

  static setIsRightOpen(value: boolean): void {
    PreferencesUtil.persist(KEY_IS_RIGHT_OPEN, value)
  }

  static getSelectedFeedId(): number {
    if (!PreferencesUtil.prefs) {
      return 0
    }
    try {
      return PreferencesUtil.prefs.getSync(KEY_SELECTED_FEED_ID, 0) as number
    } catch (_e) {
      return 0
    }
  }

  static setSelectedFeedId(value: number): void {
    PreferencesUtil.persist(KEY_SELECTED_FEED_ID, value)
  }

  static getExpandedIds(): string[] {
    if (!PreferencesUtil.prefs) {
      return []
    }
    try {
      const raw: string = PreferencesUtil.prefs.getSync(KEY_EXPANDED_IDS, '') as string
      if (raw.length === 0) {
        return []
      }
      return raw.split(',')
    } catch (_e) {
      return []
    }
  }

  static setExpandedIds(ids: string[]): void {
    PreferencesUtil.persist(KEY_EXPANDED_IDS, ids.join(','))
  }

  static getRecentImportCollections(): number[] {
    const ids: number[] = []
    const saved: string[] = PreferencesUtil.getStringArray(KEY_RECENT_IMPORT_COLLECTIONS)
    if (!Array.isArray(saved)) return ids
    for (const value of saved) {
      if (typeof value !== 'string' || !/^[1-9]\d*$/.test(value)) continue
      const id: number = Number(value)
      if (Number.isSafeInteger(id) && id > 0 && !ids.includes(id)) ids.push(id)
      if (ids.length === 3) break
    }
    return ids
  }

  static rememberImportCollection(id: number): void {
    if (!Number.isSafeInteger(id) || id <= 0) return
    const recent: number[] = PreferencesUtil.getRecentImportCollections().filter((item: number) => item !== id)
    recent.unshift(id)
    PreferencesUtil.persist(KEY_RECENT_IMPORT_COLLECTIONS,
      JSON.stringify(recent.slice(0, 3).map((item: number) => item.toString())))
  }

  static getSelectedNodeId(): string {
    if (!PreferencesUtil.prefs) {
      return ''
    }
    try {
      return PreferencesUtil.prefs.getSync(KEY_SELECTED_NODE_ID, '') as string
    } catch (_e) {
      return ''
    }
  }

  static setSelectedNodeId(id: string): void {
    PreferencesUtil.persist(KEY_SELECTED_NODE_ID, id)
  }

  static getSelectedLocalArticleId(): number {
    if (!PreferencesUtil.prefs) {
      return 0
    }
    try {
      return PreferencesUtil.prefs.getSync(KEY_SELECTED_LOCAL_ARTICLE_ID, 0) as number
    } catch (_e) {
      return 0
    }
  }

  static setSelectedLocalArticleId(id: number): void {
    PreferencesUtil.persist(KEY_SELECTED_LOCAL_ARTICLE_ID, id)
  }

  static isFirstLaunch(): boolean {
    if (!PreferencesUtil.prefs) {
      return true
    }
    try {
      return PreferencesUtil.prefs.getSync(KEY_FIRST_LAUNCH, true) as boolean
    } catch (_e) {
      return true
    }
  }

  static setFirstLaunchDone(): void {
    PreferencesUtil.persist(KEY_FIRST_LAUNCH, false)
  }

  /**
   * Verified persistence for the first-launch marker. The plain persist()
   * flushes asynchronously, so exiting the app right after the storage
   * setup dialog could lose the flag and re-show the picker on next launch.
   */
  static async setFirstLaunchDoneAndWait(): Promise<void> {
    await PreferencesUtil.persistCritical(KEY_FIRST_LAUNCH, false)
  }

  /**
   * Second, redundant gate for the first-launch storage picker. Written
   * together with firstLaunch via verified writes; either marker surviving
   * is enough to never re-prompt (the sandbox choice has no storageUri
   * fallback, so it relied on this single fragile flag before).
   */
  static isStorageSetupDone(): boolean {
    if (!PreferencesUtil.prefs) {
      return false
    }
    try {
      return PreferencesUtil.prefs.getSync(KEY_STORAGE_SETUP_DONE, false) as boolean
    } catch (_e) {
      return false
    }
  }

  static async setStorageSetupDoneAndWait(): Promise<void> {
    await PreferencesUtil.persistCritical(KEY_STORAGE_SETUP_DONE, true)
  }

  static hasSeenHelpGuide(): boolean {
    if (!PreferencesUtil.prefs) {
      return false
    }
    try {
      return PreferencesUtil.prefs.getSync(KEY_HELP_GUIDE_SEEN, false) as boolean
    } catch (_e) {
      return false
    }
  }

  static setHelpGuideSeen(): void {
    PreferencesUtil.persist(KEY_HELP_GUIDE_SEEN, true)
  }

  static async getWorkspaceTabs(): Promise<Array<WorkspaceTab>> {
    if (!PreferencesUtil.prefs) {
      return [WorkspaceTab.library()]
    }
    try {
      const raw: string = PreferencesUtil.prefs.getSync(KEY_WORKSPACE_TABS, '') as string
      if (raw.length === 0) {
        return [WorkspaceTab.library()]
      }
      const arr: Array<Object> = JSON.parse(raw) as Array<Object>
      if (!Array.isArray(arr)) return [WorkspaceTab.library()]
      const tabs: Array<WorkspaceTab> = []
      for (let i = 0; i < arr.length; i++) {
        const obj: Record<string, Object> = arr[i] as Record<string, Object>
        // A malformed legacy row must not discard the valid tabs after it.
        if (!obj || typeof obj['id'] !== 'string' || typeof obj['type'] !== 'string') continue
        const tab: WorkspaceTab = new WorkspaceTab()
        tab.id = obj['id'] as string
        tab.type = obj['type'] as string
        if (!tab.id || !['library', 'collection', 'subscription', 'feed', 'websites', 'website', 'pdf'].includes(tab.type)) continue
        tab.label = typeof obj['label'] === 'string' ? obj['label'] as string : ''
        const article = obj['articleId']
        tab.articleId = typeof article === 'number' ? article as number :
          (typeof article === 'string' && /^\d+$/.test(article as string) ? Number(article) : 0)
        if (tab.type === 'pdf' && (!Number.isSafeInteger(tab.articleId) || tab.articleId <= 0)) continue
        tab.url = typeof obj['url'] === 'string' ? obj['url'] as string : ''
        tab.isCloseable = typeof obj['isCloseable'] === 'boolean' ? obj['isCloseable'] as boolean : true
        tabs.push(tab)
      }
      return tabs
    } catch (_e) {
      return [WorkspaceTab.library()]
    }
  }

  static setWorkspaceTabs(tabs: Array<WorkspaceTab>): void {
    try {
      const arr: Array<Record<string, string | number | boolean>> = []
      for (let i = 0; i < tabs.length; i++) {
        const obj: Record<string, string | number | boolean> = {
          'id': tabs[i].id,
          'type': tabs[i].type,
          'label': tabs[i].label,
          'articleId': tabs[i].articleId,
          'url': tabs[i].url,
          'isCloseable': tabs[i].isCloseable,
        }
        arr.push(obj)
      }
      PreferencesUtil.persist(KEY_WORKSPACE_TABS, JSON.stringify(arr))
    } catch (e) {
      hilog.error(DOMAIN, TAG, `Workspace serialization failed: ${(e as Error).message}`)
    }
  }

  static getActiveTabId(): string {
    if (!PreferencesUtil.prefs) {
      return 'library'
    }
    try {
      return PreferencesUtil.prefs.getSync(KEY_ACTIVE_TAB_ID, 'library') as string
    } catch (_e) {
      return 'library'
    }
  }

  static setActiveTabId(id: string): void {
    PreferencesUtil.persist(KEY_ACTIVE_TAB_ID, id)
  }

  static async getBrowserTabs(): Promise<Array<BrowserTab>> {
    if (!PreferencesUtil.prefs) {
      return []
    }
    try {
      const raw: string = PreferencesUtil.prefs.getSync(KEY_BROWSER_TABS, '') as string
      if (raw.length === 0) {
        return []
      }
      const arr: Array<Object> = JSON.parse(raw) as Array<Object>
      if (!Array.isArray(arr)) return []
      const tabs: Array<BrowserTab> = []
      for (let i = 0; i < arr.length; i++) {
        const obj: Record<string, Object> = arr[i] as Record<string, Object>
        if (!obj || typeof obj['id'] !== 'string' || typeof obj['url'] !== 'string') continue
        const tab: BrowserTab = new BrowserTab()
        tab.id = obj['id'] as string
        tab.url = obj['url'] as string
        tab.title = typeof obj['title'] === 'string' ? obj['title'] as string : ''
        // Start-page tabs (empty URL) are intentionally not persisted; skip
        // malformed entries with a missing id or url.
        if (tab.id.length > 0 && tab.url.length > 0) {
          tabs.push(tab)
        }
      }
      return tabs
    } catch (_e) {
      return []
    }
  }

  static setBrowserTabs(tabs: Array<BrowserTab>): void {
    try {
      const arr: Array<Record<string, string>> = []
      for (let i = 0; i < tabs.length; i++) {
        // Start-page tabs (empty URL) are runtime-only and never persisted.
        if (tabs[i].url.length === 0) {
          continue
        }
        const obj: Record<string, string> = {
          'id': tabs[i].id,
          'url': tabs[i].url,
          'title': tabs[i].title,
        }
        arr.push(obj)
      }
      PreferencesUtil.persist(KEY_BROWSER_TABS, JSON.stringify(arr))
    } catch (e) {
      hilog.error(DOMAIN, TAG, `Browser tabs serialization failed: ${(e as Error).message}`)
    }
  }

  static getBrowserActiveTabId(): string {
    if (!PreferencesUtil.prefs) {
      return ''
    }
    try {
      return PreferencesUtil.prefs.getSync(KEY_BROWSER_ACTIVE_TAB_ID, '') as string
    } catch (_e) {
      return ''
    }
  }

  static setBrowserActiveTabId(id: string): void {
    PreferencesUtil.persist(KEY_BROWSER_ACTIVE_TAB_ID, id)
  }

  static getProxyPrefix(): string {
    if (!PreferencesUtil.prefs) {
      return ''
    }
    try {
      return PreferencesUtil.prefs.getSync(KEY_PROXY_PREFIX, '') as string
    } catch (_e) {
      return ''
    }
  }

  static setProxyPrefix(value: string): void {
    PreferencesUtil.persist(KEY_PROXY_PREFIX, value)
  }

  static getProbeUrl(): string {
    if (!PreferencesUtil.prefs) {
      return ''
    }
    try {
      return PreferencesUtil.prefs.getSync(KEY_PROBE_URL, '') as string
    } catch (_e) {
      return ''
    }
  }

  static setProbeUrl(value: string): void {
    PreferencesUtil.persist(KEY_PROBE_URL, value)
  }

  static getIsOnCampus(): boolean {
    if (!PreferencesUtil.prefs) {
      return false
    }
    try {
      return PreferencesUtil.prefs.getSync(KEY_IS_ON_CAMPUS, false) as boolean
    } catch (_e) {
      return false
    }
  }

  static setIsOnCampus(value: boolean): void {
    PreferencesUtil.persist(KEY_IS_ON_CAMPUS, value)
  }

  static getCookieJson(): string {
    // Kept as a compatibility API for callers compiled against older builds.
    // Cookies are deliberately never read from persistent storage.
    return ''
  }

  static setCookieJson(_value: string): void {
    PreferencesUtil.persist(KEY_COOKIE_JSON, '')
  }

  static getStorageUri(): string {
    if (!PreferencesUtil.prefs) {
      return ''
    }
    try {
      return PreferencesUtil.prefs.getSync(KEY_STORAGE_URI, '') as string
    } catch (_e) {
      return ''
    }
  }

  static setStorageUri(value: string): void {
    PreferencesUtil.persist(KEY_STORAGE_URI, value)
  }

  static async setStorageUriAndWait(value: string): Promise<void> {
    await PreferencesUtil.persistCritical(KEY_STORAGE_URI, value)
  }

  static getStorageMode(): string {
    if (!PreferencesUtil.prefs) {
      return 'sandbox'
    }
    try {
      return PreferencesUtil.prefs.getSync(KEY_STORAGE_MODE, 'sandbox') as string
    } catch (_e) {
      return 'sandbox'
    }
  }

  static setStorageMode(value: string): void {
    PreferencesUtil.persist(KEY_STORAGE_MODE, value)
    // When switching back to sandbox mode, clear the no-persist flag
    if (value === 'sandbox') {
      PreferencesUtil.persist(KEY_STORAGE_NO_PERSIST, false)
    }
  }

  static async setStorageModeAndWait(value: string): Promise<void> {
    await PreferencesUtil.persistCritical(KEY_STORAGE_MODE, value)
  }

  static getExternalViewRoot(): string {
    if (!PreferencesUtil.prefs) {
      return ''
    }
    try {
      return PreferencesUtil.prefs.getSync(KEY_EXTERNAL_VIEW_ROOT, '') as string
    } catch (_e) {
      return ''
    }
  }

  static getExternalCollectionDirs(): Array<string> {
    return PreferencesUtil.getStringArray(KEY_EXTERNAL_COLLECTION_DIRS)
  }

  static getExternalItemDirs(): Array<string> {
    return PreferencesUtil.getStringArray(KEY_EXTERNAL_ITEM_DIRS)
  }

  static setExternalManagedPaths(
    rootUri: string,
    collectionDirs: Array<string>,
    itemDirs: Array<string>
  ): void {
    try {
      if (!PreferencesUtil.prefs) {
        hilog.error(DOMAIN, TAG, 'External managed path write skipped before initialization')
        return
      }
      PreferencesUtil.prefs.putSync(KEY_EXTERNAL_VIEW_ROOT, rootUri)
      PreferencesUtil.prefs.putSync(KEY_EXTERNAL_COLLECTION_DIRS, JSON.stringify(collectionDirs))
      PreferencesUtil.prefs.putSync(KEY_EXTERNAL_ITEM_DIRS, JSON.stringify(itemDirs))
      PreferencesUtil.prefs.flush().catch((e: Error): void => {
        hilog.error(DOMAIN, TAG, `External managed path flush failed: ${e.message}`)
      })
    } catch (e) {
      hilog.error(DOMAIN, TAG, `External managed path write failed: ${(e as Error).message}`)
    }
  }

  static async setExternalManagedPathsAndWait(
    rootUri: string,
    collectionDirs: Array<string>,
    itemDirs: Array<string>
  ): Promise<void> {
    if (!PreferencesUtil.prefs) throw new Error('Preferences are not initialized')
    const collectionJson: string = JSON.stringify(collectionDirs)
    const itemJson: string = JSON.stringify(itemDirs)
    try {
      PreferencesUtil.prefs.putSync(KEY_EXTERNAL_VIEW_ROOT, rootUri)
      PreferencesUtil.prefs.putSync(KEY_EXTERNAL_COLLECTION_DIRS, collectionJson)
      PreferencesUtil.prefs.putSync(KEY_EXTERNAL_ITEM_DIRS, itemJson)
      await PreferencesUtil.prefs.flush()
      const persistedRoot: string = PreferencesUtil.prefs.getSync(KEY_EXTERNAL_VIEW_ROOT, '') as string
      const persistedCollections: string =
        PreferencesUtil.prefs.getSync(KEY_EXTERNAL_COLLECTION_DIRS, '') as string
      const persistedItems: string = PreferencesUtil.prefs.getSync(KEY_EXTERNAL_ITEM_DIRS, '') as string
      if (persistedRoot !== rootUri || persistedCollections !== collectionJson || persistedItems !== itemJson) {
        throw new Error('External managed path verification failed')
      }
    } catch (e) {
      const message: string = (e as Error).message
      hilog.error(DOMAIN, TAG, `Critical external managed path write failed: ${message}`)
      throw new Error(`Critical external managed path write failed: ${message}`)
    }
  }

  private static getStringArray(key: string): Array<string> {
    if (!PreferencesUtil.prefs) {
      return []
    }
    try {
      const raw: string = PreferencesUtil.prefs.getSync(key, '') as string
      if (raw.length === 0) {
        return []
      }
      return JSON.parse(raw) as Array<string>
    } catch (_e) {
      return []
    }
  }

  static isMigrationV2Done(): boolean {
    if (!PreferencesUtil.prefs) {
      return false
    }
    try {
      return PreferencesUtil.prefs.getSync(KEY_MIGRATION_V2_DONE, false) as boolean
    } catch (_e) {
      return false
    }
  }

  static setMigrationV2Done(done: boolean): void {
    PreferencesUtil.persist(KEY_MIGRATION_V2_DONE, done)
  }

  static async setMigrationV2DoneAndWait(done: boolean): Promise<void> {
    await PreferencesUtil.persistCritical(KEY_MIGRATION_V2_DONE, done)
  }

  static getLastLibraryMaintenance(): number {
    if (!PreferencesUtil.prefs) return 0
    try {
      return PreferencesUtil.prefs.getSync(KEY_LAST_LIBRARY_MAINTENANCE, 0) as number
    } catch (_e) {
      return 0
    }
  }

  static async setLastLibraryMaintenanceAndWait(value: number): Promise<void> {
    await PreferencesUtil.persistCritical(KEY_LAST_LIBRARY_MAINTENANCE, value)
  }

  static getReaderThemeId(): string {
    if (!PreferencesUtil.prefs) {
      return 'original'
    }
    try {
      return PreferencesUtil.prefs.getSync(KEY_READER_THEME_ID, 'original') as string
    } catch (_e) {
      return 'original'
    }
  }

  static getReaderThemeName(): string {
    if (!PreferencesUtil.prefs) {
      return ''
    }
    try {
      return PreferencesUtil.prefs.getSync(KEY_READER_THEME_NAME, '') as string
    } catch (_e) {
      return ''
    }
  }

  static getReaderThemeBackground(): string {
    if (!PreferencesUtil.prefs) {
      return '#ECEFF4'
    }
    try {
      return PreferencesUtil.prefs.getSync(KEY_READER_THEME_BACKGROUND, '#ECEFF4') as string
    } catch (_e) {
      return '#ECEFF4'
    }
  }

  static getReaderThemeForeground(): string {
    if (!PreferencesUtil.prefs) {
      return '#3B4252'
    }
    try {
      return PreferencesUtil.prefs.getSync(KEY_READER_THEME_FOREGROUND, '#3B4252') as string
    } catch (_e) {
      return '#3B4252'
    }
  }

  static hasReaderCustomTheme(): boolean {
    if (!PreferencesUtil.prefs) {
      return false
    }
    try {
      return PreferencesUtil.prefs.getSync(KEY_READER_CUSTOM_THEME_SAVED, false) as boolean
    } catch (_e) {
      return false
    }
  }

  static setReaderTheme(id: string, name: string, background: string, foreground: string): void {
    try {
      if (!PreferencesUtil.prefs) {
        hilog.error(DOMAIN, TAG, 'Reader theme write skipped before initialization')
        return
      }
      PreferencesUtil.prefs.putSync(KEY_READER_THEME_ID, id)
      PreferencesUtil.prefs.putSync(KEY_READER_THEME_NAME, name)
      PreferencesUtil.prefs.putSync(KEY_READER_THEME_BACKGROUND, background)
      PreferencesUtil.prefs.putSync(KEY_READER_THEME_FOREGROUND, foreground)
      if (id === 'custom') {
        PreferencesUtil.prefs.putSync(KEY_READER_CUSTOM_THEME_SAVED, true)
      }
      PreferencesUtil.prefs.flush().catch((e: Error): void => {
        hilog.error(DOMAIN, TAG, `Reader theme flush failed: ${e.message}`)
      })
    } catch (e) {
      hilog.error(DOMAIN, TAG, `Reader theme write failed: ${(e as Error).message}`)
    }
  }

  static deleteReaderCustomTheme(): void {
    try {
      if (!PreferencesUtil.prefs) {
        hilog.error(DOMAIN, TAG, 'Reader theme delete skipped before initialization')
        return
      }
      const activeId: string = PreferencesUtil.prefs.getSync(KEY_READER_THEME_ID, 'original') as string
      PreferencesUtil.prefs.putSync(KEY_READER_CUSTOM_THEME_SAVED, false)
      PreferencesUtil.prefs.putSync(KEY_READER_THEME_NAME, '')
      PreferencesUtil.prefs.putSync(KEY_READER_THEME_BACKGROUND, '#ECEFF4')
      PreferencesUtil.prefs.putSync(KEY_READER_THEME_FOREGROUND, '#3B4252')
      if (activeId === 'custom') {
        PreferencesUtil.prefs.putSync(KEY_READER_THEME_ID, 'original')
      }
      PreferencesUtil.prefs.flush().catch((e: Error): void => {
        hilog.error(DOMAIN, TAG, `Reader theme delete flush failed: ${e.message}`)
      })
    } catch (e) {
      hilog.error(DOMAIN, TAG, `Reader theme delete failed: ${(e as Error).message}`)
    }
  }

  static getColorMode(): string {
    if (!PreferencesUtil.prefs) {
      return 'auto'
    }
    try {
      return PreferencesUtil.prefs.getSync(KEY_COLOR_MODE, 'auto') as string
    } catch (_e) {
      return 'auto'
    }
  }

  static setColorMode(value: string): void {
    if (value !== 'auto' && value !== 'light' && value !== 'dark') {
      hilog.warn(DOMAIN, TAG, `Invalid color mode: ${value}, falling back to auto`)
      value = 'auto'
    }
    PreferencesUtil.persist(KEY_COLOR_MODE, value)
  }

  static getColorScheme(): string {
    if (!PreferencesUtil.prefs) {
      return 'A'
    }
    try {
      const value: string = PreferencesUtil.prefs.getSync(KEY_COLOR_SCHEME, 'A') as string
      // Migrate legacy E/F to A
      if (!SCHEME_IDS.includes(value)) {
        PreferencesUtil.setColorScheme('A')
        return 'A'
      }
      return value
    } catch (_e) {
      return 'A'
    }
  }

  static setColorScheme(value: string): void {
    if (!SCHEME_IDS.includes(value)) {
      hilog.warn(DOMAIN, TAG, `Invalid color scheme: ${value}, falling back to A`)
      value = 'A'
    }
    PreferencesUtil.persist(KEY_COLOR_SCHEME, value)
  }

  static getRightPaneMode(): string {
    if (!PreferencesUtil.prefs) return 'detail'
    try {
      return PreferencesUtil.prefs.getSync('rightPaneMode', 'detail') as string
    } catch (_e) {
      return 'detail'
    }
  }

  static setRightPaneMode(value: string): void {
    const mode: string = value === 'notes' || value === 'ai' ? value : 'detail'
    PreferencesUtil.persist('rightPaneMode', mode)
  }

  static getAiEndpointUrl(): string {
    if (!PreferencesUtil.prefs) return ''
    try { return PreferencesUtil.prefs.getSync('aiEndpointUrl', '') as string } catch (_e) { return '' }
  }

  static setAiEndpointUrl(v: string): void { PreferencesUtil.persist('aiEndpointUrl', v) }

  static getAiApiKey(): string {
    if (!PreferencesUtil.prefs) return ''
    try { return PreferencesUtil.prefs.getSync('aiApiKey', '') as string } catch (_e) { return '' }
  }

  static setAiApiKey(v: string): void { PreferencesUtil.persist('aiApiKey', v) }

  static getAiExtraKeys(): string {
    if (!PreferencesUtil.prefs) return ''
    try { return PreferencesUtil.prefs.getSync('aiExtraKeys', '') as string } catch (_e) { return '' }
  }

  static setAiExtraKeys(v: string): void { PreferencesUtil.persist('aiExtraKeys', v) }

  static getAiModel(): string {
    if (!PreferencesUtil.prefs) return ''
    try { return PreferencesUtil.prefs.getSync('aiModel', '') as string } catch (_e) { return '' }
  }

  static setAiModel(v: string): void { PreferencesUtil.persist('aiModel', v) }

  static getAiKeyCursor(): number {
    if (!PreferencesUtil.prefs) return 0
    try { return PreferencesUtil.prefs.getSync('aiKeyCursor', 0) as number } catch (_e) { return 0 }
  }

  static setAiKeyCursor(v: number): void { PreferencesUtil.persist('aiKeyCursor', v) }

  static getAiEndpoints(): string {
    if (!PreferencesUtil.prefs) return ''
    try { return PreferencesUtil.prefs.getSync('aiEndpoints', '') as string } catch (_e) { return '' }
  }

  static setAiEndpoints(v: string): void { PreferencesUtil.persist('aiEndpoints', v) }

  static getActiveAiEndpointId(): string {
    if (!PreferencesUtil.prefs) return ''
    try { return PreferencesUtil.prefs.getSync('aiActiveEndpointId', '') as string } catch (_e) { return '' }
  }

  static setActiveAiEndpointId(v: string): void { PreferencesUtil.persist('aiActiveEndpointId', v) }

  static getAiRouteStrategy(): string {
    if (!PreferencesUtil.prefs) return 'roundRobin'
    try { return PreferencesUtil.prefs.getSync('aiRouteStrategy', 'roundRobin') as string } catch (_e) { return 'roundRobin' }
  }

  static setAiRouteStrategy(v: string): void { PreferencesUtil.persist('aiRouteStrategy', v) }

  static getAiMaxSwitch(): number {
    if (!PreferencesUtil.prefs) return 3
    try { return PreferencesUtil.prefs.getSync('aiMaxSwitch', 3) as number } catch (_e) { return 3 }
  }

  static setAiMaxSwitch(v: number): void { PreferencesUtil.persist('aiMaxSwitch', v) }

  static getAiFormat(): string {
    if (!PreferencesUtil.prefs) return 'openai'
    try { return PreferencesUtil.prefs.getSync('aiFormat', 'openai') as string } catch (_e) { return 'openai' }
  }

  static setAiFormat(v: string): void { PreferencesUtil.persist('aiFormat', v) }

  static getPdfTextCache(articleId: number): string {
    if (!PreferencesUtil.prefs) return ''
    try { return PreferencesUtil.prefs.getSync('pdfText_' + articleId, '') as string } catch (_e) { return '' }
  }

  static setPdfTextCache(articleId: number, text: string): void {
    PreferencesUtil.persist('pdfText_' + articleId, text)
  }

  /** Legacy full-text key removal after migration into PdfTextCache files. */
  static removePdfTextCache(articleId: number): void {
    if (!PreferencesUtil.prefs) return
    try {
      PreferencesUtil.prefs.deleteSync('pdfText_' + articleId)
      PreferencesUtil.prefs.flush().catch((_e: Error): void => {
      })
    } catch (_e) {
    }
  }

  static getAiTemperature(): number {
    if (!PreferencesUtil.prefs) return -1
    try { return PreferencesUtil.prefs.getSync('aiTemperature', -1) as number } catch (_e) { return -1 }
  }

  static setAiTemperature(v: number): void { PreferencesUtil.persist('aiTemperature', v) }

  static getAiMaxTokensOverride(): number {
    if (!PreferencesUtil.prefs) return 0
    try { return PreferencesUtil.prefs.getSync('aiMaxTokensOverride', 0) as number } catch (_e) { return 0 }
  }

  static setAiMaxTokensOverride(v: number): void { PreferencesUtil.persist('aiMaxTokensOverride', v) }

  /**
   * Task-to-endpoint routing map, JSON:
   * { summary|followup|mindmap|reviewFill|reviewSummary: {endpointId, model} }.
   * An empty object means every task uses the active endpoint.
   */
  static getAiTaskModelMap(): string {
    if (!PreferencesUtil.prefs) return ''
    try { return PreferencesUtil.prefs.getSync('aiTaskModelMap', '') as string } catch (_e) { return '' }
  }

  static setAiTaskModelMap(v: string): void { PreferencesUtil.persist('aiTaskModelMap', v) }

  /** Batch summaries: skip articles that already carry an AI summary block. */
  static getAiSkipExistingSummary(): boolean {
    if (!PreferencesUtil.prefs) return false
    try { return PreferencesUtil.prefs.getSync('aiSkipExistingSummary', false) as boolean } catch (_e) { return false }
  }

  static setAiSkipExistingSummary(v: boolean): void { PreferencesUtil.persist('aiSkipExistingSummary', v) }

  static getAiMindmapPrompt(): string {
    if (!PreferencesUtil.prefs) return ''
    try { return PreferencesUtil.prefs.getSync('aiMindmapPrompt', '') as string } catch (_e) { return '' }
  }

  static setAiMindmapPrompt(v: string): void { PreferencesUtil.persist('aiMindmapPrompt', v) }

  static getAiSummaryPrompt(): string {
    if (!PreferencesUtil.prefs) return ''
    try { return PreferencesUtil.prefs.getSync('aiSummaryPrompt', '') as string } catch (_e) { return '' }
  }

  static setAiSummaryPrompt(v: string): void { PreferencesUtil.persist('aiSummaryPrompt', v) }

  static getAppLanguage(): string {
    if (!PreferencesUtil.prefs) {
      return 'auto'
    }
    try {
      return PreferencesUtil.prefs.getSync(KEY_APP_LANGUAGE, 'auto') as string
    } catch (_e) {
      return 'auto'
    }
  }

  static setAppLanguage(value: string): void {
    if (value !== 'auto' && value !== 'zh-Hans' && value !== 'en-Latn-US') {
      hilog.warn(DOMAIN, TAG, `Invalid app language: ${value}, falling back to auto`)
      value = 'auto'
    }
    PreferencesUtil.persist(KEY_APP_LANGUAGE, value)
  }

  static getStorageNoPersist(): boolean {
    if (!PreferencesUtil.prefs) {
      return false
    }
    try {
      return PreferencesUtil.prefs.getSync(KEY_STORAGE_NO_PERSIST, false) as boolean
    } catch (_e) {
      return false
    }
  }

  static setStorageNoPersist(value: boolean): void {
    PreferencesUtil.persist(KEY_STORAGE_NO_PERSIST, value)
  }

  /** Recent AI activity entry for the dashboard list (kind: summary|mindmap|followup). */
  static addAiActivity(kind: string, title: string, ok: boolean): void {
    let entries: Array<Object> = []
    try {
      const raw: string = PreferencesUtil.prefs ?
        PreferencesUtil.prefs.getSync('aiActivityLog', '[]') as string : '[]'
      if (raw.length > 0) {
        entries = JSON.parse(raw) as Array<Object>
      }
    } catch (_e) {
      entries = []
    }
    const rec: Record<string, Object> = {}
    rec['k'] = kind
    rec['t'] = title.length > 80 ? title.substring(0, 80) : title
    rec['s'] = ok ? '1' : '0'
    rec['m'] = PreferencesUtil.getAiModel()
    rec['ts'] = Date.now()
    entries.unshift(rec)
    while (entries.length > 12) {
      entries.pop()
    }
    PreferencesUtil.persist('aiActivityLog', JSON.stringify(entries))
  }

  static getAiActivities(): string {
    if (!PreferencesUtil.prefs) {
      return '[]'
    }
    try {
      return PreferencesUtil.prefs.getSync('aiActivityLog', '[]') as string
    } catch (_e) {
      return '[]'
    }
  }

  /** Summary conversation mode: single | multiConcat | multiSum. */
  static getAiSummaryMode(): string {
    if (!PreferencesUtil.prefs) {
      return 'single'
    }
    try {
      return PreferencesUtil.prefs.getSync('aiSummaryMode', 'single') as string
    } catch (_e) {
      return 'single'
    }
  }

  static setAiSummaryMode(v: string): void { PreferencesUtil.persist('aiSummaryMode', v) }

  /** Custom multi-round prompts JSON ([{title,prompt}]); empty = built-in four rounds. */
  static getAiRoundPrompts(): string {
    if (!PreferencesUtil.prefs) {
      return ''
    }
    try {
      return PreferencesUtil.prefs.getSync('aiRoundPrompts', '') as string
    } catch (_e) {
      return ''
    }
  }

  static setAiRoundPrompts(v: string): void { PreferencesUtil.persist('aiRoundPrompts', v) }

  static getAiReviewTableTemplate(): string {
    if (!PreferencesUtil.prefs) {
      return ''
    }
    try {
      return PreferencesUtil.prefs.getSync('aiReviewTableTemplate', '') as string
    } catch (_e) {
      return ''
    }
  }

  static setAiReviewTableTemplate(v: string): void { PreferencesUtil.persist('aiReviewTableTemplate', v) }

  static getAiReviewFillPrompt(): string {
    if (!PreferencesUtil.prefs) {
      return ''
    }
    try {
      return PreferencesUtil.prefs.getSync('aiReviewFillPrompt', '') as string
    } catch (_e) {
      return ''
    }
  }

  static setAiReviewFillPrompt(v: string): void { PreferencesUtil.persist('aiReviewFillPrompt', v) }

  static getAiReviewSummaryPrompt(): string {
    if (!PreferencesUtil.prefs) {
      return ''
    }
    try {
      return PreferencesUtil.prefs.getSync('aiReviewSummaryPrompt', '') as string
    } catch (_e) {
      return ''
    }
  }

  static setAiReviewSummaryPrompt(v: string): void { PreferencesUtil.persist('aiReviewSummaryPrompt', v) }

  static getPdfReadPage(articleId: number, attachmentId?: string): number {
    try {
      const key = 'pdfReadPage_' + articleId + (attachmentId ? '_' + attachmentId : '')
      return PreferencesUtil.prefs ? PreferencesUtil.prefs.getSync(key, 1) as number : 1
    } catch (_e) {
      return 1
    }
  }

  static setPdfReadPage(articleId: number, page: number, attachmentId?: string): void {
    // The tab overview uses the last position across versions. The reader
    // itself must not inherit a stale position if its DB row is missing.
    PreferencesUtil.persist('pdfReadPage_' + articleId, page)
    if (attachmentId) PreferencesUtil.persist('pdfReadPage_' + articleId + '_' + attachmentId, page)
  }

  static getReaderZoomScale(): number {
    try {
      return PreferencesUtil.prefs ?
        PreferencesUtil.prefs.getSync('readerZoomScale', 1.0) as number : 1.0
    } catch (_e) {
      return 1.0
    }
  }

  static setReaderZoomScale(scale: number): void {
    PreferencesUtil.persist('readerZoomScale', scale)
  }

  static getReaderFitMode(): string {
    try {
      return PreferencesUtil.prefs ?
        PreferencesUtil.prefs.getSync('readerFitMode', 'width') as string : 'width'
    } catch (_e) {
      return 'width'
    }
  }

  static setReaderFitMode(mode: string): void {
    PreferencesUtil.persist('readerFitMode', mode)
  }

  static getReaderViewMode(): string {
    try {
      return PreferencesUtil.prefs ?
        PreferencesUtil.prefs.getSync('readerViewMode', 'continuous') as string : 'continuous'
    } catch (_e) {
      return 'continuous'
    }
  }

  static setReaderViewMode(mode: string): void {
    PreferencesUtil.persist('readerViewMode', mode)
  }

  static getPdfSidebar(articleId: number, attachmentId: string): string {
    try {
      const key = 'pdfSidebar_' + articleId + '_' + attachmentId
      const value = PreferencesUtil.prefs?.getSync(key, '') as string
      return value === 'outline' || value === 'thumbs' || value === 'marks' ? value : ''
    } catch (_) {
      return ''
    }
  }

  static setPdfSidebar(articleId: number, attachmentId: string, mode: string): void {
    if (articleId > 0) PreferencesUtil.persist('pdfSidebar_' + articleId + '_' + attachmentId, mode)
  }

  static getReaderSidebarMode(): string {
    try {
      return PreferencesUtil.prefs ?
        PreferencesUtil.prefs.getSync('readerSidebarMode', '') as string : ''
    } catch (_e) {
      return ''
    }
  }

  static setReaderSidebarMode(mode: string): void {
    PreferencesUtil.persist('readerSidebarMode', mode)
  }

  /** Exactly one cloud provider is active. Provider-specific credentials and
   * watermarks remain stored when the user switches providers. */
  static getCloudProvider(): string {
    try {
      const stored: string = PreferencesUtil.prefs ?
        PreferencesUtil.prefs.getSync('cloudProvider', 'webdav') as string : 'webdav'
      return stored === 'huawei' ? 'huawei' : 'webdav'
    } catch (_e) {
      return 'webdav'
    }
  }

  static setCloudProvider(provider: string): void {
    PreferencesUtil.persist('cloudProvider', provider === 'huawei' ? 'huawei' : 'webdav')
  }

  /** Whether the user completed 测试并连接 (or an equivalent successful
   * probe) for the active provider. Survives restarts so the connected UI
   * does not depend on a sync having produced a timestamp. */
  static getCloudConnectedFlag(): boolean {
    try {
      return PreferencesUtil.prefs ?
        PreferencesUtil.prefs.getSync(PreferencesUtil.cloudStateKey('cloudConnectedFlag', 'huaweiCloudConnectedFlag'),
          PreferencesUtil.getCloudLastSuccessAt() > 0) as boolean : false
    } catch (_e) {
      return false
    }
  }

  static setCloudConnectedFlag(connected: boolean): void {
    PreferencesUtil.persist(PreferencesUtil.cloudStateKey('cloudConnectedFlag', 'huaweiCloudConnectedFlag'), connected)
  }

  /** Cumulative count of PDFs pulled from the cloud on this device — the
   * restore-progress view uses it to show how far recovery has come. */
  static getCloudPdfPulledTotal(): number {
    try {
      return PreferencesUtil.prefs ?
        PreferencesUtil.prefs.getSync(PreferencesUtil.cloudStateKey(
          'cloudPdfPulledTotal', 'huaweiCloudPdfPulledTotal'), 0) as number : 0
    } catch (_e) {
      return 0
    }
  }

  static addCloudPdfPulledTotal(n: number): void {
    try {
      const total: number = PreferencesUtil.getCloudPdfPulledTotal()
      PreferencesUtil.persist(PreferencesUtil.cloudStateKey(
        'cloudPdfPulledTotal', 'huaweiCloudPdfPulledTotal'), total + n)
    } catch (_e) {
    }
  }

  private static webDavTarget: string = ''
  private static webDavScope: string = ''

  /** Scope local validators and object records to the remote destination.
   * No credentials are included in keys. A password change keeps the same
   * destination. Legacy unscoped WebDAV records cannot prove their origin. */
  static cloudTargetPrefix(): string {
    if (PreferencesUtil.getCloudProvider() === 'huawei') return 'huawei|'
    return PreferencesUtil.webDavPrefix()
  }

  // This marker covers catalog edits that have no cloud_sync_events row.
  // Positive means pending. A negative receipt retains the generation so a
  // later change cannot be cleared by a duplicate or late acknowledgment.
  private static cloudCatalogMarker(scope: string): number | undefined {
    if (!scope || !PreferencesUtil.prefs || scope !== PreferencesUtil.cloudTargetPrefix()) return 0
    try {
      const value = PreferencesUtil.prefs.getSync(scope + 'catalogRevision.v1', 0) as number
      return Number.isSafeInteger(value) ? value : undefined
    } catch (_unavailable) {
      return undefined
    }
  }

  // An unknown revision must bypass the unchanged-catalog shortcut but can never be acknowledged.
  static getPendingCloudCatalog(scope: string): number {
    try {
      const revision = PreferencesUtil.cloudCatalogMarker(scope)
      return revision === undefined ? -1 : Math.max(0, revision)
    } catch (_unavailable) {
      return -1
    }
  }

  private static writeCloudCatalogMarker(scope: string, value: number, checkpoint: boolean): boolean {
    const store = PreferencesUtil.prefs
    if (!store || !scope || scope !== PreferencesUtil.cloudTargetPrefix()) return false
    const key = scope + 'catalogRevision.v1'
    try {
      store.putSync(key, value)
      if (checkpoint) store.flushSync()
      return true
    } catch (_unavailable) {
      // Retain the workspace fallback and also request an asynchronous flush.
      PreferencesUtil.persist(key, value)
      return false
    }
  }

  static markCloudCatalogPending(scope: string): boolean {
    try {
      const previous = PreferencesUtil.cloudCatalogMarker(scope)
      if (previous === undefined) return false
      const revision = Math.abs(previous) + 1
      // Persist the first notification before the debounce interval. Further
      // edits only need a new in-process revision to invalidate older receipts.
      // After a restart, any positive generation republishes the latest data.
      return PreferencesUtil.writeCloudCatalogMarker(scope, revision, previous <= 0)
    } catch (_unavailable) {
      hilog.warn(DOMAIN, TAG, 'Could not persist the pending catalog change')
      return false
    }
  }

  static confirmCloudCatalog(scope: string, revision: number): void {
    if (revision > 0 && revision === PreferencesUtil.getPendingCloudCatalog(scope)) {
      PreferencesUtil.writeCloudCatalogMarker(scope, -revision, true)
    }
  }

  private static webDavPrefix(): string {
    const target: string = JSON.stringify([
      PreferencesUtil.getCloudServer().trim().replace(/\/+$/, ''),
      PreferencesUtil.getCloudUser().trim(),
      PreferencesUtil.getCloudRemoteDir().trim().split('/').filter((v: string): boolean => v.length > 0).join('/')
    ])
    if (target !== PreferencesUtil.webDavTarget) {
      PreferencesUtil.webDavScope = 'webdav|' + Sha256Compat.hashSmallStringSync(target).substring(0, 32) + '|'
      PreferencesUtil.webDavTarget = target
    }
    return PreferencesUtil.webDavScope
  }

  private static cloudStateKey(webDavKey: string, huaweiKey: string): string {
    if (PreferencesUtil.getCloudProvider() === 'huawei') return huaweiKey
    if (webDavKey === 'cloudAppPassword' || webDavKey === 'cloudProbeIntervalMin') return webDavKey
    return PreferencesUtil.cloudTargetPrefix() + webDavKey
  }

  // Migrate provider-wide preferences once, before a destination can be edited.
  // A legacy global connection flag does not prove that this target was verified.
  private static scopeWebDavPreferences(): void {
    try {
      const store = PreferencesUtil.prefs
      if (!store || store.getSync('webDavPreferencesScoped', false) === true) return
      const prefix = PreferencesUtil.webDavPrefix()
      for (const key of ['cloudAutoSyncEnabled', 'cloudConflictStrategy', 'cloudActivityLog']) {
        if (store.hasSync(key) && !store.hasSync(prefix + key)) {
          store.putSync(prefix + key, store.getSync(key, key === 'cloudAutoSyncEnabled' ? true : ''))
        }
      }
      store.putSync('webDavPreferencesScoped', true)
    } catch (_) {
      // A failed migration must not prevent local startup. Keep the legacy
      // records intact so a later initialization can safely retry.
      hilog.warn(DOMAIN, TAG, 'Could not migrate WebDAV sync preferences')
    }
  }

  static getCloudServer(): string {
    try {
      return PreferencesUtil.prefs ?
        PreferencesUtil.prefs.getSync('cloudServer', 'https://dav.jianguoyun.com/dav/') as string :
        'https://dav.jianguoyun.com/dav/'
    } catch (_e) {
      return 'https://dav.jianguoyun.com/dav/'
    }
  }

  static setCloudServer(v: string): void {
    PreferencesUtil.persist('cloudServer', v)
  }

  static getCloudUser(): string {
    try {
      return PreferencesUtil.prefs ? PreferencesUtil.prefs.getSync('cloudUser', '') as string : ''
    } catch (_e) {
      return ''
    }
  }

  static setCloudUser(v: string): void {
    PreferencesUtil.persist('cloudUser', v)
  }

  static getCloudAppPassword(): string {
    try {
      const key: string = PreferencesUtil.cloudStateKey(
        'cloudAppPassword', 'huaweiCloudAppPassword')
      return PreferencesUtil.prefs ? PreferencesUtil.prefs.getSync(key, '') as string : ''
    } catch (_e) {
      return ''
    }
  }

  static setCloudAppPassword(v: string): void {
    PreferencesUtil.persist(
      PreferencesUtil.cloudStateKey('cloudAppPassword', 'huaweiCloudAppPassword'), v)
  }

  static getCloudRemoteDir(): string {
    try {
      return PreferencesUtil.prefs ? PreferencesUtil.prefs.getSync('cloudRemoteDir', 'Citeora') as string : 'Citeora'
    } catch (_e) {
      return 'Citeora'
    }
  }

  static setCloudRemoteDir(v: string): void {
    PreferencesUtil.persist('cloudRemoteDir', v)
  }

  static getCloudLastSyncAt(): number {
    try {
      const key: string = PreferencesUtil.cloudStateKey('cloudLastSyncAt', 'huaweiCloudLastSyncAt')
      return PreferencesUtil.prefs ? PreferencesUtil.prefs.getSync(key, 0) as number : 0
    } catch (_e) {
      return 0
    }
  }

  static setCloudLastSync(at: number, device: string): void {
    PreferencesUtil.persist(
      PreferencesUtil.cloudStateKey('cloudLastSyncAt', 'huaweiCloudLastSyncAt'), at)
    PreferencesUtil.persist(
      PreferencesUtil.cloudStateKey('cloudLastSyncDevice', 'huaweiCloudLastSyncDevice'), device)
  }

  /** Wall-clock time of the latest fully successful pull/push/check cycle. */
  static getCloudLastSuccessAt(): number {
    try {
      const key: string = PreferencesUtil.cloudStateKey(
        'cloudLastSuccessAt', 'huaweiCloudLastSuccessAt')
      return PreferencesUtil.prefs ?
        PreferencesUtil.prefs.getSync(key,
          PreferencesUtil.getCloudLastSyncAt()) as number : 0
    } catch (_e) {
      return PreferencesUtil.getCloudLastSyncAt()
    }
  }

  static getCloudLastSuccessDevice(): string {
    try {
      const key: string = PreferencesUtil.cloudStateKey(
        'cloudLastSuccessDevice', 'huaweiCloudLastSuccessDevice')
      return PreferencesUtil.prefs ?
        PreferencesUtil.prefs.getSync(key,
          PreferencesUtil.getCloudLastSyncDevice()) as string : ''
    } catch (_e) {
      return PreferencesUtil.getCloudLastSyncDevice()
    }
  }

  static setCloudLastSuccess(at: number, device: string): void {
    PreferencesUtil.persist(
      PreferencesUtil.cloudStateKey('cloudLastSuccessAt', 'huaweiCloudLastSuccessAt'), at)
    PreferencesUtil.persist(
      PreferencesUtil.cloudStateKey('cloudLastSuccessDevice', 'huaweiCloudLastSuccessDevice'), device)
  }

  /** Local-change watermark. Kept separate from the remote pull cursor so a
   * newer remote revision can never hide older, not-yet-uploaded local work. */
  static getCloudLastPushAt(): number {
    try {
      const key: string = PreferencesUtil.cloudStateKey('cloudLastPushAt', 'huaweiCloudLastPushAt')
      return PreferencesUtil.prefs ? PreferencesUtil.prefs.getSync(key, 0) as number : 0
    } catch (_e) {
      return 0
    }
  }

  static setCloudLastPushAt(at: number): void {
    PreferencesUtil.persist(
      PreferencesUtil.cloudStateKey('cloudLastPushAt', 'huaweiCloudLastPushAt'), at)
  }

  /** Last time a real (or forced) full pull of the cloud archive ran. The
   * etag short-circuit must never suppress pulls longer than a bounded
   * window: the Huawei FUSE mount exposes a local stand-in etag that never
   * changes until the daemon delivers, so without this anchor an unchanged
   * etag could skip the pull forever. Refreshed on every successful pull. */
  static getCloudLastForcedPullAt(): number {
    try {
      const key: string = PreferencesUtil.cloudStateKey(
        'cloudLastForcedPullAt', 'huaweiCloudLastForcedPullAt')
      return PreferencesUtil.prefs ? PreferencesUtil.prefs.getSync(key, 0) as number : 0
    } catch (_e) {
      return 0
    }
  }

  static setCloudLastForcedPullAt(at: number): void {
    PreferencesUtil.persist(
      PreferencesUtil.cloudStateKey('cloudLastForcedPullAt', 'huaweiCloudLastForcedPullAt'), at)
  }

  /** Automatic syncs defer cloud pulls until this timestamp after a 409
   * download-quota block; manual syncs ignore it. */
  static getCloudPullBlockedUntil(): number {
    try {
      const key: string = PreferencesUtil.cloudStateKey(
        'cloudPullBlockedUntil', 'huaweiCloudPullBlockedUntil')
      return PreferencesUtil.prefs ? PreferencesUtil.prefs.getSync(key, 0) as number : 0
    } catch (_e) {
      return 0
    }
  }

  static setCloudPullBlockedUntil(at: number): void {
    PreferencesUtil.persist(
      PreferencesUtil.cloudStateKey('cloudPullBlockedUntil', 'huaweiCloudPullBlockedUntil'), at)
  }

  /** Same deferral for the push direction after a 409 upload-quota block. */
  static getCloudPushBlockedUntil(): number {
    try {
      const key: string = PreferencesUtil.cloudStateKey(
        'cloudPushBlockedUntil', 'huaweiCloudPushBlockedUntil')
      return PreferencesUtil.prefs ? PreferencesUtil.prefs.getSync(key, 0) as number : 0
    } catch (_e) {
      return 0
    }
  }

  static setCloudPushBlockedUntil(at: number): void {
    PreferencesUtil.persist(
      PreferencesUtil.cloudStateKey('cloudPushBlockedUntil', 'huaweiCloudPushBlockedUntil'), at)
  }

  /** Last time the full visible-tree (mirror) reconciliation ran; it is the
   * most request-hungry sync phase and is throttled to once per hour. */
  static getCloudMirrorScanAt(): number {
    try {
      const key: string = PreferencesUtil.cloudStateKey(
        'cloudMirrorScanAt', 'huaweiCloudMirrorScanAt')
      return PreferencesUtil.prefs ? PreferencesUtil.prefs.getSync(key, 0) as number : 0
    } catch (_e) {
      return 0
    }
  }

  static setCloudMirrorScanAt(at: number): void {
    PreferencesUtil.persist(
      PreferencesUtil.cloudStateKey('cloudMirrorScanAt', 'huaweiCloudMirrorScanAt'), at)
  }

  /** How often the cloud is probed for remote changes while auto sync is on.
   * Zotero-style economy: 15/30/60 minutes, default 30. */
  static getCloudProbeIntervalMinutes(): number {
    try {
      const key: string = PreferencesUtil.cloudStateKey(
        'cloudProbeIntervalMin', 'huaweiCloudProbeIntervalMin')
      const value: number = PreferencesUtil.prefs ?
        PreferencesUtil.prefs.getSync(key, 30) as number : 30
      return value === 15 || value === 60 ? value : 30
    } catch (_e) {
      return 30
    }
  }

  static setCloudProbeIntervalMinutes(minutes: number): void {
    const safe: number = minutes === 15 || minutes === 60 ? minutes : 30
    PreferencesUtil.persist(
      PreferencesUtil.cloudStateKey('cloudProbeIntervalMin', 'huaweiCloudProbeIntervalMin'), safe)
  }

  /** Sha256 of the metadata archive we last published (skip no-op PUTs). */
  static getCloudPushedSha(): string {
    try {
      const key: string = PreferencesUtil.cloudStateKey(
        'cloudPushedSha', 'huaweiCloudPushedSha')
      return PreferencesUtil.prefs ? PreferencesUtil.prefs.getSync(key, '') as string : ''
    } catch (_e) {
      return ''
    }
  }

  static setCloudPushedSha(sha: string): void {
    PreferencesUtil.persist(
      PreferencesUtil.cloudStateKey('cloudPushedSha', 'huaweiCloudPushedSha'), sha)
  }

  /** Only trust validators recorded after a successful merge and guarded PUT.
   * Older releases cached the GET validator before import, so the first pass
   * after upgrading must re-read the archive even when HEAD is unchanged. */
  static getCloudRemoteEtag(): string {
    try {
      const key: string = PreferencesUtil.cloudStateKey(
        'cloudRemoteEtagV2', 'huaweiCloudRemoteEtagV2')
      return PreferencesUtil.prefs ? PreferencesUtil.prefs.getSync(key, '') as string : ''
    } catch (_e) {
      return ''
    }
  }

  static setCloudRemoteEtag(etag: string): void {
    PreferencesUtil.persist(
      PreferencesUtil.cloudStateKey('cloudRemoteEtagV2', 'huaweiCloudRemoteEtagV2'), etag)
  }

  /** Last successful weekly full backup (with PDFs). */
  static getCloudWeeklyBackupAt(): number {
    try {
      const key: string = PreferencesUtil.cloudStateKey(
        'cloudWeeklyBackupAt', 'huaweiCloudWeeklyBackupAt')
      return PreferencesUtil.prefs ? PreferencesUtil.prefs.getSync(key, 0) as number : 0
    } catch (_e) {
      return 0
    }
  }

  static setCloudWeeklyBackupAt(at: number): void {
    PreferencesUtil.persist(
      PreferencesUtil.cloudStateKey('cloudWeeklyBackupAt', 'huaweiCloudWeeklyBackupAt'), at)
  }

  /** Conflict resolution for true two-sided edits: 'ask' (default — keep the
   * local version as a Conflict copy and take the cloud one), 'local' (the
   * local version always wins), 'cloud' (the cloud version always wins). */
  static getCloudConflictStrategy(): string {
    try {
      const key: string = PreferencesUtil.cloudStateKey(
        'cloudConflictStrategy', 'huaweiCloudConflictStrategy')
      const value: string = PreferencesUtil.prefs ?
        PreferencesUtil.prefs.getSync(key, 'ask') as string : 'ask'
      return value === 'local' || value === 'cloud' ? value : 'ask'
    } catch (_e) {
      return 'ask'
    }
  }

  static setCloudConflictStrategy(strategy: string): void {
    const safe: string = strategy === 'local' || strategy === 'cloud' ? strategy : 'ask'
    PreferencesUtil.persist(
      PreferencesUtil.cloudStateKey('cloudConflictStrategy', 'huaweiCloudConflictStrategy'), safe)
  }

  private static readonly CLOUD_ACTIVITY_LIMIT: number = 5

  /** Recent sync activity entries, newest first, stored as 'millis|text'. */
  static getCloudActivityLog(): Array<string> {
    try {
      const key: string = PreferencesUtil.cloudStateKey(
        'cloudActivityLog', 'huaweiCloudActivityLog')
      const raw: string = PreferencesUtil.prefs ?
        PreferencesUtil.prefs.getSync(key, '') as string : ''
      if (!raw) return []
      // Older clients also appended standalone timer notices. These aren't
      // transfers and must not evict actual sync results from the five slots.
      const lines = raw.split('\n')
      const records = lines.filter((line: string): boolean => line.length > 0 &&
        !/^\d+\|(自动重试已耗尽，等待下次同步触发|云盘数据未送达，\d+分钟后自动重试 \(\d+\/\d+\))$/.test(line))
      const recent = records.slice(0, PreferencesUtil.CLOUD_ACTIVITY_LIMIT)
      if (lines.length > recent.length) {
        // Migrate this target on first display, even if auto-sync is off.
        PreferencesUtil.persist(key, recent.join('\n'))
      }
      return recent
    } catch (_e) {
      return []
    }
  }

  static appendCloudActivityLog(text: string): void {
    try {
      const entry: string = Date.now().toString() + '|' + text.replace(/[\r\n]+/g, ' ')
      const entries: Array<string> = PreferencesUtil.getCloudActivityLog()
      entries.unshift(entry)
      const trimmed: Array<string> = entries.slice(0, PreferencesUtil.CLOUD_ACTIVITY_LIMIT)
      PreferencesUtil.persist(
        PreferencesUtil.cloudStateKey('cloudActivityLog', 'huaweiCloudActivityLog'),
        trimmed.join('\n'))
    } catch (_e) {
    }
  }

  static getCloudAutoSyncEnabled(): boolean {
    try {
      const key: string = PreferencesUtil.cloudStateKey(
        'cloudAutoSyncEnabled', 'huaweiCloudAutoSyncEnabled')
      // On by default: local add/remove pushes within seconds and app start
      // pulls the cloud — the only two auto-sync triggers.
      return PreferencesUtil.prefs ?
        PreferencesUtil.prefs.getSync(key, true) as boolean : true
    } catch (_e) {
      return true
    }
  }

  static setCloudAutoSyncEnabled(enabled: boolean): void {
    PreferencesUtil.persist(
      PreferencesUtil.cloudStateKey('cloudAutoSyncEnabled', 'huaweiCloudAutoSyncEnabled'), enabled)
    const version: number = AppStorage.get<number>('cloudAutoPolicyVersion') ?? 0
    AppStorage.setOrCreate<number>('cloudAutoPolicyVersion', version + 1)
  }

  static isCloudSyncConfigured(automatic: boolean = false): boolean {
    if (automatic && !PreferencesUtil.getCloudAutoSyncEnabled()) return false
    if (PreferencesUtil.getCloudProvider() === 'huawei') return true
    return PreferencesUtil.getCloudServer().trim().length > 0 &&
      PreferencesUtil.getCloudUser().trim().length > 0 &&
      PreferencesUtil.getCloudAppPassword().trim().length > 0 &&
      PreferencesUtil.getCloudRemoteDir().trim().length > 0
  }

  static getCloudLastSyncDevice(): string {
    try {
      const key: string = PreferencesUtil.cloudStateKey(
        'cloudLastSyncDevice', 'huaweiCloudLastSyncDevice')
      return PreferencesUtil.prefs ? PreferencesUtil.prefs.getSync(key, '') as string : ''
    } catch (_e) {
      return ''
    }
  }

  /**
   * Per-article identity snapshot (DOI/link/title) recorded when the item is
   * opened, so the sync handler can export a stable cross-device address in
   * the synchronous onContinue callback.
   */

  static setCloudMirrorBuiltAt(at: number): void {
    PreferencesUtil.persist(
      PreferencesUtil.cloudStateKey('cloudMirrorBuiltAt', 'huaweiCloudMirrorBuiltAt'), at)
  }

  static getCloudMirrorBuiltAt(): number {
    try {
      const key: string = PreferencesUtil.cloudStateKey(
        'cloudMirrorBuiltAt', 'huaweiCloudMirrorBuiltAt')
      return PreferencesUtil.prefs ? PreferencesUtil.prefs.getSync(key, 0) as number : 0
    } catch (_e) {
      return 0
    }
  }

  /** Index of mirror file paths this device uploaded (JSON array of strings). */
  static getCloudMirrorIndex(): string {
    try {
      const key: string = PreferencesUtil.cloudStateKey(
        'cloudMirrorIndex', 'huaweiCloudMirrorIndex')
      return PreferencesUtil.prefs ? PreferencesUtil.prefs.getSync(key, '[]') as string : '[]'
    } catch (_e) {
      return '[]'
    }
  }

  static setCloudMirrorIndex(json: string): void {
    PreferencesUtil.persist(
      PreferencesUtil.cloudStateKey('cloudMirrorIndex', 'huaweiCloudMirrorIndex'), json)
  }

  static getAiReviewParallel(): number {
    if (!PreferencesUtil.prefs) {
      return 3
    }
    try {
      return PreferencesUtil.prefs.getSync('aiReviewParallel', 3) as number
    } catch (_e) {
      return 3
    }
  }

  static setAiReviewParallel(v: number): void { PreferencesUtil.persist('aiReviewParallel', v) }

  // ------------------------------------------------------------------
  // Translation settings (ported from zotero-pdf-translate addon/prefs.js)
  // ------------------------------------------------------------------

  /** US5 toggle: translation feature enabled. Missing key -> false (SC-010). */
  static getTranslateEnabled(): boolean {
    if (!PreferencesUtil.prefs) return false
    try {
      return PreferencesUtil.prefs.getSync(KEY_TRANSLATE_ENABLED, false) as boolean
    } catch (_e) {
      return false
    }
  }

  static setTranslateEnabled(v: boolean): void {
    PreferencesUtil.persist(KEY_TRANSLATE_ENABLED, v)
    AppStorage.setOrCreate<boolean>(KEY_TRANSLATE_ENABLED, v)
  }

  /** US5 toggle: AI feature enabled. Missing key -> false (SC-010). */
  static getAiEnabled(): boolean {
    if (!PreferencesUtil.prefs) return false
    try {
      return PreferencesUtil.prefs.getSync(KEY_AI_ENABLED, false) as boolean
    } catch (_e) {
      return false
    }
  }

  static setAiEnabled(v: boolean): void {
    PreferencesUtil.persist(KEY_AI_ENABLED, v)
    AppStorage.setOrCreate<boolean>(KEY_AI_ENABLED, v)
  }

  // Existing installations that enabled translation used automatic selection.
  // New installations opt in to automatic requests explicitly.
  static getPdfTranslationMode(): string {
    const legacy: string = PreferencesUtil.getTranslateEnabled() ? 'auto' : 'manual'
    const value = PreferencesUtil.translationPreference('pdfTranslationMode', legacy)
    return value === 'auto' || value === 'off' || value === 'manual' ? value : 'manual'
  }

  static getPdfTranslationDisplay(): string {
    const value = PreferencesUtil.translationPreference('pdfTranslationDisplay', 'auto')
    return value === 'float' || value === 'bottom' || value === 'side' ? value : 'auto'
  }

  static getPdfTranslationDelay(): number {
    const value = PreferencesUtil.translationPreference('pdfTranslationDelay', 800)
    return value === 500 || value === 1200 ? value : 800
  }

  static getPdfTranslationMinLength(): number {
    const value = PreferencesUtil.translationPreference('pdfTranslationMinLength', 8)
    return value === 1 || value === 4 || value === 16 ? value : 8
  }

  static getPdfTranslationWords(): boolean {
    return PreferencesUtil.translationPreference('pdfTranslationWords', false) === true
  }

  private static translationPreference(key: string, fallback: preferences.ValueType): preferences.ValueType {
    try {
      return PreferencesUtil.prefs?.getSync(key, fallback) ?? fallback
    } catch (_) {
      return fallback
    }
  }

  // Apply the whole draft in a single flush. Restore the in-memory values too
  // on failure, otherwise a later unrelated flush could persist a partial edit.
  static async saveTranslationPreferences(draft: Record<string, preferences.ValueType>): Promise<void> {
    const store = PreferencesUtil.prefs
    if (!store) throw new Error('Translation settings unavailable')
    const before = new Map<string, preferences.ValueType>()
    const keys = Object.keys(draft)
    try {
      for (const key of keys) {
        if (store.hasSync(key)) before.set(key, store.getSync(key, draft[key]))
      }
    } catch (_) {
      throw new Error('Translation settings could not be read')
    }
    try {
      for (const key of keys) store.putSync(key, draft[key])
      await store.flush()
      for (const key of keys) {
        if (!store.hasSync(key) || store.getSync(key, draft[key]) !== draft[key]) {
          throw new Error('Translation settings could not be verified')
        }
      }
    } catch (e) {
      let failed = false
      for (const key of keys) {
        const old = before.get(key)
        try {
          if (old === undefined) store.deleteSync(key)
          else store.putSync(key, old)
        } catch (_) {
          failed = true
        }
      }
      try {
        await store.flush()
      } catch (_) {
        failed = true
      }
      if (failed) throw new Error('Translation settings rollback failed')
      throw new Error('Translation settings could not be saved')
    }
  }

  static getTranslateService(): string {
    if (!PreferencesUtil.prefs) return 'google'
    try {
      const v: string = PreferencesUtil.prefs.getSync('translateService', 'google') as string
      return v.length > 0 ? v : 'google'
    } catch (_e) {
      return 'google'
    }
  }

  static setTranslateService(v: string): void { PreferencesUtil.persist('translateService', v) }

  static getTranslateSourceLang(): string {
    if (!PreferencesUtil.prefs) return 'auto'
    try {
      return PreferencesUtil.prefs.getSync('translateSourceLang', 'auto') as string
    } catch (_e) {
      return 'auto'
    }
  }

  static setTranslateSourceLang(v: string): void { PreferencesUtil.persist('translateSourceLang', v) }

  /**
   * Target language. An empty stored value means "follow the app language":
   * zh-Hans -> zh-CN, anything else -> en-US.
   */
  static getTranslateTargetLang(): string {
    if (!PreferencesUtil.prefs) return PreferencesUtil.deriveTranslateTargetLang()
    try {
      const stored: string = PreferencesUtil.prefs.getSync('translateTargetLang', '') as string
      return stored.length > 0 ? stored : PreferencesUtil.deriveTranslateTargetLang()
    } catch (_e) {
      return PreferencesUtil.deriveTranslateTargetLang()
    }
  }

  private static deriveTranslateTargetLang(): string {
    return PreferencesUtil.isAppLanguageZh() ? 'zh-CN' : 'en-US'
  }

  /**
   * True when the app is actually displaying Chinese — an 'auto' language
   * preference resolves through the system language (mirrors
   * ServiceMsg.currentLanguage()).
   */
  static isAppLanguageZh(): boolean {
    const pref: string = PreferencesUtil.getAppLanguage()
    if (pref === 'zh-Hans') {
      return true
    }
    if (pref === 'en-Latn-US') {
      return false
    }
    try {
      return i18n.System.getSystemLanguage().startsWith('zh')
    } catch (_e) {
      return true
    }
  }

  static setTranslateTargetLang(v: string): void { PreferencesUtil.persist('translateTargetLang', v) }

  /** Fallback (candidate) service ids as a JSON array string, default '[]'. */
  static getTranslateFallbackServices(): string {
    if (!PreferencesUtil.prefs) return '[]'
    try {
      const raw: string = PreferencesUtil.prefs.getSync('translateFallbackServices', '[]') as string
      return raw.length > 0 ? raw : '[]'
    } catch (_e) {
      return '[]'
    }
  }

  static setTranslateFallbackServices(v: string): void {
    PreferencesUtil.persist('translateFallbackServices', v)
  }

  /** Parsed fallback service ids (invalid JSON degrades to []). */
  static getTranslateFallbackServiceIds(): Array<string> {
    try {
      const raw = JSON.parse(PreferencesUtil.getTranslateFallbackServices()) as Array<string>
      if (!Array.isArray(raw)) return []
      const ids: string[] = []
      for (const id of raw) {
        if (typeof id === 'string' && id.trim() && !ids.includes(id.trim())) ids.push(id.trim())
      }
      return ids
    } catch (_e) {
      return []
    }
  }

  /** CNKI token cache {"t": millis, "token": "..."}, 300s validity. */
  static getCnkiToken(): string {
    if (!PreferencesUtil.prefs) return ''
    try {
      return PreferencesUtil.prefs.getSync('cnkiToken', '') as string
    } catch (_e) {
      return ''
    }
  }

  static setCnkiToken(v: string): void { PreferencesUtil.persist('cnkiToken', v) }

  static getCnkiUseSplit(): boolean {
    if (!PreferencesUtil.prefs) return true
    try {
      return PreferencesUtil.prefs.getSync('cnkiUseSplit', true) as boolean
    } catch (_e) {
      return true
    }
  }

  static setCnkiUseSplit(v: boolean): void { PreferencesUtil.persist('cnkiUseSplit', v) }

  static getCnkiSplitSecond(): number {
    if (!PreferencesUtil.prefs) return 1
    try {
      return PreferencesUtil.prefs.getSync('cnkiSplitSecond', 1) as number
    } catch (_e) {
      return 1
    }
  }

  static setCnkiSplitSecond(v: number): void { PreferencesUtil.persist('cnkiSplitSecond', v) }

  static getCnkiRegex(): string {
    if (!PreferencesUtil.prefs) {
      return '(查看名企职位.+?https://dict.cnki.net[a-zA-Z./]+.html?)'
    }
    try {
      const v: string = PreferencesUtil.prefs.getSync('cnkiRegex',
        '(查看名企职位.+?https://dict.cnki.net[a-zA-Z./]+.html?)') as string
      return v.length > 0 ? v : '(查看名企职位.+?https://dict.cnki.net[a-zA-Z./]+.html?)'
    } catch (_e) {
      return '(查看名企职位.+?https://dict.cnki.net[a-zA-Z./]+.html?)'
    }
  }

  static setCnkiRegex(v: string): void { PreferencesUtil.persist('cnkiRegex', v) }

  static getDeeplxEndpoint(): string {
    if (!PreferencesUtil.prefs) return 'https://www2.deepl.com/jsonrpc'
    try {
      const v: string = PreferencesUtil.prefs.getSync('deeplxEndpoint', 'https://www2.deepl.com/jsonrpc') as string
      return v.length > 0 ? v : 'https://www2.deepl.com/jsonrpc'
    } catch (_e) {
      return 'https://www2.deepl.com/jsonrpc'
    }
  }

  static setDeeplxEndpoint(v: string): void { PreferencesUtil.persist('deeplxEndpoint', v) }

  static getDeeplcustomEndpoint(): string {
    if (!PreferencesUtil.prefs) return ''
    try {
      return PreferencesUtil.prefs.getSync('deeplcustomEndpoint', '') as string
    } catch (_e) {
      return ''
    }
  }

  static setDeeplcustomEndpoint(v: string): void { PreferencesUtil.persist('deeplcustomEndpoint', v) }

  static getLibretranslateEndpoint(): string {
    if (!PreferencesUtil.prefs) return 'http://localhost:5000'
    try {
      const v: string = PreferencesUtil.prefs.getSync('libretranslateEndpoint', 'http://localhost:5000') as string
      return v.length > 0 ? v : 'http://localhost:5000'
    } catch (_e) {
      return 'http://localhost:5000'
    }
  }

  static setLibretranslateEndpoint(v: string): void {
    PreferencesUtil.persist('libretranslateEndpoint', v)
  }

  static getMtranserverEndpoint(): string {
    if (!PreferencesUtil.prefs) return 'http://localhost:8989/translate'
    try {
      const v: string = PreferencesUtil.prefs.getSync('mtranserverEndpoint',
        'http://localhost:8989/translate') as string
      return v.length > 0 ? v : 'http://localhost:8989/translate'
    } catch (_e) {
      return 'http://localhost:8989/translate'
    }
  }

  static setMtranserverEndpoint(v: string): void {
    PreferencesUtil.persist('mtranserverEndpoint', v)
  }

  /** MTranServer language label style: true -> zh-Hans/zh-Hant labels. */
  static getMtranserverVersionlabel(): boolean {
    if (!PreferencesUtil.prefs) return false
    try {
      return PreferencesUtil.prefs.getSync('mtranserverVersionlabel', false) as boolean
    } catch (_e) {
      return false
    }
  }

  static setMtranserverVersionlabel(v: boolean): void {
    PreferencesUtil.persist('mtranserverVersionlabel', v)
  }

  static getMymemoryEmail(): string {
    if (!PreferencesUtil.prefs) return ''
    try {
      return PreferencesUtil.prefs.getSync('mymemoryEmail', '') as string
    } catch (_e) {
      return ''
    }
  }

  static setMymemoryEmail(v: string): void { PreferencesUtil.persist('mymemoryEmail', v) }

  static getTencentRegion(): string {
    if (!PreferencesUtil.prefs) return 'ap-shanghai'
    try {
      const v: string = PreferencesUtil.prefs.getSync('tencentRegion', 'ap-shanghai') as string
      return v.length > 0 ? v : 'ap-shanghai'
    } catch (_e) {
      return 'ap-shanghai'
    }
  }

  static setTencentRegion(v: string): void { PreferencesUtil.persist('tencentRegion', v) }

  static getTencentProjectId(): string {
    if (!PreferencesUtil.prefs) return '0'
    try {
      const v: string = PreferencesUtil.prefs.getSync('tencentProjectId', '0') as string
      return v.length > 0 ? v : '0'
    } catch (_e) {
      return '0'
    }
  }

  static setTencentProjectId(v: string): void { PreferencesUtil.persist('tencentProjectId', v) }

  static getYoudaozhiyunDomain(): string {
    if (!PreferencesUtil.prefs) return 'general'
    try {
      const v: string = PreferencesUtil.prefs.getSync('youdaozhiyunDomain', 'general') as string
      return v.length > 0 ? v : 'general'
    } catch (_e) {
      return 'general'
    }
  }

  static setYoudaozhiyunDomain(v: string): void {
    PreferencesUtil.persist('youdaozhiyunDomain', v)
  }

  static getAliyunAction(): string {
    if (!PreferencesUtil.prefs) return 'TranslateGeneral'
    try {
      const v: string = PreferencesUtil.prefs.getSync('aliyunAction', 'TranslateGeneral') as string
      return v.length > 0 ? v : 'TranslateGeneral'
    } catch (_e) {
      return 'TranslateGeneral'
    }
  }

  static setAliyunAction(v: string): void { PreferencesUtil.persist('aliyunAction', v) }

  static getAliyunScene(): string {
    if (!PreferencesUtil.prefs) return 'general'
    try {
      const v: string = PreferencesUtil.prefs.getSync('aliyunScene', 'general') as string
      return v.length > 0 ? v : 'general'
    } catch (_e) {
      return 'general'
    }
  }

  static setAliyunScene(v: string): void { PreferencesUtil.persist('aliyunScene', v) }

  /** xftrans engine: 'xftrans' (itrans) or 'niutrans' (ntrans). */
  static getXftransEngine(): string {
    if (!PreferencesUtil.prefs) return 'xftrans'
    try {
      const v: string = PreferencesUtil.prefs.getSync('xftransEngine', 'xftrans') as string
      return v.length > 0 ? v : 'xftrans'
    } catch (_e) {
      return 'xftrans'
    }
  }

  static setXftransEngine(v: string): void { PreferencesUtil.persist('xftransEngine', v) }

  /** Haici app id cache {"t": millis, "appId": "..."}, 1h validity. */
  static getHaiciAppId(): string {
    if (!PreferencesUtil.prefs) return ''
    try {
      return PreferencesUtil.prefs.getSync('haiciAppId', '') as string
    } catch (_e) {
      return ''
    }
  }

  static setHaiciAppId(v: string): void { PreferencesUtil.persist('haiciAppId', v) }

  static getNiutransEndpoint(): string {
    if (!PreferencesUtil.prefs) return 'https://niutrans.com/niuInterface'
    try {
      const v: string = PreferencesUtil.prefs.getSync('niutransEndpoint',
        'https://niutrans.com/niuInterface') as string
      return v.length > 0 ? v : 'https://niutrans.com/niuInterface'
    } catch (_e) {
      return 'https://niutrans.com/niuInterface'
    }
  }

  static setNiutransEndpoint(v: string): void { PreferencesUtil.persist('niutransEndpoint', v) }

  static getNiutransDictNo(): string {
    if (!PreferencesUtil.prefs) return ''
    try {
      return PreferencesUtil.prefs.getSync('niutransDictNo', '') as string
    } catch (_e) {
      return ''
    }
  }

  static setNiutransDictNo(v: string): void { PreferencesUtil.persist('niutransDictNo', v) }

  static getNiutransMemoryNo(): string {
    if (!PreferencesUtil.prefs) return ''
    try {
      return PreferencesUtil.prefs.getSync('niutransMemoryNo', '') as string
    } catch (_e) {
      return ''
    }
  }

  static setNiutransMemoryNo(v: string): void { PreferencesUtil.persist('niutransMemoryNo', v) }

  static getTencentTermRepoIdList(): string {
    if (!PreferencesUtil.prefs) return ''
    try {
      return PreferencesUtil.prefs.getSync('tencentTermRepoIdList', '') as string
    } catch (_e) {
      return ''
    }
  }

  static setTencentTermRepoIdList(v: string): void {
    PreferencesUtil.persist('tencentTermRepoIdList', v)
  }

  static getTencentSentRepoIdList(): string {
    if (!PreferencesUtil.prefs) return ''
    try {
      return PreferencesUtil.prefs.getSync('tencentSentRepoIdList', '') as string
    } catch (_e) {
      return ''
    }
  }

  static setTencentSentRepoIdList(v: string): void {
    PreferencesUtil.persist('tencentSentRepoIdList', v)
  }

  /**
   * Preferences blob backing TranslateSecretStore when the Asset Store is
   * unavailable. Never read directly outside TranslateSecretStore.
   */
  static getTranslateSecretFallback(): string {
    if (!PreferencesUtil.prefs) return ''
    try {
      return PreferencesUtil.prefs.getSync('translateSecretFallback', '') as string
    } catch (_e) {
      return ''
    }
  }

  static setTranslateSecretFallback(v: string): void {
    PreferencesUtil.persist('translateSecretFallback', v)
  }
}
