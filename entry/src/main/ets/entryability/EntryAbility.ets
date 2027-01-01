import { AbilityConstant, Configuration, ConfigurationConstant, UIAbility, Want } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { window } from '@kit.ArkUI';
import lazy { FoldMonitor } from '../utils/FoldMonitor';
import { StatusBar } from '../utils/StatusBar';
import { DBHelper } from '../model/DBHelper';
import { LiteratureItem } from '../model/LiteratureItem';
import { BibKeyService } from '../services/BibKeyService';
import { PreferencesUtil } from '../utils/PreferencesUtil';
import lazy { WorkspaceSessionManager as TabManager } from '../services/WorkspaceSessionManager';
import lazy { BrowserTabManager } from '../services/BrowserTabManager';
import lazy { StorageService } from '../services/StorageService';
import lazy { TrashCleanupResult, TrashService } from '../services/TrashService';
import lazy { SecretStore } from '../services/SecretStore';
import lazy { TranslateManager } from '../services/translate/TranslateManager';
import { applyThemeToAppStorage, DEFAULT_SCHEME_ID, resolveIsDark } from '../utils/ThemePalette';

const DOMAIN: number = 0xA000;

export default class EntryAbility extends UIAbility {
  private pendingShareData: string = ''
  private trashCleanupTimerId: number = -1
  private maintenanceRunning: boolean = false
  private dbHelperReady: boolean = false
  private preferencesReady: boolean = false
  private workspaceInitStarted: boolean = false
  private mainStage?: window.WindowStage
  private statusBar?: StatusBar
  private recoveryVisible: boolean = false
  private loadGeneration: number = 0
  private retryPending: number = 0
  private pageLoading: boolean = false
  private contentLoaded: boolean = false
  private inForeground: boolean = false
  private destroyed: boolean = false
  private libraryOpening: boolean = false
  private static pendingOpen?: Promise<void>
  private visibilityVersion: number = 0
  private workspaceVisible: boolean = false
  private createdAt: number = 0

  private startupMark(step: string): void {
    hilog.info(DOMAIN, 'CiteoraStartup', '%{public}s +%{public}d ms', step, Date.now() - this.createdAt)
  }

  private readonly windowEvent = (event: window.WindowStageEventType): void => {
    if (event === window.WindowStageEventType.SHOWN || event === window.WindowStageEventType.ACTIVE) {
      this.startupMark(event === window.WindowStageEventType.SHOWN ? 'window shown' : 'window active')
      this.onTopSurfaceChanged()
    }
  }

  private readonly onTopSurfaceChanged = (): void => {
    this.restoreStatusBar(false)
  }

  private restoreStatusBar(force: boolean = true): void {
    if (!this.mainStage || this.destroyed) return
    try {
      if (!this.statusBar) this.statusBar = StatusBar.attach(this.mainStage, this.context)
      this.statusBar?.refresh(this.recoveryVisible, force)
    } catch (_) {
      // Styling is optional. A later window or theme event can try again.
      hilog.info(DOMAIN, 'CiteoraStatusBar', 'Status bar not available yet')
    }
  }

  private readonly onWorkspaceVisible = (): void => {
    if (!this.mainStage || !this.inForeground || this.workspaceVisible || this.destroyed) return
    this.workspaceVisible = true
    this.startupMark('workspace interactive')
    this.cleanupExpiredTrash()
  }

