import { AbilityConstant, Configuration, ConfigurationConstant, UIAbility, Want } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { window } from '@kit.ArkUI';
import { FoldMonitor } from '../utils/FoldMonitor';
import { DBHelper } from '../model/DBHelper';
import { LiteratureItem } from '../model/LiteratureItem';
import { BibKeyService } from '../services/BibKeyService';
import { PreferencesUtil } from '../utils/PreferencesUtil';
import { WorkspaceSessionManager as TabManager } from '../services/WorkspaceSessionManager';
import { BrowserTabManager } from '../services/BrowserTabManager';
import { WorkspaceTab } from '../model/WorkspaceTab';
import { StorageService } from '../services/StorageService';
import { TrashCleanupResult, TrashService } from '../services/TrashService';
import { JournalAbbrevService } from '../services/JournalAbbrevService';
import { SecretStore } from '../services/SecretStore';
import { TranslateManager } from '../services/translate/TranslateManager';
import { applyThemeToAppStorage, DEFAULT_SCHEME_ID, resolveIsDark } from '../utils/ThemePalette';

const DOMAIN: number = 0xA000;

export default class EntryAbility extends UIAbility {
  private pendingShareData: string = ''
  private trashCleanupTimerId: number = -1
  private maintenanceRunning: boolean = false
  private dbHelperReady: boolean = false
  private preferencesReady: boolean = false
  private workspaceInitStarted: boolean = false

  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    DBHelper.configureBibKeys(BibKeyService.assign, BibKeyService.suffix, LiteratureItem.validBibKey,
      BibKeyService.alternative)
    try {
      this.context.getApplicationContext().setColorMode(ConfigurationConstant.ColorMode.COLOR_MODE_NOT_SET);
    } catch (err) {
      hilog.error(DOMAIN, 'testTag', 'Failed to set colorMode. Cause: %{public}s', JSON.stringify(err));
    }
    hilog.info(DOMAIN, 'testTag', '%{public}s', 'Ability onCreate');
    this.pendingShareData = this.extractShareData(want)
    // Only a cold launch starts the signature. Reopening an existing workspace never replays it.
    AppStorage.setOrCreate<boolean>('playLaunchSignature', true)
  }

  onDestroy(): void {
    if (this.trashCleanupTimerId !== -1) {
      clearInterval(this.trashCleanupTimerId)
      this.trashCleanupTimerId = -1
    }
    hilog.info(DOMAIN, 'testTag', '%{public}s', 'Ability onDestroy');
  }

  onConfigurationUpdate(newConfig: Configuration): void {
    // When the system color mode changes and the app is in auto (follow system) mode,
    // re-apply the theme palette so runtime tokens match the new effective mode.
    const currentMode: number = AppStorage.get<number>('currentColorMode') ?? 1
    if (currentMode === 2) {
      const schemeId: string = AppStorage.get<string>('currentColorScheme') ?? DEFAULT_SCHEME_ID
      const isDark: boolean = newConfig.colorMode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK
      applyThemeToAppStorage(schemeId, isDark)
      hilog.info(DOMAIN, 'testTag', 'System colorMode changed, re-applied theme (isDark=%{public}s)', isDark.toString())
    }
  }

  onNewWant(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    hilog.info(DOMAIN, 'testTag', 'onNewWant action=%{public}s', want.action ?? '');
    const data: string = this.extractShareData(want)
    if (data.length > 0) {
      AppStorage.setOrCreate('pendingSmartImport', data)
    }
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    hilog.info(DOMAIN, 'testTag', '%{public}s', 'Ability onWindowStageCreate');

    AppStorage.setOrCreate('selectedArticleId', 0);
    AppStorage.setOrCreate('localDataVersion', 0);
    AppStorage.setOrCreate('cloudSyncDataVersion', 0);
    AppStorage.setOrCreate('localUnreadCount', 0);
    AppStorage.setOrCreate('activeTabType', 'library');
    AppStorage.setOrCreate('activeTabId', 'library');
    AppStorage.setOrCreate('abilityContext', this.context);
    AppStorage.setOrCreate('pendingSmartImport', '');
    AppStorage.setOrCreate('openHelpGuide', 0);
    AppStorage.setOrCreate('websiteDataVersion', 0);
    AppStorage.setOrCreate('selectedNodeVersion', 0);
    AppStorage.setOrCreate('prefsReady', 0);
    AppStorage.setOrCreate('dbReady', 0);
    AppStorage.setOrCreate('dbInitError', '');
    AppStorage.setOrCreate('storageInitError', '');
    AppStorage.setOrCreate('currentColorMode', 1);
    AppStorage.setOrCreate('currentColorScheme', 'A');
    AppStorage.setOrCreate('externalPermissionLost', false);
    AppStorage.setOrCreate('openStorageSettings', 0);

    // Load page immediately for fast startup. Preferences and DB init run in parallel;
    // the page uses @Watch on 'prefsReady' to re-read persisted sidebar/expanded state
    // once PreferencesUtil has initialized.
    windowStage.loadContent('pages/Index', (err) => {
      if (err.code) {
        hilog.error(DOMAIN, 'testTag', 'Failed to load the content. Cause: %{public}s', JSON.stringify(err));
        return;
      }
      hilog.info(DOMAIN, 'testTag', 'Succeeded in loading the content.');
      FoldMonitor.start(windowStage)
      if (this.pendingShareData.length > 0) {
        AppStorage.setOrCreate('pendingSmartImport', this.pendingShareData)
        this.pendingShareData = ''
      }
    });

    // Both stores must agree on the active library before publishing
    // readiness, activating a grant, restoring tabs or running cleanup.
    const prefs: Promise<void> = PreferencesUtil.init(this.context).then((): void => {
      hilog.info(DOMAIN, 'testTag', 'PreferencesUtil initialized');
      // Load API keys from the asset store (migrating plaintext prefs once).
      SecretStore.init(this.context).then((): void => {
        hilog.info(DOMAIN, 'testTag', 'SecretStore initialized');
      }).catch((err: Error): void => {
        hilog.warn(DOMAIN, 'testTag', 'SecretStore init failed: %{public}s', err.message);
      });
      // Load translation service secrets (dedicated asset alias, isolated from AI keys).
      TranslateManager.init(this.context).then((): void => {
        hilog.info(DOMAIN, 'testTag', 'TranslateManager initialized');
      }).catch((err: Error): void => {
        hilog.warn(DOMAIN, 'testTag', 'TranslateManager init failed: %{public}s', err.message);
      });
      // Apply saved color mode preference
      this.applySavedColorMode()
    })
    Promise.all([prefs, DBHelper.init(this.context)]).then(async (): Promise<void> => {
      await StorageService.recoverInterruptedSwitch()
      this.preferencesReady = true
      const v: number = AppStorage.get<number>('prefsReady') ?? 0
      AppStorage.setOrCreate<number>('prefsReady', v + 1)
      // Activate persisted permissions, TabManager, etc.
      await StorageService.activatePersistedPermission().then(() => {
        hilog.info(DOMAIN, 'testTag', 'Persisted permissions activated');
      }).catch((err: Error): void => {
        hilog.warn(DOMAIN, 'testTag', 'activatePersistedPermission failed: %{public}s', err.message);
        AppStorage.setOrCreate<string>('storageInitError', err.message)
      });
      hilog.info(DOMAIN, 'testTag', 'DBHelper initialized');
      this.dbHelperReady = true
      const readyVersion: number = AppStorage.get<number>('dbReady') ?? 0
      AppStorage.setOrCreate<number>('dbReady', readyVersion + 1)
      this.startWorkspaceSessionWhenReady()
      this.startTrashCleanupSchedule()
      this.cleanupExpiredTrash()
      // Load journal abbreviation database (non-blocking, lazy-loads from rawfile)
      JournalAbbrevService.init()
    }).catch((err: Error): void => {
      hilog.error(DOMAIN, 'testTag', 'Library initialization failed: %{public}s', err.message);
      AppStorage.setOrCreate<string>('dbInitError', err.message)
    });
  }

  private startWorkspaceSessionWhenReady(): void {
    if (this.workspaceInitStarted || !this.preferencesReady || !this.dbHelperReady) return
    this.workspaceInitStarted = true
    // BrowserTabManager must restore the browser session BEFORE
    // WorkspaceSessionManager.init() runs: the legacy-website migration inside
    // it routes old website context tabs into the browser session, which
    // requires the browser tabs already restored (id sequence synced, sessions
    // merged) — otherwise the migrated tabs would be overwritten by the later
    // browser restore.
    BrowserTabManager.init().then((): void => {
      TabManager.init().then((): void => {
        hilog.info(DOMAIN, 'testTag', 'TabManager initialized after DB and preferences');
      }).catch((err: Error): void => {
        this.workspaceInitStarted = false
        hilog.error(DOMAIN, 'testTag', 'TabManager init failed: %{public}s', err.message);
      });
    }).catch((err: Error): void => {
      this.workspaceInitStarted = false
      hilog.error(DOMAIN, 'testTag', 'BrowserTabManager init failed: %{public}s', err.message);
    });
  }

  onWindowStageDestroy(): void {
    FoldMonitor.stop()
    hilog.info(DOMAIN, 'testTag', '%{public}s', 'Ability onWindowStageDestroy');
  }

  onForeground(): void {
    AppStorage.setOrCreate<boolean>('rssInBackground', false)
    hilog.info(DOMAIN, 'testTag', '%{public}s', 'Ability onForeground');
    // Only run cleanup after DBHelper has fully initialized.
    // Previously this could fire before DB init, causing
    // cleanupOrphanedPrivateStorage to see 0 attachments and
    // delete every sandbox Storage/HEXID/ directory.
    if (this.dbHelperReady) {
      this.cleanupExpiredTrash()
    }
  }

  onBackground(): void {
    AppStorage.setOrCreate<boolean>('rssInBackground', true)
    hilog.info(DOMAIN, 'testTag', '%{public}s', 'Ability onBackground');
  }

  private async cleanupExpiredTrash(): Promise<void> {
    if (this.maintenanceRunning) return
    this.maintenanceRunning = true
    try {
      const result: TrashCleanupResult = await TrashService.cleanupExpired(this.context)
      if (result.deleted > 0) {
        const version: number = AppStorage.get<number>('localDataVersion') ?? 0
        AppStorage.setOrCreate<number>('localDataVersion', version + 1)
        hilog.info(DOMAIN, 'testTag', 'Expired trash cleaned: %{public}d', result.deleted)
      }
      await StorageService.cleanupOrphanedPrivateStorage(this.context)
      // Retention also applies when a feed's automatic refresh is disabled.
      await DBHelper.cleanupAllExpiredArticles()
      const feedVersion: number = AppStorage.get<number>('feedDataVersion') ?? 0
      AppStorage.setOrCreate<number>('feedDataVersion', feedVersion + 1)
    } catch (err) {
      hilog.warn(DOMAIN, 'testTag', 'Scheduled maintenance failed: %{public}s', (err as Error).message)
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
    if (want.action === 'ohos.want.action.sendData') {
      const parameters: Record<string, Object> = want.parameters ?? {}
      const content: string = (parameters['content'] as string) ?? ''
      if (content.length > 0) {
        hilog.info(DOMAIN, 'testTag', 'Share data from content: %{public}s', content.substring(0, 100));
        return content
      }
      const url: string = (parameters['url'] as string) ?? ''
      if (url.length > 0) {
        hilog.info(DOMAIN, 'testTag', 'Share data from url: %{public}s', url.substring(0, 100));
        return url
      }
      const text: string = (parameters['text'] as string) ?? ''
      if (text.length > 0) {
        hilog.info(DOMAIN, 'testTag', 'Share data from text: %{public}s', text.substring(0, 100));
        return text
      }
      const uri: string = want.uri ?? ''
      if (uri.length > 0) {
        hilog.info(DOMAIN, 'testTag', 'Share data from uri: %{public}s', uri.substring(0, 100));
        return uri
      }
    }
    return ''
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