  private readonly retryStartup = (): void => {
    if (!this.mainStage || !this.inForeground || this.pageLoading || this.destroyed) return
    if (!this.contentLoaded) {
      this.loadPage(this.mainStage, 0)
    } else if (!this.libraryOpening) {
      AppStorage.setOrCreate<string>('dbInitError', '')
      if (this.dbHelperReady) this.startWorkspaceSessionWhenReady()
      else this.openLibrary()
    }
  }

  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    this.createdAt = Date.now()
    this.context.eventHub?.on('citeora.retryStartup', this.retryStartup)
    this.context.eventHub?.on('citeora.workspaceVisible', this.onWorkspaceVisible)
    this.context.eventHub?.on('citeora.topSurfaceChanged', this.onTopSurfaceChanged)
    DBHelper.configureBibKeys(BibKeyService.assign, BibKeyService.suffix, LiteratureItem.validBibKey,
      BibKeyService.alternative)
    try {
      this.context.getApplicationContext().setColorMode(ConfigurationConstant.ColorMode.COLOR_MODE_NOT_SET);
    } catch (err) {
      hilog.error(DOMAIN, 'testTag', 'Failed to set colorMode. Cause: %{public}s', JSON.stringify(err));
    }
    hilog.info(DOMAIN, 'testTag', '%{public}s', 'Ability onCreate');
    this.pendingShareData = this.extractShareData(want)
    AppStorage.setOrCreate<boolean>('rssInBackground', true)
    AppStorage.setOrCreate<string>('pendingSmartImport', '')
    // Only a cold launch starts the signature. Reopening an existing workspace never replays it.
    AppStorage.setOrCreate<boolean>('playLaunchSignature', true)
  }

  onDestroy(): void {
    this.destroyed = true
    this.detachWindow()
    this.context.eventHub?.off('citeora.retryStartup', this.retryStartup)
    this.context.eventHub?.off('citeora.workspaceVisible', this.onWorkspaceVisible)
    this.context.eventHub?.off('citeora.topSurfaceChanged', this.onTopSurfaceChanged)
    if (this.trashCleanupTimerId !== -1) {
      clearInterval(this.trashCleanupTimerId)
      this.trashCleanupTimerId = -1
    }
    hilog.info(DOMAIN, 'testTag', '%{public}s', 'Ability onDestroy');
  }

  onConfigurationUpdate(newConfig: Configuration): void {
    this.syncSystemPalette(newConfig)
    // Native configuration callbacks can precede resource color resolution.
    // Read the latest surface after this turn, never a captured window/color.
    if (newConfig.colorMode !== undefined) Promise.resolve().then(this.onTopSurfaceChanged)
  }

  private syncSystemPalette(config: Configuration): void {
    if (AppStorage.get<number>('currentColorMode') !== 2) return
    if (config.colorMode !== ConfigurationConstant.ColorMode.COLOR_MODE_DARK &&
      config.colorMode !== ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT) return
    const dark = config.colorMode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK
    if (AppStorage.get<boolean>('themeIsDark') === dark) return
    applyThemeToAppStorage(AppStorage.get<string>('currentColorScheme') ?? DEFAULT_SCHEME_ID, dark)
  }

  onNewWant(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    hilog.info(DOMAIN, 'testTag', 'onNewWant action=%{public}s', want.action ?? '');
    const data: string = this.extractShareData(want)
    if (data.length > 0) {
      if (this.contentLoaded) AppStorage.setOrCreate('pendingSmartImport', data)
      else this.pendingShareData = data
    }
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    if (this.destroyed || this.mainStage === windowStage) return
    this.detachWindow()
    this.mainStage = windowStage
    this.startupMark('window created')
    try {
      windowStage.on('windowStageEvent', this.windowEvent)
    } catch (_) {
      // Foreground and page events also restore the status bar.
    }

    AppStorage.setOrCreate('abilityContext', this.context)
    // A replacement window attaches to the same stores and in-memory workspace.
    if (!this.libraryOpening && !this.preferencesReady) {
      AppStorage.setOrCreate('selectedArticleId', 0)
      AppStorage.setOrCreate('localDataVersion', 0)
      AppStorage.setOrCreate('cloudSyncDataVersion', 0)
      AppStorage.setOrCreate('localUnreadCount', 0)
      AppStorage.setOrCreate('activeTabType', 'library')
      AppStorage.setOrCreate('activeTabId', 'library')
      AppStorage.setOrCreate('openHelpGuide', 0)
      AppStorage.setOrCreate('websiteDataVersion', 0)
      AppStorage.setOrCreate('selectedNodeVersion', 0)
      AppStorage.setOrCreate('prefsReady', 0)
      AppStorage.setOrCreate('dbReady', 0)
      AppStorage.setOrCreate('workspaceRestoring', true)
      AppStorage.setOrCreate('dbInitError', '')
      AppStorage.setOrCreate('storageInitError', '')
      AppStorage.setOrCreate('currentColorMode', 1)
      AppStorage.setOrCreate('currentColorScheme', 'A')
      // A new ability can reuse AppStorage before its saved theme is available.
      const mode = this.context?.config?.colorMode
      if (mode !== undefined && (mode === ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT ||
        mode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK)) {
        AppStorage.setOrCreate<boolean>('themeIsDark', mode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK)
      }
      AppStorage.setOrCreate('externalPermissionLost', false)
      AppStorage.setOrCreate('openStorageSettings', 0)
    }
    this.restoreStatusBar()
    this.loadPage(windowStage, 0)
    if (!this.preferencesReady) this.openLibrary()
    else this.activateLibraryWhenVisible()
  }

  // Only a reported failure can trigger a second load. Reloading a healthy
  // window on resume would destroy its UIContent, including unsaved edits.
  private loadPage(windowStage: window.WindowStage, attempt: number): void {
    if (this.destroyed || this.mainStage !== windowStage) return
    const generation: number = ++this.loadGeneration
    this.retryPending = 0
    this.pageLoading = true
    const recovery: boolean = attempt === 2
    const complete = (code: number): void => {
      if (this.loadGeneration !== generation || this.mainStage !== windowStage) return
      this.loadGeneration++
      this.pageLoading = false
      if (code !== 0) {
        hilog.error(DOMAIN, 'CiteoraStartup', 'Page load attempt %{public}d failed (%{public}d)', attempt, code)
        this.retryPending = attempt === 1 ? 2 : 1
        if (!recovery) this.retryPageWhenVisible()
        return
      }
      this.contentLoaded = !recovery
      this.recoveryVisible = recovery
      this.onTopSurfaceChanged()
      this.startupMark(recovery ? 'recovery page loaded' : 'index loaded')
      if (recovery) return
      FoldMonitor.start(windowStage)
      if (this.pendingShareData.length > 0) {
        AppStorage.setOrCreate('pendingSmartImport', this.pendingShareData)
        this.pendingShareData = ''
      }
    }
    try {
      windowStage.loadContent(recovery ? 'pages/StartupRecovery' : 'pages/Index', (err) => {
        complete(err?.code ?? 0)
      })
    } catch (e) {
      complete(-1)
    }
  }

  private retryPageWhenVisible(): void {
    if (!this.retryPending || !this.inForeground || !this.mainStage) return
    const stage = this.mainStage
    const generation: number = this.loadGeneration
    setTimeout((): void => {
      if (this.inForeground && this.retryPending && this.loadGeneration === generation) {
        this.loadPage(stage, this.retryPending)
      }
    }, 0)
  }

  private async openLibrary(): Promise<void> {
    if (this.libraryOpening || this.preferencesReady || this.destroyed) return
    this.libraryOpening = true
    try {
      // Store handles are process-wide. A replacement ability must not race
      // the old context's schema migrations or its failure cleanup.
      while (EntryAbility.pendingOpen) {
        await EntryAbility.pendingOpen
        if (this.destroyed) return
      }
      const opening: Promise<void> = this.openStoresAndRecover()
      EntryAbility.pendingOpen = opening
      try {
        await opening
      } finally {
        EntryAbility.pendingOpen = undefined
      }
    } finally {
      this.libraryOpening = false
    }
    this.activateLibraryWhenVisible()
  }

  private async openStoresAndRecover(): Promise<void> {
    try {
      // Wait for both attempts to settle so a manual retry cannot overlap an
      // unfinished migration. A failed store never publishes partial readiness.
      const errors: string[] = []
      const prefs: Promise<void> = PreferencesUtil.init(this.context).then((): void => {
        if (this.destroyed) return
        this.applySavedColorMode()
        this.startupMark('preferences opened')
      }).catch((e: Error): void => { errors.push(e.message) })
      await Promise.all([prefs, DBHelper.init(this.context).catch((e: Error): void => { errors.push(e.message) })])
      if (this.destroyed) return
      if (errors.length > 0) throw new Error(errors[0])
      this.startupMark('stores opened')
      await StorageService.recoverInterruptedSwitch()
      if (this.destroyed) return
      this.preferencesReady = true
      AppStorage.setOrCreate<number>('prefsReady', (AppStorage.get<number>('prefsReady') ?? 0) + 1)
    } catch (e) {
      if (!this.destroyed) {
        hilog.error(DOMAIN, 'CiteoraStartup', 'Library initialization failed')
        AppStorage.setOrCreate<string>('dbInitError', (e as Error).message || 'Library unavailable')
      }
    }
  }

  private async activateLibraryWhenVisible(): Promise<void> {
    if (!this.inForeground || !this.mainStage || this.destroyed || this.libraryOpening ||
      !this.preferencesReady || this.dbHelperReady) return
    this.libraryOpening = true
    const version: number = this.visibilityVersion
    let permissionError: string = ''
    let granted: boolean = false
    try {
      granted = await StorageService.activatePersistedPermission((): boolean =>
        !this.destroyed && this.inForeground && version === this.visibilityVersion)
    } catch (e) {
      permissionError = (e as Error).message
    } finally {
      this.libraryOpening = false
    }
    if (this.destroyed || !this.mainStage || !this.inForeground) return
    if (version !== this.visibilityVersion) {
      this.activateLibraryWhenVisible()
      return
    }
    if (granted) AppStorage.setOrCreate<boolean>('externalPermissionLost', false)
    AppStorage.setOrCreate<string>('storageInitError', permissionError)
    this.dbHelperReady = true
    AppStorage.setOrCreate<number>('dbReady', (AppStorage.get<number>('dbReady') ?? 0) + 1)
    this.startupMark('library ready')
    this.startWorkspaceSessionWhenReady()
    this.startTrashCleanupSchedule()
    this.cleanupExpiredTrash()
    // Independent secret stores must not delay opening the library.
    Promise.resolve().then(() => SecretStore.init(this.context)).catch((): void => {
      hilog.warn(DOMAIN, 'CiteoraStartup', 'AI settings unavailable')
    })
    Promise.resolve().then(() => TranslateManager.init(this.context)).catch((): void => {
      hilog.warn(DOMAIN, 'CiteoraStartup', 'Translation settings unavailable')
    })
  }

  private async startWorkspaceSessionWhenReady(): Promise<void> {
    if (this.workspaceInitStarted || !this.preferencesReady || !this.dbHelperReady || this.destroyed) return
    this.workspaceInitStarted = true
    try {
      AppStorage.setOrCreate<boolean>('workspaceRestoring', true)
      // Website tabs from older workspaces migrate into the restored browser session.
      const active = (): boolean => !this.destroyed
      await BrowserTabManager.init(active)
      if (this.destroyed) return
      await TabManager.init(active)
      if (this.destroyed) return
      AppStorage.setOrCreate<boolean>('workspaceRestoring', false)
      this.startupMark('tabs restored')
    } catch (e) {
      this.workspaceInitStarted = false
      if (this.destroyed) return
      hilog.error(DOMAIN, 'CiteoraStartup', 'Session restore failed')
      AppStorage.setOrCreate<string>('dbInitError', (e as Error).message || 'Session unavailable')
    }
  }

  private detachWindow(): void {
    if (!this.mainStage) return
    this.visibilityVersion++
    this.loadGeneration++
    this.contentLoaded = false
    this.pageLoading = false
    this.retryPending = 0
    this.workspaceVisible = false
    this.statusBar?.dispose()
    this.statusBar = undefined
    this.recoveryVisible = false
    try { this.mainStage.off('windowStageEvent', this.windowEvent) } catch (_) {}
    this.mainStage = undefined
    FoldMonitor.stop()
  }

  onWindowStageDestroy(): void {
    this.detachWindow()
    this.startupMark('window destroyed')
  }

  onForeground(): void {
    if (this.destroyed) return
    this.inForeground = true
    this.startupMark('foreground')
    if (this.preferencesReady && this.context.config) this.syncSystemPalette(this.context.config)
    this.restoreStatusBar()
    AppStorage.setOrCreate<boolean>('rssInBackground', false)
    this.retryPageWhenVisible()
    this.activateLibraryWhenVisible()
    if (this.dbHelperReady && this.workspaceVisible) this.cleanupExpiredTrash()
  }

  onBackground(): void {
    this.inForeground = false
    this.visibilityVersion++
    AppStorage.setOrCreate<boolean>('rssInBackground', true)
    hilog.info(DOMAIN, 'testTag', '%{public}s', 'Ability onBackground');
  }

  private async cleanupExpiredTrash(): Promise<void> {
    // A startup sweep can visit every private attachment. Never start it
    // against an unopened store or while the first workspace is rendering.
    if (!this.dbHelperReady || !this.workspaceVisible || !this.inForeground ||
      this.destroyed || this.maintenanceRunning) return
    this.maintenanceRunning = true
    try {
      const result: TrashCleanupResult = await TrashService.cleanupExpired(this.context)
      if (!this.destroyed && result.deleted > 0) {
        const version: number = AppStorage.get<number>('localDataVersion') ?? 0
        AppStorage.setOrCreate<number>('localDataVersion', version + 1)
        hilog.info(DOMAIN, 'testTag', 'Expired trash cleaned: %{public}d', result.deleted)
      }
      if (!this.destroyed && this.inForeground && this.workspaceVisible) {
        await StorageService.cleanupOrphanedPrivateStorage(this.context)
      }
    } catch (err) {
      hilog.warn(DOMAIN, 'testTag', 'Storage maintenance failed: %{public}s', (err as Error).message)
    }
    try {
      // An unrelated attachment or trash error must not block RSS retention.
      if (!this.inForeground || !this.workspaceVisible || this.destroyed) return
      const changed = await DBHelper.cleanupAllExpiredArticles('read', (id: number, error: Error) => {
        hilog.warn(DOMAIN, 'testTag', 'RSS cleanup failed for %{public}d: %{public}s', id, error.message)
      })
      if (this.destroyed || !changed) return
      const feedVersion: number = AppStorage.get<number>('feedDataVersion') ?? 0
      AppStorage.setOrCreate<number>('feedDataVersion', feedVersion + 1)
    } catch (err) {
      hilog.warn(DOMAIN, 'testTag', 'RSS maintenance failed: %{public}s', (err as Error).message)
    } finally {
      this.maintenanceRunning = false
    }
  }

  private startTrashCleanupSchedule(): void {
    if (this.trashCleanupTimerId !== -1) {
      return
    }
    // Foreground callbacks cover ordinary use; this timer also guarantees that
    // a continuously running desktop session enforces the 30-day retention.
    this.trashCleanupTimerId = setInterval((): void => {
      this.cleanupExpiredTrash()
    }, 6 * 60 * 60 * 1000)
  }

  private extractShareData(want: Want): string {
    if (want.action !== 'ohos.want.action.sendData') return ''
    const parameters: Record<string, Object> = want.parameters ?? {}
    // External shares may contain lists or records. Only accept text, and
    // keep private URLs and document contents out of startup diagnostics.
    for (const key of ['content', 'url', 'text']) {
      const value = parameters[key]
      if (typeof value === 'string' && value.length > 0) return value
    }
    return typeof want.uri === 'string' ? want.uri : ''
  }

  private applySavedColorMode(): void {
    try {
      // Apply color scheme (A/B) first so AppStorage tokens are available
      const schemeId: string = PreferencesUtil.getColorScheme()
      AppStorage.setOrCreate<string>('currentColorScheme', schemeId)

      const mode: string = PreferencesUtil.getColorMode()
      let colorMode: ConfigurationConstant.ColorMode
      if (mode === 'light') {
        colorMode = ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT
      } else if (mode === 'dark') {
        colorMode = ConfigurationConstant.ColorMode.COLOR_MODE_DARK
      } else {
        colorMode = ConfigurationConstant.ColorMode.COLOR_MODE_NOT_SET
      }
      this.context.getApplicationContext().setColorMode(colorMode)
      // Update AppStorage so the UI toggle can reflect current state
      const storageMode: number = colorMode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK ? 0 :
        (colorMode === ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT ? 1 : 2)
      AppStorage.setOrCreate<number>('currentColorMode', storageMode)

      // Push all theme token colors into AppStorage
      // Use resolveIsDark so that auto (follow system) mode correctly
      // detects the system's actual dark/light state
      const isDark: boolean = resolveIsDark(storageMode)
      applyThemeToAppStorage(schemeId, isDark)
    } catch (err) {
      hilog.error(DOMAIN, 'testTag', 'Failed to apply color mode: %{public}s', JSON.stringify(err))
    }
  }
}
