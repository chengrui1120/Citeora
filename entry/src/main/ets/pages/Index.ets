import { KeyCode } from '@kit.InputKit'
import { FrameCallback } from '@kit.ArkUI'
import { applyThemeToAppStorage, DEFAULT_SCHEME_ID, resolveIsDark } from '../utils/ThemePalette'
import { deviceInfo } from '@kit.BasicServicesKit'
import { FoldInsets, LayoutMetrics } from '../utils/LayoutMetrics'
import lazy { DisplayPolicy } from '../utils/DisplayPolicy'
import lazy { FoldMonitor } from '../utils/FoldMonitor'
import lazy { TransferTaskOverlay } from '../components/TransferTaskOverlay'
import lazy { CollectionTree } from '../components/CollectionTree'
import lazy { ArticleTable, FeedManagementLink } from '../components/ArticleTable'
import lazy { FeedManagerDialog } from '../components/FeedManagerDialog'
import { FeedManagementPlan } from '../model/FeedManagement'
import lazy { ArticleDetail } from '../components/ArticleDetail'
import lazy { LocalArticleTable } from '../components/LocalArticleTable'
import lazy { LocalArticleDetail } from '../components/LocalArticleDetail'
import lazy { WorkspaceHeader } from '../components/WorkspaceHeader'
import { LaunchSignature } from '../components/LaunchSignature'
import lazy { NotesSidePanel } from '../components/NotesSidePanel'
import lazy { PdfReaderView, readerReadyForReplacement } from '../components/PdfReaderView'
import lazy { PdfVersionDialog } from '../components/PdfVersionDialog'
import lazy { PdfVersionPreview, PdfVersionService } from '../services/PdfVersionService'
import lazy { EmptyState } from '../components/EmptyState'
import lazy { BrowserView } from '../components/BrowserView'
import lazy { FtsSearchDialog } from '../components/FtsSearchDialog'
import lazy { DeleteParticleAnimation } from '../components/DeleteParticleAnimation'
import { RssFeed } from '../model/RssFeed'
import { RssArticle } from '../model/RssArticle'
import { LocalArticle } from '../model/LocalArticle'
import { LiteratureItem } from '../model/LiteratureItem'
import { MetadataDraft } from '../model/MetadataDraft'
import { Attachment } from '../model/Attachment'
import { ReadStatus } from '../model/ReadStatus'
import { Collection } from '../model/Collection'
import { WorkspaceTab } from '../model/WorkspaceTab'
import { Note } from '../model/Note'
import lazy { MindmapDialog } from '../components/MindmapDialog'
import lazy { AiAssistantPanel, AiStreamDialog } from '../components/AiStreamDialog'
import lazy { AiTaskQueueDialog, AiTaskRec } from '../components/AiTaskQueueDialog'
import lazy { LlmMessage, LlmService, LlmUsage, RoundPrompt } from '../services/llm/LlmService'
import lazy { AiReviewResultDialog } from '../components/AiReviewResultDialog'
import { DBHelper, PdfVersionSwitch } from '../model/DBHelper'
import lazy { DoiService } from '../services/DoiService'
import lazy { RssParser } from '../services/RssParser'
import lazy { WorkspaceSessionManager as TabManager } from '../services/WorkspaceSessionManager'
import lazy { BrowserTabManager } from '../services/BrowserTabManager'
import lazy { SmartImportDialog } from '../components/SmartImportDialog'
import lazy { AddFeedDialog } from '../components/AddFeedDialog'
import lazy { AddWebsiteDialog } from '../components/AddWebsiteDialog'
import { PreferencesUtil } from '../utils/PreferencesUtil'
import { PdfTextCache } from '../utils/PdfTextCache'
import lazy { CookieManager } from '../services/CookieManager'
import lazy { BrowserImportRequest, SmartImportResult, SmartImportService } from '../services/SmartImportService'
import lazy { IeeeService } from '../services/IeeeService'
import lazy { StorageService } from '../services/StorageService'
import lazy { CloudSyncResult, CloudSyncService } from '../services/CloudSyncService'
import lazy { ManualPdfImportResult, ManualPdfImportService } from '../services/ManualPdfImportService'
import lazy { TrashCleanupResult, TrashService } from '../services/TrashService'
import lazy { MigrationService } from '../services/MigrationService'
import lazy { StorageSettingsDialog, WelcomeStorageDialog } from '../components/StorageSettingsDialog'
import lazy { CloudSyncOverlay } from '../components/CloudSyncOverlay'
import lazy { HelpGuideDialog } from '../components/HelpGuideDialog'
import lazy { CitationExportDialog } from '../components/CitationExportDialog'
import lazy { BibKeyRules } from '../components/BibKeyRules'
import lazy { StartupFailure } from '../components/StartupFailure'
import { common } from '@kit.AbilityKit'
import { ConfigurationConstant } from '@kit.AbilityKit'
import { hilog } from '@kit.PerformanceAnalysisKit'
import { fileIo as fs } from '@kit.CoreFileKit'
import { unifiedDataChannel, uniformTypeDescriptor } from '@kit.ArkData'
import { I18nUtil } from '../utils/I18nUtil'

const DOMAIN: number = 0xA000
const TAG: string = 'Index'
const SIDEBAR_ANIM_DURATION: number = 100
const SIDEBAR_ANIM_CURVE: Curve = Curve.EaseOut
const LOCAL_ARTICLE_PAGE_SIZE: number = 200
const RSS_ARTICLE_PAGE_SIZE: number = 200
const MAX_INTERACTIVE_CITATION_EXPORT_ITEMS: number = 5000

class AfterReaderClose extends FrameCallback {
  private done: () => void
  constructor(done: () => void) {
    super()
    this.done = done
  }

  onIdle(_time: number): void {
    this.done()
  }
}

// onIdle may be deferred indefinitely on a busy renderer. Either the first idle
// frame or the fallback can release startup work, never both.
class AfterWorkspaceFrame extends FrameCallback {
  private timer: number
  private done?: () => void

  constructor(done: () => void) {
    super()
    this.done = done
    this.timer = setTimeout((): void => this.onIdle(0), 500)
  }

  cancel(): void {
    if (!this.done) return
    clearTimeout(this.timer)
    this.done = undefined
  }

  onIdle(_time: number): void {
    const task = this.done
    this.cancel()
    task?.()
  }
}

@Entry
@Component
struct Index {
  @State @Watch('onLeftOpenChanged') isLeftOpen: boolean = true
  @State @Watch('onRightOpenChanged') isRightOpen: boolean = false
  // A temporary reading layout. Keep both panel preferences and mounted
  // editors intact while the document takes the entire workspace.
  @State pdfFocused: boolean = false
  // Phone adaptation: below this width the left sidebar becomes an overlay
  // drawer instead of a push-layout column.
  @State isNarrowLayout: boolean = false
  /** Which drawer opened most recently — the later one layers on top when
   * both are open on a phone. */
  @State topDrawerSide: string = 'right'
  @State contentAreaWidth: number = 0
  @State windowHeight: number = 0
  @StorageProp('foldInsets') fold: FoldInsets = new FoldInsets()
  @StorageLink('uiDensity') @Watch('publishMetrics') density: number = 0
  @StorageLink('uiText') @Watch('publishMetrics') textSize: number = 0
  @StorageLink('deviceLayout') @Watch('onDeviceLayoutChanged') deviceLayout: number = 0
  @StorageLink('screenDirection') screenDirection: number = 0
  @StorageLink('layoutMetrics') ui: LayoutMetrics = new LayoutMetrics()
  private desktop: boolean = deviceInfo.deviceType === '2in1' || deviceInfo.deviceType === 'pc'
  private resizeStart: number = 0
  @State resizingPane: boolean = false
  @StorageLink('prefsReady') @Watch('onPrefsReady') prefsReady: number = 0
  @StorageLink('dbReady') @Watch('onDbReady') dbReady: number = 0
  @StorageProp('workspaceRestoring') @Watch('connectWorkspaceWhenReady') workspaceRestoring: boolean = true
  @StorageLink('playLaunchSignature') @Watch('onLaunchVisibilityChanged') playLaunchSignature: boolean = false
  @StorageLink('dbInitError') @Watch('onStartupErrorChanged') dbInitError: string = ''
  @StorageLink('storageInitError') @Watch('onStorageInitError') storageInitError: string = ''
  @StorageLink('externalPermissionLost') @Watch('onExternalPermissionLost') externalPermissionLost: boolean = false
  private prefsInitialized: boolean = false
  @StorageLink('selectedFeedId') @Watch('onSelectedFeedIdChanged') selectedFeedId: number = 0
  @StorageLink('feedDataVersion') @Watch('onFeedDataVersionChanged') feedDataVersion: number = 0
  @StorageLink('cloudSessionRecovered') @Watch('onCloudSessionRecovered') cloudSessionRecovered: number = 0
  @StorageLink('cloudDeferredRetryTick') @Watch('onCloudDeferredRetry') cloudDeferredRetryTick: number = 0
  @StorageLink('feedCount') feedCount: number = 0
  @StorageLink('newlyAddedFeedId') @Watch('onNewlyAddedFeedIdChanged') newlyAddedFeedId: number = 0
  @StorageLink('feedUnreadCounts') feedUnreadCounts: Record<string, number> = {}
  @StorageLink('rssReadVersion') rssReadVersion: number = 0
  @StorageLink('rssPendingReadCount') rssPendingReadCount: number = 0
  @State selectedFeedTitle: string = ''
  @State articles: Array<RssArticle> = []
  @State selectedArticleId: number = 0
  @State readingArticleId: number = 0
  @State selectedArticle: RssArticle = new RssArticle()
  @State isRefreshing: boolean = false
  @State isLoadingArticles: boolean = false
  @State rssHasMore: boolean = false
  @State rssFilter: number = 0
  @StorageProp('rssInBackground') @Watch('onStartupVisibilityChanged') rssInBackground: boolean = false
  @StorageProp('cloudTaskOpen') @Watch('rssVisibilityChanged') rssCloudBlock: boolean = false
  @StorageProp('transferTaskOpen') @Watch('rssVisibilityChanged') rssTransferBlock: boolean = false
  // Pause the reading timer while the RSS detail owns an import or classification dialog.
  @State @Watch('rssVisibilityChanged') rssReadPanel: boolean = false
  @State @Watch('rssVisibilityChanged') feedManagerOpen: boolean = false
  private feedManagerBack: (() => void) | null = null
  private feedManagerEditId: number = 0
  @State @Watch('rssVisibilityChanged') rssDrawer: boolean = false
  private rssManualUnread: number = 0
  private rssOffsets: Map<string, number> = new Map<string, number>()
  @State rssAnchor: number = 0
  @State rssLoadingMore: boolean = false
  @State loadErrorMessage: string = ''
  @State isFirstLaunch: boolean = true
  @StorageLink('localDataVersion') @Watch('onLocalDataVersionChanged') localDataVersion: number = 0
  @StorageProp('recentReadingVersion') @Watch('onRecentReadingChanged') recentReadingVersion: number = 0
  @StorageLink('bibKeyVersion') @Watch('onBibKeyVersionChanged') bibKeyVersion: number = 0
  @StorageLink('cloudSyncDataVersion') @Watch('onCloudSyncDataVersionChanged') cloudSyncDataVersion: number = 0
  @StorageLink('localUnreadCount') localUnreadCount: number = 0
  @State localArticles: Array<LocalArticle> = []
  @State localHasMore: boolean = false
  @State localLoadingMore: boolean = false
  @State @Watch('onSelectedLocalArticleIdChanged') selectedLocalArticleId: number = 0
  @State selectedLocalArticle: LocalArticle = new LocalArticle()
  @State localFeedTitle: ResourceStr = ''
  @State activeTabType: string = 'library'
  @State activeTabId: string = 'library'
  @State tabRestored: boolean = false
  private detachTabs?: () => void
  private workspaceMounted: boolean = false
  private startupWorkStarted: boolean = false
  private startupFrame?: AfterWorkspaceFrame
  private pageDisposed: boolean = false
  @State activePdfArticleId: number = 0
  @State mountedPdfTabs: Array<WorkspaceTab> = []
  @State browserCurrentUrl: string = ''
  @State fetchPdfTrigger: number = 0

  private importRequest: number = 0
  @State tabBarVersion: number = 0
  @StorageLink('pendingSmartImport') @Watch('onPendingSmartImport') pendingSmartImport: string = ''
  @StorageLink('openHelpGuide') @Watch('onHelpGuideRequested') openHelpGuideTrigger: number = 0
  @StorageLink('openAddFeedDialog') @Watch('onOpenAddFeedDialog') openAddFeedDialog: number = 0
  @StorageLink('openAddWebsite') @Watch('onOpenAddWebsite') openAddWebsiteTrigger: number = 0
  @StorageLink('openStorageSettings') @Watch('onOpenStorageSettings') openStorageSettingsTrigger: number = 0
  @StorageLink('helpGuideFirstRun') helpGuideFirstRun: boolean = false
  @StorageLink('themeFontPrimary') fontPrimary: string = ''
  @StorageLink('themeFontSecondary') fontSecondary: string = ''
  @StorageLink('themePageBackground') @Watch('onTopSurfaceChanged') pageBackground: string = ''
  @StorageLink('themeHoverOverlay') hoverOverlay: string = ''
  @StorageLink('themeBrandPrimary') brandPrimary: string = ''
  @StorageLink('themeRowSelected') rowSelected: string = ''
  @StorageLink('themeComponentBackground') componentBackground: string = ''
  @StorageLink('themeShadowColor') shadowColor: string = ''
  @StorageLink('themeSidebarBackground') sidebarBackground: string = ''
  @StorageLink('themeFontWarning') fontWarning: string = ''
  @StorageLink('themeWarningBackground') warningBackground: string = ''
  @StorageLink('currentColorMode') currentColorMode: number = 1
  private websiteImportController: CustomDialogController | null = null
  @State searchFocusTrigger: number = 0
  @State pdfSearchFocusTrigger: number = 0
  @State localSearchQuery: string = ''
  @State localYearOrder: number = 0
  private localSearchTimer: number = -1
  private libraryScope: string = ''
  private globalPreviewId: number = 0
  private selectionToken: number = 0
  private pendingLibrarySelection: number = 0
  @State @Watch('rssVisibilityChanged') showCitationDialog: boolean = false
  @State @Watch('rssVisibilityChanged') showBibRules: boolean = false
  @State @Watch('rssVisibilityChanged') showInitialStorage: boolean = false
  @StorageProp('detailEditorOpen') detailEditorOpen: boolean = false
  @State rightPaneMode: string = 'detail'
  @StorageLink('themeButtonSecondaryBg') rpaneSecondaryBg: string = ''
  @State @Watch('rssVisibilityChanged') showSettings: boolean = false
  @State @Watch('rssVisibilityChanged') showCloudSync: boolean = false
  @StorageLink('cloudAutoPolicyVersion') @Watch('onAutoPolicyChanged') cloudAutoPolicyVersion: number = 0
  @State showPermissionBanner: boolean = false
  @State storageEntry: boolean = false
  private settingsNavigation: ((destination: number | null) => void) | null = null
  private openingPaper: number = 0
  @State private closedCount: number = 0
  private undoCloseTimer: number = -1
  @State isDragOver: boolean = false
  @State citationArticles: Array<LiteratureItem> = []
  private citationRequest: number = 0
  @State citationCollection: number = -1
  @State articleDeleteAnimActive: boolean = false
  @State articleDeleteAnimX: number = 0
  @State articleDeleteAnimY: number = 0
  @State articleDeleteAnimKey: number = 0
  private get importAlignment(): DialogAlignment {
    return this.ui.compactWindow ? DialogAlignment.Bottom : DialogAlignment.Center
  }
  private smartImportController: CustomDialogController | null = null
  private pdfVersionController: CustomDialogController | null = null
  private reviewPdfReplacement = (item: LiteratureItem, old: Attachment, file: Attachment): Promise<PdfVersionSwitch | null> =>
    this.reviewPdf(item, old, file)
  private migrateOldPdf = async (item: LiteratureItem, context: common.UIAbilityContext): Promise<boolean> => {
    if (!await this.checkPdfVersionReady(item.id) || !await MigrationService.migrateItem(item, context)) return false
    this.localDataVersion++
    return true
  }
  private searchBack: (() => boolean) | null = null
  ftsSearchController: CustomDialogController = new CustomDialogController({
    builder: FtsSearchDialog({
      registerBack: (fn: (() => boolean) | null): void => { this.searchBack = fn },
      getQuery: (): string => this.isLibraryView && this.activeTabId !== 'col_trash' ? this.localSearchQuery : '',
      onArticleClick: (articleId: number): void => {
        this.selectSearchResult(articleId)
      },
      onArticleDoubleClick: (articleId: number): void => {
        this.handleLocalArticleDoubleClick(articleId)
      }
    }),
    alignment: DialogAlignment.Center,
    customStyle: true,
    onWillDismiss: (action: DismissDialogAction) => {
      if (action.reason === DismissReason.PRESS_BACK && this.searchBack && this.searchBack()) return
      action.dismiss()
    }
  })
  helpGuideController: CustomDialogController = new CustomDialogController({
    builder: HelpGuideDialog({
      firstRun: AppStorage.get<boolean>('helpGuideFirstRun') ?? false,
      onFinished: (): void => {
        PreferencesUtil.setHelpGuideSeen()
        this.helpGuideFirstRun = false
      }
    }),
    alignment: DialogAlignment.Center,
    customStyle: true,
    autoCancel: false
  })
  feedManagerController: CustomDialogController = new CustomDialogController({
    builder: FeedManagerDialog({
      initialId: (): number => this.selectedFeedId,
      editId: (): number => this.feedManagerEditId,
      registerBack: (fn: (() => void) | null): void => { this.feedManagerBack = fn },
      onSaved: (plan: FeedManagementPlan, added: number): void => this.feedsSaved(plan, added)
    }),
    alignment: DialogAlignment.Center,
    customStyle: true,
    autoCancel: false,
    onWillDismiss: (action: DismissDialogAction): void => {
      if (this.feedManagerBack) this.feedManagerBack()
      else action.dismiss()
    },
    onDidDisappear: (): void => {
      this.feedManagerBack = null
      this.feedManagerOpen = false
    }
  })
  addFeedController: CustomDialogController = new CustomDialogController({
    builder: AddFeedDialog({
      onFeedAdded: (feedId: number): void => {
        AppStorage.setOrCreate('addFeedResultId', feedId)
      }
    }),
    alignment: DialogAlignment.Center,
    customStyle: true
  })
  addWebsiteController: CustomDialogController = new CustomDialogController({
    builder: AddWebsiteDialog({
      onWebsiteAdded: (siteId: number, name: string, url: string): void => {
        AppStorage.setOrCreate('addWebsiteResult', JSON.stringify({ id: siteId, name: name, url: url }))
      }
    }),
    alignment: DialogAlignment.Center,
    customStyle: true
  })

  @State leftWidth: number = 260
  @State rightWidth: number = 320
  private refreshTimerId: number = -1
  private autoRefreshRunning: boolean = false
  private rssRefreshQueued: boolean = false
  private rssMergePending: boolean = false
  private rssFocusedChecks: number = 0
  private rssNextFocus: number = 0
  private rssActiveDownloads: Map<number, string> | undefined = undefined
  private rssPassClaims: Set<Map<number, string>> | undefined = undefined
  private autoCloudSyncTimerId: number = -1
  private autoCloudSyncRunning: boolean = false
  private autoCloudSyncAppOpen: boolean = false
  private autoCloudSyncPending: boolean = false
  // In-memory fallback when a catalog change cannot be persisted. The
  // service owns the durable marker and acknowledges it on publication.
  private autoCatalogDirty: boolean = false
  private autoCatalogTarget: string = ''
  private autoCloudRetryUntil: number = 0
  private autoCloudRetryTarget: string = ''
  private feedViewToken: number = 0
  private refreshingFeedId: number = 0
  private feedRefreshToken: number = 0
  private pendingEmptyFeedView: number = 0
  private feedRefreshPass: Promise<void> | undefined = undefined
  private refreshingAllFull: boolean = false
  private feedDownloads: Map<number, string> | undefined = undefined
  private localLoadToken: number = 0
  private rssLoadToken: number = 0
  private localMutationRunning: boolean = false
  private manualPdfImportRunning: boolean = false
  private aiSummaryRunning: boolean = false
  @State mindmapMarkdown: string = ''
  @StorageProp('aiEnabled') @Watch('aiAvailabilityChanged') aiEnabled: boolean = false
  @State assistantOpen: boolean = false
  @State notesExpanded: boolean = false
  @State aiPageRequest: number = 0
  @State aiPageSource: string = ''
  @State aiStreamSourceId: string = ''
  private aiJumpToken: number = 0
  private versionReturnPending: boolean = false
  @State aiStreamArticleId: number = 0
  @State aiStreamTitle: string = ''
  @State aiStreamAbstract: string = ''
  aiStreamController: CustomDialogController = new CustomDialogController({
    builder: AiStreamDialog({
      articleId: $aiStreamArticleId,
      expectedSource: this.aiStreamSourceId,
      articleTitle: $aiStreamTitle,
      articleAbstract: $aiStreamAbstract,
      onPage: (id: number, page: number, source?: string) => { this.jumpToSource(id, page, source) },
      onFinished: (): void => {
        this.localDataVersion++
      }
    }),
    alignment: DialogAlignment.Center,
    customStyle: true,
    autoCancel: false
  })
  mindmapController: CustomDialogController = new CustomDialogController({
    builder: MindmapDialog({ markdown: this.mindmapMarkdown }),
    alignment: DialogAlignment.Center,
    customStyle: true,
    autoCancel: true
  })
  @State aiTasks: Array<AiTaskRec> = []
  aiTaskQueueController: CustomDialogController = new CustomDialogController({
    builder: AiTaskQueueDialog({
      tasks: $aiTasks,
      retryOne: (task: AiTaskRec): void => {
        this.retryAiTask(task)
      }
    }),
    alignment: DialogAlignment.Center,
    customStyle: true,
    autoCancel: true
  })
  @State aiReviewText: string = ''
  @State aiReviewHeading: string = ''
  aiReviewResultController: CustomDialogController = new CustomDialogController({
    builder: AiReviewResultDialog({
      reviewText: $aiReviewText,
      reviewHeading: $aiReviewHeading
    }),
    alignment: DialogAlignment.Center,
    customStyle: true,
    autoCancel: true
  })
  private batchAuthorFillRunning: boolean = false
  private libraryMaintenanceStarted: boolean = false
  private helpRequestTimerId: number = -1

  private completeInitialStorageSetup(): void {
    this.isFirstLaunch = false
    // Verified persistence (await flush + read-back): a fire-and-forget
    // flush loses the marker when the app exits right after the dialog,
    // which re-showed the first-launch storage picker on later launches.
    // Two redundant markers — either surviving is enough to never re-prompt.
    const markDone = async (): Promise<void> => {
      try {
        await PreferencesUtil.setFirstLaunchDoneAndWait()
        await PreferencesUtil.setStorageSetupDoneAndWait()
      } catch (e) {
        hilog.error(DOMAIN, TAG,
          `storage setup markers failed: ${(e as Error).message}`)
        PreferencesUtil.setFirstLaunchDone()
      }
    }
    markDone()
  }

  private openHelpGuide(): void {
    this.helpGuideFirstRun = !PreferencesUtil.hasSeenHelpGuide()
    this.helpGuideController.open()
  }

  private requestInitialStorageLocation(): void {
    if (!this.isFirstLaunch || PreferencesUtil.isStorageSetupDone() ||
      PreferencesUtil.getStorageUri().length > 0) {
      return
    }
    // Mounted inline with the restored workspace, under the cold-start signature.
    this.showInitialStorage = true
  }

  private syncMountedPdfTabs(): void {
    const openTabs: Array<WorkspaceTab> = TabManager.getPdfTabs()
    if (this.activeTabType !== 'pdf') {
      this.mountedPdfTabs = []
      return
    }
    for (let i: number = 0; i < openTabs.length; i++) {
      if (openTabs[i].articleId === this.activePdfArticleId) {
        this.mountedPdfTabs = [openTabs[i]]
        return
      }
    }
    this.mountedPdfTabs = []
  }

  private ensurePdfTabMounted(tab: WorkspaceTab): void {
    if (tab.type !== 'pdf') {
      // Release the decoded file and page caches. PdfReaderView can finish
      // saving progress and annotations after the new list has loaded.
      this.mountedPdfTabs = []
      return
    }
    this.mountedPdfTabs = [tab]
  }

  private getCurrentCollectionId(): number {
    if (this.activeTabType === 'collection' && this.activeTabId.startsWith('col_')) {
      const colId: number = parseInt(this.activeTabId.substring(4))
      if (!isNaN(colId) && colId > 0) {
        return colId
      }
    }
    return 0
  }

  aboutToAppear(): void {
    this.pageDisposed = false
    AppStorage.setOrCreate('helpGuideFirstRun', false)
    hilog.info(DOMAIN, TAG, 'aboutToAppear')
    // Storage links may already contain the final values on a slow first render
    // or on a replacement window. @Watch only observes subsequent changes.
    this.onPrefsReady()
    if (this.externalPermissionLost) this.onExternalPermissionLost()
  }

  private connectWorkspaceWhenReady(): void {
    if (this.pageDisposed || this.workspaceRestoring || this.detachTabs || this.prefsReady <= 0 || this.dbReady <= 0) return
    this.detachTabs = TabManager.setCallbacks(
      (): void => {
        this.closedCount = 0
        this.syncMountedPdfTabs()
        this.tabBarVersion++
      },
      (): void => {
        this.activeTabId = TabManager.getActiveTabId()
        const tab: WorkspaceTab | null = TabManager.getActiveTab()
        if (tab !== null) {
          this.activeTabType = tab.type
          this.ensurePdfTabMounted(tab)
          this.onActiveTabChanged(tab)
        }
        this.tabRestored = true
        this.tabBarVersion++
      }
    )
  }

  private onTopSurfaceChanged(): void {
    this.getUIContext().getHostContext()?.eventHub.emit('citeora.topSurfaceChanged')
  }

  private onLaunchVisibilityChanged(): void {
    this.onStartupVisibilityChanged()
    this.onTopSurfaceChanged()
  }

  private onStartupErrorChanged(): void {
    this.onDbInitError()
    this.onTopSurfaceChanged()
  }

  private onStartupVisibilityChanged(): void {
    this.rssVisibilityChanged()
    if (this.rssInBackground) {
      this.startupFrame?.cancel()
      this.startupFrame = undefined
      return
    }
    this.scheduleVisibleWork()
    if (this.prefsInitialized && this.screenDirection > 0 && !this.playLaunchSignature) {
      DisplayPolicy.apply(this.getUIContext())
    }
    if (this.rssRefreshStarted && !this.playLaunchSignature) this.autoRefresh(true)
  }

  private scheduleVisibleWork(): void {
    if (this.pageDisposed || !this.workspaceMounted || this.rssInBackground || this.playLaunchSignature ||
      this.startupFrame || (this.startupWorkStarted && !this.pendingSmartImport)) return
    this.startupFrame = new AfterWorkspaceFrame((): void => {
      this.startupFrame = undefined
      if (this.pageDisposed || !this.workspaceMounted || this.rssInBackground || this.playLaunchSignature) return
      if (this.pendingSmartImport) this.onPendingSmartImport()
      if (this.startupWorkStarted) return
      this.startupWorkStarted = true
      this.getUIContext().getHostContext()?.eventHub.emit('citeora.workspaceVisible')
      this.startLibraryMaintenanceWhenReady()
      this.startRssRefreshWhenReady()
      this.scheduleAutoCloudSync(1000, true)
    })
    try {
      this.getUIContext().postFrameCallback(this.startupFrame)
    } catch (_) {}
  }

  aboutToDisappear(): void {
    this.pageDisposed = true
    this.workspaceMounted = false
    this.detachTabs?.()
    this.detachTabs = undefined
    this.aiJumpToken++
    this.expireClosed()
    this.openingPaper++
    this.exportIntent++
    this.citationRequest++
    this.cancelLocalSearch()
    this.selectionToken++
    if (this.refreshTimerId !== -1) {
      clearInterval(this.refreshTimerId)
      this.refreshTimerId = -1
    }
    this.clearArticleReadTimer()
    this.startupFrame?.cancel()
    if (this.helpRequestTimerId !== -1) clearTimeout(this.helpRequestTimerId)
    if (this.autoCloudSyncTimerId !== -1) clearTimeout(this.autoCloudSyncTimerId)
    this.startupFrame = undefined
    this.helpRequestTimerId = -1
    this.autoCloudSyncTimerId = -1
  }

  private onActiveTabChanged(tab: WorkspaceTab): void {
    if (tab.type !== 'pdf') this.pdfFocused = false
    this.openingPaper++
    this.exportIntent++
    if (tab.type !== 'pdf' || tab.articleId !== this.aiStreamArticleId) {
      this.assistantOpen = false
      this.aiJumpToken++
      this.aiPageSource = ''
      this.aiPageRequest = 0
    }
    this.notesExpanded = false
    this.feedViewToken++
    this.rssDrawer = false
    this.rssReadPanel = false
    this.rssFilter = 0
    this.rssAnchor = this.rssOffsets.get(tab.id + ':' + this.rssFilter) ?? 0
    if (tab.type === 'feed' || tab.type === 'subscription') {
      if (this.isNarrowLayout) this.isLeftOpen = false
      this.rssManualUnread = 0
      this.rightPaneMode = 'detail'
      this.selectedArticleId = 0
      this.selectedArticle = new RssArticle()
      this.articles = []
      this.isRightOpen = false
    }
    this.rssLoadToken++
    this.rssLoadingMore = false
    this.isLoadingArticles = false
    this.cancelLocalSearch()
    this.localSearchQuery = ''
    this.globalPreviewId = 0
    this.selectionToken++
    this.clearArticleReadTimer()
    if (tab.type === 'library' || tab.type === 'collection') {
      this.selectedFeedId = 0
      const nodeId: string = tab.id === 'library' ? 'root_library' : tab.id
      if (this.libraryScope !== nodeId) {
        this.libraryScope = nodeId
        // The previous page must not remain clickable during an async query.
        this.localArticles = []
        this.localFeedTitle = ''
        if (this.selectedLocalArticleId > 0) this.clearLibrarySelection()
      } else if (this.selectedLocalArticleId > 0 && !this.visibleLibrarySelection()) {
        this.clearLibrarySelection()
      }
      this.localYearOrder = PreferencesUtil.getLayoutNumber('libraryOrder.' + nodeId, nodeId === 'col_reading' ? -4 : 0)
      PreferencesUtil.setSelectedNodeId(nodeId)
      this.bumpSelectedNodeVersion()
      this.loadLocalArticles()
      this.restoreSelectedLocalArticle()
    } else if (tab.type === 'feed') {
      const feedId: number = parseInt(tab.id.replace('feed_', ''))
      if (feedId > 0) {
        // The selectedFeedId watcher can start the load synchronously.
        // Repeated clicks and cold restores must still start their own load.
        this.selectedFeedId = feedId
        PreferencesUtil.setSelectedNodeId(tab.id)
        this.bumpSelectedNodeVersion()
        if (!this.isLoadingArticles) this.loadFeedData(feedId)
      }
    } else if (tab.type === 'subscription') {
      this.selectedFeedId = 0
      PreferencesUtil.setSelectedNodeId('root_subscriptions')
      this.bumpSelectedNodeVersion()
      // On a cold restore the sidebar has not published its feed count yet.
      if ((!this.tabRestored || this.feedCount > 0) && !this.isLoadingArticles) {
        this.loadAggregateFeedData()
      }
    } else if (tab.type === 'websites') {
      this.selectedFeedId = 0
      this.isRightOpen = false
      if (this.isNarrowLayout && this.isLeftOpen) {
        this.isLeftOpen = false
      }
      PreferencesUtil.setSelectedNodeId('root_websites')
      this.bumpSelectedNodeVersion()
    } else if (tab.type === 'pdf') {
      this.activePdfArticleId = tab.articleId
      if (this.isNarrowLayout) {
        this.isLeftOpen = false
        this.isRightOpen = false
      }
      this.loadPdfInspector(tab.articleId)
      const contextTab: WorkspaceTab = TabManager.getCurrentContext()
      const contextNodeId: string = contextTab.id === 'library' ? 'root_library' :
        contextTab.type === 'subscription' ? 'root_subscriptions' : contextTab.id
      if (contextNodeId.length > 0) {
        PreferencesUtil.setSelectedNodeId(contextNodeId)
        this.bumpSelectedNodeVersion()
      }
    }
  }

  private bumpSelectedNodeVersion(): void {
    const v: number = AppStorage.get<number>('selectedNodeVersion') ?? 0
    AppStorage.setOrCreate<number>('selectedNodeVersion', v + 1)
  }

  private localArticleRestored: boolean = false

  private clearLibrarySelection(): void {
    this.globalPreviewId = 0
    this.selectedLocalArticleId = 0
    this.selectedLocalArticle = new LocalArticle()
    if (this.isRightOpen && this.rightPaneMode === 'detail' && this.detailFloats()) this.isRightOpen = false
  }

  private visibleLibrarySelection(): boolean {
    const id = this.selectedLocalArticleId
    if (id <= 0) return false
    // The old inspector stays visible until the requested row is loaded.
    // A shortcut in that interval must not export the previous selection.
    if (this.pendingLibrarySelection > 0 && this.pendingLibrarySelection === this.selectionToken) return false
    // Global search offers an explicit inspector for results outside the
    // current category or page. That exception ends when the preview closes.
    if (this.globalPreviewId === id && this.isRightOpen && this.rightPaneMode === 'detail') return true
    const row = this.findLocalArticleById(id)
    const query = this.localSearchQuery.trim().toLowerCase()
    return !!row && (!query || DBHelper.matchesLibrarySearch(row, query))
  }

  private async savedInScope(id: number): Promise<boolean> {
    if (this.activeTabId === 'col_trash') return false
    if (this.activeTabId === 'col_recent' || this.activeTabId === 'col_reading') {
      const rows = this.activeTabId === 'col_recent' ? await DBHelper.queryRecentLocalArticles(50) :
        await DBHelper.queryRecentlyReadArticles(50)
      return rows.some((row: LiteratureItem): boolean => row.id === id)
    }
    const collection = this.getCurrentCollectionId()
    if (!collection && this.activeTabId !== 'col_unfiled') return true
    const groups = await DBHelper.queryCollectionIdsByArticleId(id)
    return collection > 0 ? groups.includes(collection) : !groups.length
  }

  private async restoreSelectedLocalArticle(): Promise<void> {
    if (this.localArticleRestored) return
    this.localArticleRestored = true
    const savedId: number = PreferencesUtil.getSelectedLocalArticleId()
    if (savedId <= 0) return
    try {
      const token: number = this.selectionToken
      const version: number = this.localDataVersion
      const article: LiteratureItem | null = await this.savedInScope(savedId) ?
        await DBHelper.queryActiveLiteratureItemById(savedId) : null
      if (version !== this.localDataVersion && token === this.selectionToken) {
        this.localArticleRestored = false
        this.restoreSelectedLocalArticle()
        return
      }
      if (token !== this.selectionToken) return
      if (article === null) {
        PreferencesUtil.setSelectedLocalArticleId(0)
        return
      }
      this.selectedLocalArticleId = savedId
      this.selectedLocalArticle = article
      // Only auto-open the detail panel on wide screens; on phones the
      // floating drawer would cover most of the content area.
      if (PreferencesUtil.getIsRightOpen() && !this.detailFloats()) {
        this.isRightOpen = true
        this.topDrawerSide = 'right'
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, `restoreSelectedLocalArticle failed: ${(e as Error).message}`)
    }
  }

  private async loadPdfInspector(articleId: number): Promise<void> {
    if (articleId <= 0) {
      this.selectedLocalArticleId = 0
      this.selectedLocalArticle = new LocalArticle()
      return
    }
    await this.refreshArticleSnapshot(articleId)
  }

  private editorVisible(): boolean {
    return this.detailEditorOpen && this.isRightOpen && this.rightPaneMode === 'detail'
  }

  private drawerWidth(): number {
    return LayoutMetrics.drawer(this.contentAreaWidth, true)
  }

  private rssView(): boolean {
    return this.activeTabType === 'feed' || this.activeTabType === 'subscription'
  }

  private inspectorWidth(): number {
    if (this.rssView() && this.contentAreaWidth >= 640 && (this.fold.expanded || this.contentAreaWidth < 1024)) {
      return Math.floor(this.contentAreaWidth / 2)
    }
    return this.rightWidth
  }

  private detailDrawerWidth(): number {
    if (this.activeTabType === 'feed' || this.activeTabType === 'subscription') return this.contentAreaWidth
    if (this.notesExpanded && this.rightPaneMode === 'notes') return this.fold.expanded ? this.contentAreaWidth : Math.min(960, this.contentAreaWidth)
    if (this.contentAreaWidth <= 520 && (this.activeTabType === 'library' ||
      this.activeTabType === 'collection' || this.activeTabType === 'pdf')) return this.contentAreaWidth
    return LayoutMetrics.drawer(this.contentAreaWidth, false)
  }

  private detailDrawerX(): number {
    return Math.max(0, this.contentAreaWidth - this.detailDrawerWidth())
  }

  private publishMetrics(): void {
    const next = new LayoutMetrics(this.contentAreaWidth, this.windowHeight, this.density, this.textSize,
      this.desktop, this.deviceLayout)
    if (next.deviceLayout || this.ui.deviceLayout) FoldMonitor.useLayout(next.deviceLayout, this.contentAreaWidth)
    if (next.deviceLayout !== this.ui.deviceLayout || next.desktop !== this.ui.desktop ||
      next.compactWindow !== this.ui.compactWindow || next.gutter !== this.ui.gutter ||
      next.control !== this.ui.control || next.toolbar !== this.ui.toolbar ||
      next.body !== this.ui.body || next.rowPadding !== this.ui.rowPadding) this.ui = next
  }

  private onDeviceLayoutChanged(): void {
    this.publishMetrics()
    if (!this.prefsInitialized || this.contentAreaWidth <= 0) return
    const narrow = this.deviceLayout === LayoutMetrics.phone ||
      this.contentAreaWidth < this.leftWidth + LayoutMetrics.minCenter(false)
    if (narrow !== this.isNarrowLayout) {
      this.isNarrowLayout = narrow
      this.isLeftOpen = !narrow && PreferencesUtil.getIsLeftOpen()
    }
    if (this.rssDrawer && !this.rssNeedsDrawer()) this.rssDrawer = false
  }

  // In a two-pane window temporarily yield the navigation pane to the inspector.
  // Do not persist a change to the user's desktop sidebar preference.
  private rssNeedsDrawer(): boolean {
    return this.rssView() && this.isRightOpen && (this.fold.expanded ||
      this.contentAreaWidth < 1024 || this.contentAreaWidth - this.leftWidth - this.rightWidth < 320)
  }

  private navigationFloats(): boolean {
    return this.isNarrowLayout || this.rssNeedsDrawer()
  }

  private openNavigation(): void {
    if (this.assistantOpen) {
      this.assistantOpen = false
      this.isLeftOpen = true
    } else if (this.rssNeedsDrawer()) {
      this.rssDrawer = !this.navigationVisible()
      this.isLeftOpen = this.rssDrawer
    } else if (!this.navigationVisible() && !this.isNarrowLayout && this.isRightOpen &&
      this.contentAreaWidth - this.rightWidth - this.leftWidth < LayoutMetrics.minCenter(false)) {
      this.isLeftOpen = true
      this.isRightOpen = false
    } else if (this.isLeftOpen && !this.navigationVisible()) {
      this.isRightOpen = false
    } else {
      this.isLeftOpen = !this.isLeftOpen
    }
    if (this.isLeftOpen) this.topDrawerSide = 'left'
  }

  private navigationVisible(): boolean {
    if (this.pdfFocused || this.assistantOpen) return false
    if (this.rssNeedsDrawer()) return !!this.rssDrawer && this.isLeftOpen
    if (!this.isLeftOpen || !this.isRightOpen || this.isNarrowLayout ||
      (this.activeTabType !== 'library' && this.activeTabType !== 'collection')) return this.isLeftOpen
    const center = this.contentAreaWidth - this.rightWidth
    return center < LayoutMetrics.minCenter(false) || center - this.leftWidth >= LayoutMetrics.minCenter(false)
  }

  private detailFloats(): boolean {
    if (this.deviceLayout === 1) return true
    if (this.activeTabType === 'feed' || this.activeTabType === 'subscription') return this.contentAreaWidth < 640
    return (this.notesExpanded && this.rightPaneMode === 'notes') || this.isNarrowLayout || this.contentAreaWidth -
      (this.navigationVisible() ? this.leftWidth : 0) - this.rightWidth < LayoutMetrics.minCenter(this.activeTabType === 'pdf')
  }

  private measureWorkspace(area: Area): void {
    if (typeof area.width !== 'number' || typeof area.height !== 'number' ||
      area.width <= 0 || area.height <= 0) return
    const width = Math.floor(area.width)
    const height = Math.floor(area.height)
    if (width === this.contentAreaWidth && height === this.windowHeight) return
    const previous = this.contentAreaWidth
    const wasDocked = !this.detailFloats()
    this.contentAreaWidth = width
    this.windowHeight = height
    if (this.rssDrawer && !this.rssNeedsDrawer()) this.rssDrawer = false
    const compact = this.deviceLayout === LayoutMetrics.phone || width < this.leftWidth + LayoutMetrics.minCenter(false)
    if (compact !== this.isNarrowLayout) {
      this.isNarrowLayout = compact
      this.isLeftOpen = !compact && this.prefsInitialized && PreferencesUtil.getIsLeftOpen()
    }
    // A previously docked inspector must not suddenly cover a shrinking workspace.
    if (!this.pdfFocused && (wasDocked || previous === 0) && this.detailFloats() && !this.detailEditorOpen) {
      this.isRightOpen = false
    }
    this.publishMetrics()
  }

  @Builder
  paneHandle(left: boolean) {
    Column() {
      Column().width(3).height(36).borderRadius(2).backgroundColor(this.fontSecondary)
    }
    .width(10).height('100%').justifyContent(FlexAlign.Center)
    .position({ x: (left ? this.leftWidth : this.contentAreaWidth - this.rightWidth) - 5, y: 0 })
    .zIndex(2)
    .gesture(PanGesture({ direction: PanDirection.Horizontal, distance: 3 })
      .onActionStart(() => {
        this.resizingPane = true
        this.resizeStart = left ? this.leftWidth : this.rightWidth
      })
      .onActionUpdate((event: GestureEvent) => {
        const other = left ? (this.isRightOpen && !this.detailFloats() ? this.rightWidth : 0) :
          (this.navigationVisible() ? this.leftWidth : 0)
        const max = this.contentAreaWidth - other - LayoutMetrics.minCenter(this.activeTabType === 'pdf')
        const next = LayoutMetrics.sidebar(Math.min(max, this.resizeStart + (left ? 1 : -1) * event.offsetX), left)
        if (left) this.leftWidth = next
        else this.rightWidth = next
      })
      .onActionCancel(() => {
        if (left) this.leftWidth = this.resizeStart
        else this.rightWidth = this.resizeStart
        this.resizingPane = false
      })
      .onActionEnd(() => {
        this.resizingPane = false
        PreferencesUtil.setLayoutNumber(left ? 'leftWidth' : 'rightWidth', left ? this.leftWidth : this.rightWidth)
      }))
    .parallelGesture(TapGesture({ count: 2 }).onAction(() => {
      const room = this.contentAreaWidth - LayoutMetrics.minCenter(this.activeTabType === 'pdf') -
        (left ? (this.isRightOpen && !this.detailFloats() ? this.rightWidth : 0) :
          (this.navigationVisible() ? this.leftWidth : 0))
      const value = LayoutMetrics.sidebar(Math.min(room, left ? 260 : 350), left)
      if (left) this.leftWidth = value
      else this.rightWidth = value
      PreferencesUtil.setLayoutNumber(left ? 'leftWidth' : 'rightWidth', value)
    }))
  }

  @Builder
  detailPanelContent() {
    if (!this.rssView() && (this.rightPaneMode === 'notes' || this.selectedLocalArticleId <= 0 ||
      !(this.isLibraryView || (this.activeTabType === 'pdf' && this.selectedLocalArticleId === this.activePdfArticleId)))) {
      Row({ space: 8 }) {
        Column() {
          Text($r('app.string.rpane_detail'))
            .fontSize(this.ui.caption)
            .fontColor(this.rightPaneMode !== 'notes' ? Color.White : this.fontSecondary)
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Center)
        .padding({ top: 6, bottom: 6 })
        .borderRadius(8)
        .backgroundColor(this.rightPaneMode !== 'notes' ? this.brandPrimary : this.rpaneSecondaryBg)
        .onClick(() => {
          this.notesExpanded = false
          this.rightPaneMode = 'detail'
          PreferencesUtil.setRightPaneMode('detail')
        })

        Column() {
          Text($r('app.string.rpane_notes'))
            .fontSize(this.ui.caption)
            .fontColor(this.rightPaneMode === 'notes' ? Color.White : this.fontSecondary)
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Center)
        .padding({ top: 6, bottom: 6 })
        .borderRadius(8)
        .backgroundColor(this.rightPaneMode === 'notes' ? this.brandPrimary : this.rpaneSecondaryBg)
        .onClick(() => {
          this.notesExpanded = this.contentAreaWidth >= 620
          this.rightPaneMode = 'notes'
          PreferencesUtil.setRightPaneMode('notes')
        })
      }
      .width('100%')
      .padding(8)
      .backgroundColor(this.componentBackground)
    }

    // Wrapper takes the height remaining below the toggle row; the panels
    // inside size to '100%' of it. Without this wrapper the panel's own
    // height('100%') overflows by the toggle-row height and the bottom of the
    // detail (tags/notes) is clipped off-screen.
    Column() {
      if (this.rightPaneMode === 'notes' && !this.rssView()) {
        NotesSidePanel({
          currentArticleId: this.selectedLocalArticleId,
          currentArticleTitle: this.selectedLocalArticle.title,
          expanded: this.notesExpanded,
          onExpand: (expanded: boolean) => { this.notesExpanded = expanded },
          onClose: () => { this.notesExpanded = false; this.isRightOpen = false }
        })
      } else if ((this.activeTabType === 'feed' || this.activeTabType === 'subscription') &&
        this.selectedArticleId > 0) {
        ArticleDetail({
          article: this.selectedArticle,
          onClose: () => { this.isRightOpen = false },
          aggregate: this.activeTabType === 'subscription',
          onSource: () => { this.openArticleFeed() },
          onClassification: (open: boolean) => { this.rssReadPanel = open },
          onOpenLink: (url: string, title: string): void => {
            this.openRssLink(this.selectedArticle, url, title)
          },
          onImported: (): void => {
            this.localDataVersion++
          }
        })
      } else if (((this.activeTabType as string) === 'library' || (this.activeTabType as string) === 'collection') &&
        this.selectedLocalArticleId > 0 ||
        ((this.activeTabType as string) === 'pdf' && this.activePdfArticleId > 0 &&
          this.selectedLocalArticleId === this.activePdfArticleId)) {
        LocalArticleDetail({
          onAttachVersion: (id: number): void => { this.attachPdfToArticle(id) },
          onRestoreVersion: (current: Attachment, history: Attachment): void => { this.restorePdf(current, history) },
          onDownloadVersion: (id: number, digest: string): void => { this.downloadVersion(id, digest) },
          onCollapse: () => { this.isRightOpen = false },
          onAllNotes: () => {
            this.notesExpanded = this.contentAreaWidth >= 620
            this.rightPaneMode = 'notes'
            PreferencesUtil.setRightPaneMode('notes')
          },
          article: this.selectedLocalArticle,
          onExport: (item: LiteratureItem) => {
            this.citationRequest++
            this.citationCollection = -1
            this.citationArticles = [item]
            this.showCitationDialog = true
          },
          selectedArticleId: this.selectedLocalArticleId,
          onOpenLink: (url: string, title: string): void => {
            this.openUrl(url, title, this.selectedLocalArticleId, this.selectedLocalArticle.doi)
          },
          onArticleUpdated: (articleId?: number): void => {
            this.handleLocalArticleUpdated(articleId)
          }
        })
      } else if (this.isRightOpen) {
        EmptyState({
          icon: $r('sys.symbol.lightbulb'),
          title: $r('app.string.empty_select_article_detail'),
          subtitle: $r('app.string.empty_detail_desc'),
          actionLabel: '',
          showAction: false,
          sceneType: 'select-item',
          onAction: null
        })
      }
    }
    .width('100%')
    .layoutWeight(1)
  }

  // Direct links and task overlays use the same mounted settings editor.
  // Only its leave handler can approve replacing a form with unsaved edits.
  private openSettings(section: number = -1): void {
    if (this.showSettings) {
      if (section >= 0) this.settingsNavigation?.(section)
      return
    }
    this.storageEntry = section === 1
    this.showCloudSync = section === 5
    this.showSettings = true
  }

  private closeSettings(): void {
    this.showCloudSync = false
    this.showSettings = false
    this.storageEntry = false
    this.settingsNavigation = null
  }

  @Builder
  sidebarContent() {
    CollectionTree({
      viewportWidth: this.contentAreaWidth,
      onRefreshAllFeeds: (): Promise<void> => this.refreshCurrentFeed(true),
      onFeedRefreshed: (feed: RssFeed): void => this.clearManualRssRetry(feed),
      onMarkFeedRead: (feedId: number): void => { this.requestMarkFeedRead(feedId) },
      onManageFeeds: (editId: number): void => this.manageFeeds(editId),
      onFeedRemoved: (id: number): void => {
        this.feedCount = Math.max(0, this.feedCount - 1)
        this.finishFeedChanges([id])
      },
      onExportCollectionCitations: (collectionId: number): void => {
        this.exportCollectionCitations(collectionId)
      },
      onUploadPdfToCollection: (collectionId: number): void => {
        this.uploadPdfToCollection(collectionId)
      },
      onEmptyTrash: (): void => {
        this.confirmEmptyTrash()
      },
      onOpenSettings: (): void => this.openSettings()
    })
  }

  private expireClosed(): void {
    if (this.undoCloseTimer !== -1) clearTimeout(this.undoCloseTimer)
    this.undoCloseTimer = -1
    this.closedCount = 0
    TabManager.clearClosed()
  }

  private notifyDismiss(count: number): void {
    if (count <= 0) return
    if (this.undoCloseTimer !== -1) clearTimeout(this.undoCloseTimer)
    this.closedCount = count
    this.undoCloseTimer = setTimeout(() => this.expireClosed(), 6000)
  }

  private async undoDismiss(): Promise<void> {
    if (!this.closedCount) return
    this.closedCount = 0
    const timer = this.undoCloseTimer
    if (timer !== -1) clearTimeout(timer)
    const ok = await TabManager.undoDismiss()
    if (timer !== this.undoCloseTimer) return
    this.expireClosed()
    if (!ok) this.showToast(PreferencesUtil.isAppLanguageZh() ? '文献或标签已变化，无法恢复' :
      'Documents or tabs changed. Unable to reopen.')
  }

  build() {
    Stack({ alignContent: Alignment.Bottom }) {
      if (this.tabRestored) {
        this.workspace()
      } else if (!this.playLaunchSignature) {
        if (this.dbInitError) {
          StartupFailure({ title: this.dbReady > 0 ? $r('app.string.startup_session_failed') :
            $r('app.string.startup_library_failed') })
        } else {
          Stack() {
            LoadingProgress().width(40).height(40).color($r('app.color.brand_primary'))
          }.width('100%').height('100%')
        }
      }
      if (this.closedCount > 0) {
        Row({ space: 12 }) {
          Text(PreferencesUtil.isAppLanguageZh() ? '已关闭 ' + this.closedCount + ' 篇 PDF' :
            'PDFs closed: ' + this.closedCount)
            .fontSize(this.ui.secondary).fontColor(this.fontPrimary)
          Button(PreferencesUtil.isAppLanguageZh() ? '撤销' : 'Undo')
            .height(this.ui.control).fontSize(this.ui.secondary).fontColor(this.brandPrimary)
            .backgroundColor(Color.Transparent).onClick(() => { this.undoDismiss() })
        }.padding({ left: 16, right: 4, top: 3, bottom: 3 }).borderRadius(14).margin({ bottom: 18 })
          .backgroundColor(this.componentBackground).shadow({ radius: 12, color: this.hoverOverlay })
      }
      // Restore in parallel. Do not build a default workspace and then replace it.
      if (this.playLaunchSignature) {
        LaunchSignature({ inBackground: this.rssInBackground, onDone: (): void => this.finishLaunchSignature() })
      }
    }
    .width('100%').height('100%')
    .onKeyEvent((event: KeyEvent) => this.workspaceKey(event))
    .padding({ left: this.fold.left, right: this.fold.right, top: this.fold.top, bottom: this.fold.bottom })
    .backgroundColor(this.dbInitError || !this.pageBackground ? $r('app.color.page_background') : this.pageBackground)
    .expandSafeArea([SafeAreaType.SYSTEM, SafeAreaType.CUTOUT],
      [SafeAreaEdge.TOP, SafeAreaEdge.START, SafeAreaEdge.END])
  }

  @Builder
  sidebarToggle(left: boolean) {
    Button({ type: ButtonType.Normal }) {
      SymbolGlyph((left ? this.navigationVisible() : !this.isRightOpen) ?
        $r('sys.symbol.open_sidebar') : $r('sys.symbol.close_sidebar'))
        .fontSize(18)
        .fontColor([this.brandPrimary])
    }
    .width(this.ui.control).height(this.ui.control)
    .padding(0).borderRadius(8)
    .backgroundColor((left ? this.navigationVisible() : this.isRightOpen) ? this.rowSelected : Color.Transparent)
    .hoverEffect(HoverEffect.Highlight).focusable(true)
    .bindTips(left ? $r('app.string.tip_toggle_sidebar') : $r('app.string.tip_toggle_detail'))
    .accessibilityText(left ? $r('app.string.tip_toggle_sidebar') : $r('app.string.tip_toggle_detail'))
    .accessibilitySelected(left ? this.navigationVisible() : this.isRightOpen)
    .visibility(this.pdfFocused ? Visibility.None : Visibility.Visible)
    .onClick(() => {
      if (left) {
        this.openNavigation()
      } else {
        this.assistantOpen = false
        this.isRightOpen = !this.isRightOpen
        if (this.isRightOpen) this.topDrawerSide = 'right'
      }
    })
  }

  @Builder
  workspace() {
    Stack() {
    Column() {
      Row() {
        this.sidebarToggle(true)

        WorkspaceHeader({ version: this.tabBarVersion, windowWidth: this.contentAreaWidth,
          onDismissed: (count: number) => { this.notifyDismiss(count) } })

        if (this.activeTabType === 'pdf' && (this.contentAreaWidth >= 520 || this.pdfFocused)) {
          Button(this.pdfFocused ? $r('app.string.reader_adapt_exit_focus') : $r('app.string.reader_adapt_focus'))
            .height(this.ui.control).width(this.pdfFocused ? 86 : 60).padding({ left: 4, right: 4 })
            .fontSize(this.ui.secondary).fontColor(this.brandPrimary)
            .labelStyle({ maxLines: 2, minFontSize: 11, maxFontSize: this.ui.secondary })
            .backgroundColor(this.hoverOverlay).borderRadius(8).margin({ left: 4, right: 4 })
            .onClick(() => { this.pdfFocused = !this.pdfFocused })
        }

        this.sidebarToggle(false)
      }
      .width('100%')
      .height(this.activeTabType === 'pdf' && this.ui.desktop ? Math.max(44, this.ui.control + 4) : this.ui.toolbar)
      .enabled(!this.editorVisible())
      .padding({ left: 8, right: 8 })
      .alignItems(VerticalAlign.Center)
      .backgroundColor(this.pageBackground)
      .shadow({ radius: 2, color: this.hoverOverlay, offsetY: 1 })

      if (this.showPermissionBanner) {
        this.PermissionLostBanner()
      }

      Row() {
        // Keep the same panel mounted when folding or resizing so form drafts survive.
        Row().width(this.navigationVisible() && !this.navigationFloats() ? this.leftWidth : 0)
          .animation({ duration: this.resizingPane ? 0 : SIDEBAR_ANIM_DURATION, curve: SIDEBAR_ANIM_CURVE })
        if (this.navigationFloats() && this.navigationVisible()) {
          Column().width('100%').height('100%').position({ x: 0, y: 0 })
            .backgroundColor('rgba(0,0,0,0.32)')
            .zIndex(this.topDrawerSide === 'left' ? 92 : 90)
            .transition(TransitionEffect.OPACITY.animation({ duration: 220, curve: Curve.EaseOut }))
            .onClick(() => { this.isLeftOpen = false })
        }
        Column() {
          this.sidebarContent()
        }
        .enabled(!this.editorVisible())
        .width(this.navigationFloats() ? this.drawerWidth() : this.leftWidth)
        .height('100%').clip(true).alignItems(HorizontalAlign.Start)
        .backgroundColor(this.sidebarBackground)
        .position({ x: 0, y: 0 })
        .visibility(this.navigationVisible() ? Visibility.Visible : Visibility.Hidden)
        .translate({ x: this.navigationVisible() ? 0 : '-100%' })
        .shadow({ radius: this.navigationFloats() && this.navigationVisible() ? 24 : 0, color: this.shadowColor, offsetY: 4 })
        .zIndex(this.navigationFloats() ? (this.topDrawerSide === 'left' ? 93 : 91) : 1)
        .animation({ duration: this.resizingPane ? 0 : SIDEBAR_ANIM_DURATION, curve: SIDEBAR_ANIM_CURVE })

        Stack() {
          Column() {
          if (this.activeTabType === 'feed') {
            ArticleTable({
              articles: $articles,
              firstVisible: this.rssAnchor,
              onPosition: (first: number) => {
                this.rssAnchor = first
                this.rssOffsets.set(this.activeTabId + ':' + this.rssFilter, first)
              },
              selectedArticleId: this.selectedArticleId,
              readingArticleId: this.readingArticleId,
              onMarkFeedRead: (feedId: number): void => { this.requestMarkFeedRead(feedId) },
              onManageFeeds: (): void => this.manageFeeds(),
              isRefreshing: this.isRefreshing,
              isLoading: this.isLoadingArticles,
              hasMore: this.rssHasMore,
              isLoadingMore: this.rssLoadingMore,
              errorMessage: this.loadErrorMessage,
              feedTitle: this.selectedFeedTitle,
              onArticleClick: (id: number): void => {
                this.handleArticleClick(id)
              },
              onArticleDoubleClick: (id: number): void => {
                this.handleArticleDoubleClick(id)
              },
              onRetry: (): void => { this.refreshCurrentFeed() },
              onViewArticleOnline: (id: number): void => {
                this.viewArticleOnline(id)
              },
              onLoadMore: (): void => {
                this.loadMoreRssArticles()
              }
            })
          } else if (this.activeTabType === 'library' || this.activeTabType === 'collection') {
            LocalArticleTable({
              articles: $localArticles,
              selectedArticleId: this.selectedLocalArticleId,
              feedTitle: this.localFeedTitle,
              hasCustomTitle: true,
              isTrashView: this.activeTabId === 'col_trash',
              hasMore: this.localHasMore,
              isLoadingMore: this.localLoadingMore,
              onLoadMore: (): void => {
                this.loadMoreLocalArticles()
              },
              onArticleClick: (id: number): void => {
                if (this.activeTabId === 'col_trash') this.handleTrashArticleClick(id)
                else this.handleLocalArticleClick(id)
              },
              onArticleDoubleClick: (id: number): void => {
                this.handleLocalArticleDoubleClick(id)
              },
              onMarkArticleReadStatus: (id: number, status: ReadStatus): void => {
                this.markLocalArticleReadStatus(id, status)
              },
              onDeleteArticle: (id: number): void => {
                this.deleteLocalArticle(id)
              },
              onRestoreArticle: (id: number): void => {
                this.restoreTrashArticle(id)
              },
              onPermanentlyDeleteArticle: (id: number): void => {
                this.confirmPermanentDeleteTrashArticle(id)
              },
              onEmptyTrash: (): void => {
                this.confirmEmptyTrash()
              },
              onViewArticleOnline: (id: number): void => {
                this.viewLocalArticleOnline(id)
              },
              onEditArticle: (id: number): void => {
                this.editLocalArticle(id)
              },
              recentlyRead: this.activeTabId === 'col_reading',
              initialYearOrder: this.localYearOrder,
              onGlobalSearch: (): void => { this.ftsSearchController.open() },
              databaseTitleOrder: this.activeTabId !== 'col_recent' && this.activeTabId !== 'col_reading',
              onOrderChange: (order: number): void => {
                const nodeId = this.activeTabId === 'library' ? 'root_library' : this.activeTabId
                PreferencesUtil.setLayoutNumber('libraryOrder.' + nodeId, order)
                this.localYearOrder = order
                this.cancelLocalSearch()
                this.loadLocalArticles()
              },
              onOpenContainingFolder: (id: number): void => {
                this.openContainingFolder(id)
              },
              onBatchFillAuthors: (): void => {
                this.batchFillMissingAuthors()
              },
              onExportArticlesCitation: (articleIds: Array<number>): void => {
                this.exportArticlesCitation(articleIds)
              },
              onUploadPdfToCollection: (collectionId: number): void => {
                this.uploadPdfToCollection(collectionId)
              },
              onAttachPdfToArticle: (articleId: number): void => {
                this.attachPdfToArticle(articleId)
              },
              onAiSummary: (id: number): void => {
                this.runAiSummaryForArticle(id)
              },
              currentCollectionId: this.getCurrentCollectionId(),
              focusSearchTrigger: this.searchFocusTrigger,
              searchQuery: this.localSearchQuery,
              onSearchChange: (value: string): void => {
                this.onLocalSearchChange(value)
              }
            })
          } else if (this.activeTabType === 'subscription') {
            if (this.feedCount === 0) {
              Column() {
                Row() {
                  Text($r('app.string.nav_all_subscriptions')).fontSize(this.ui.title).fontColor(this.fontPrimary)
                    .fontWeight(FontWeight.Bold).layoutWeight(1).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
                  FeedManagementLink({ open: (): void => this.manageFeeds() })
                }.height(this.ui.toolbar).width('100%').padding({ left: this.ui.gutter, right: this.ui.gutter })
                Column() {
                  EmptyState({
                    icon: $r('sys.symbol.paperplane'),
                    title: $r('app.string.empty_no_subs_welcome'),
                    subtitle: $r('app.string.empty_no_subs_desc'),
                    actionLabel: $r('app.string.empty_subs_action'),
                    showAction: true,
                    sceneType: 'empty',
                    animateIcon: true,
                    onAction: (): void => {
                      AppStorage.setOrCreate('openAddFeedDialog', Date.now())
                    }
                  })
                }.layoutWeight(1).width('100%')
              }.width('100%').height('100%')
            } else {
              // Aggregate view (Zotero's "Feeds" row): every subscription's
              // articles in one globally time-ordered list. Reuses the exact
              // ArticleTable wiring of the single-feed branch — only the
              // data source differs (see loadAggregateFeedData).
              ArticleTable({
                articles: $articles,
                firstVisible: this.rssAnchor,
                onPosition: (first: number) => {
                  this.rssAnchor = first
                  this.rssOffsets.set(this.activeTabId + ':' + this.rssFilter, first)
                },
                selectedArticleId: this.selectedArticleId,
                readingArticleId: this.readingArticleId,
                onMarkFeedRead: (feedId: number): void => { this.requestMarkFeedRead(feedId) },
                onManageFeeds: (): void => this.manageFeeds(),
                isRefreshing: this.isRefreshing,
                isLoading: this.isLoadingArticles,
                hasMore: this.rssHasMore,
                isLoadingMore: this.rssLoadingMore,
                errorMessage: this.loadErrorMessage,
                feedTitle: this.selectedFeedTitle,
                onArticleClick: (id: number): void => {
                  this.handleArticleClick(id)
                },
                onArticleDoubleClick: (id: number): void => {
                  this.handleArticleDoubleClick(id)
                },
                onRetry: (): void => { this.refreshCurrentFeed() },
                onViewArticleOnline: (id: number): void => {
                  this.viewArticleOnline(id)
                },
                onLoadMore: (): void => {
                  this.loadMoreRssArticles()
                }
              })
            }
          } else if (this.activeTabType === 'websites') {
            BrowserView({
              fetchPdfTrigger: this.fetchPdfTrigger,
              onImportClicked: (request: BrowserImportRequest): Promise<number> => {
                return this.handleWebsiteImport(request)
              },
              onActiveTabUrlChanged: (url: string): void => {
                this.browserCurrentUrl = url
              },
              onPdfFetchComplete: (filePath: string, hexId: string, articleId: number,
                request: BrowserImportRequest | null): void => {
                this.handlePdfFetchComplete(filePath, hexId, articleId, request).catch((e: Error): void => {
                  this.handlePdfFetchError(e.message)
                })
              },
              onPdfFetchError: (message: string): void => {
                this.handlePdfFetchError(message)
              }
            })
              .width('100%')
              .height('100%')
          } else {
            if (this.isFirstLaunch) {
               EmptyState({
                icon: $r('sys.symbol.star'),
                title: $r('app.string.empty_welcome_short'),
                subtitle: $r('app.string.empty_welcome_subtitle_warm'),
                actionLabel: $r('app.string.empty_start_journey'),
                showAction: true,
                sceneType: 'welcome',
                animateIcon: true,
                onAction: (): void => {
                  AppStorage.setOrCreate('openAddFeedDialog', Date.now())
                }
              })
            } else {
               EmptyState({
                icon: $r('sys.symbol.folder'),
                title: $r('app.string.empty_library_welcome'),
                subtitle: $r('app.string.empty_library_desc'),
                actionLabel: $r('app.string.tip_add_collection'),
                showAction: true,
                sceneType: 'empty',
                animateIcon: true,
                onAction: (): void => {
                  AppStorage.setOrCreate('openAddCollection', Date.now())
                }
              })
            }
          }

          ForEach(this.mountedPdfTabs, (tab: WorkspaceTab) => {
            PdfReaderView({
              articleId: tab.articleId,
              inspectorTitle: this.selectedLocalArticleId === tab.articleId ? this.selectedLocalArticle.title : '',
              isActive: this.activeTabType === 'pdf' && this.activePdfArticleId === tab.articleId,
              showBackButton: false,
              focusMode: this.pdfFocused,
              onFocusMode: (enabled: boolean): void => {
                if (this.activeTabType === 'pdf' && tab.articleId === this.activePdfArticleId &&
                  (!enabled || !this.editorVisible())) {
                  this.pdfFocused = enabled
                }
              },
              pageSource: this.aiPageSource,
              onRestoreVersion: (current: Attachment, history: Attachment): void => {
                this.changeReaderVersion(tab.articleId, current, history)
              },
              onDownloadVersion: (id: number, digest: string): void => {
                this.changeReaderVersion(id, null, null, digest)
              },
              pageRequest: this.activePdfArticleId === tab.articleId && this.aiStreamArticleId === tab.articleId ?
                this.aiPageRequest : 0,
              assistantEnabled: this.aiEnabled,
              onAssistant: () => {
                if (this.assistantOpen) this.assistantOpen = false
                else this.runAiSummaryForArticle(tab.articleId)
              },
              searchFocusTrigger: this.pdfSearchFocusTrigger,
              readerInsetLeft: this.navigationVisible() && !this.isNarrowLayout ? this.leftWidth : 0,
              workspaceWidth: this.contentAreaWidth,
              onBack: (): void => {
                TabManager.switchToContext()
              }
            })
              .width('100%')
              .height('100%')
              .position({ x: 0, y: 0 })
              .visibility(this.activeTabType === 'pdf' && this.activePdfArticleId === tab.articleId ?
                Visibility.Visible : Visibility.Hidden)
          }, (tab: WorkspaceTab) => 'reader_' + tab.id)
        }
        .width('100%')
        .height('100%')
        .backgroundColor(this.componentBackground)

        DeleteParticleAnimation({
          isActive: this.articleDeleteAnimActive,
          positionX: this.articleDeleteAnimX,
          positionY: this.articleDeleteAnimY,
          animationKey: this.articleDeleteAnimKey,
          onAnimationEnd: (): void => {
            this.articleDeleteAnimActive = false
            this.articleDeleteAnimKey++
          }
        })

        if (this.isDragOver) {
          Column() {
            Column() {
              SymbolGlyph($r('sys.symbol.square_and_arrow_down'))
                .fontSize(32)
                .fontColor([$r('sys.color.confirm')])
                .margin({ bottom: 8 })
              Text($r('app.string.drag_drop_hint'))
                .fontSize(14)
                .fontColor($r('sys.color.confirm'))
                .fontWeight(FontWeight.Medium)
            }
            .justifyContent(FlexAlign.Center)
            .alignItems(HorizontalAlign.Center)
          }
          .width('100%')
          .height('100%')
          .position({ x: 0, y: 0 })
          .backgroundColor($r('app.color.drag_drop_overlay'))
          .border({
            width: 2,
            color: this.brandPrimary,
            radius: 12,
            style: BorderStyle.Dashed
          })
          .margin(8)
          .justifyContent(FlexAlign.Center)
          .alignItems(HorizontalAlign.Center)
          .zIndex(999)
        }

        }
        .layoutWeight(1)
        .height('100%')
        .enabled(!this.editorVisible())
        .id('article_list_container')
        .allowDrop([uniformTypeDescriptor.UniformDataType.FILE, uniformTypeDescriptor.UniformDataType.PLAIN_TEXT])
        .onDragEnter(() => {
          this.isDragOver = true
        })
        .onDragLeave(() => {
          this.isDragOver = false
        })
        .onDrop((event: DragEvent) => {
          this.isDragOver = false
          this.handlePdfDrop(event)
        })

        // Keep the same panel mounted when folding or resizing so form drafts survive.
        if (this.assistantOpen) {
          Row().width(!this.pdfFocused && this.contentAreaWidth >= 700 ? this.assistantWidth() : 0)
          Column() {
            ForEach([this.aiStreamArticleId], (id: number) => {
              AiAssistantPanel({
                articleId: id, articleTitle: this.aiStreamTitle, articleAbstract: this.aiStreamAbstract,
                expectedSource: this.aiStreamSourceId,
                onFinished: () => { this.localDataVersion++ },
                onPage: (articleId: number, page: number, source?: string) => { this.jumpToSource(articleId, page, source) },
                onClose: () => { this.assistantOpen = false }
              })
            }, (id: number) => id.toString())
          }.width(this.assistantWidth()).height('100%').clip(true).backgroundColor(this.componentBackground)
          .visibility(this.pdfFocused ? Visibility.Hidden : Visibility.Visible)
          .position({ x: this.contentAreaWidth - this.assistantWidth(), y: 0 }).zIndex(94)
        }

        Row().width(!this.pdfFocused && this.isRightOpen && !this.detailFloats() ? this.inspectorWidth() : 0)
          .animation({ duration: this.resizingPane ? 0 : SIDEBAR_ANIM_DURATION, curve: SIDEBAR_ANIM_CURVE })
        if (!this.pdfFocused && this.detailFloats() && this.isRightOpen) {
          Column().width('100%').height('100%').position({ x: 0, y: 0 })
            .backgroundColor('rgba(0,0,0,0.32)')
            .zIndex(this.topDrawerSide === 'right' ? 92 : 90)
            .transition(TransitionEffect.OPACITY.animation({ duration: 220, curve: Curve.EaseOut }))
            .onClick(() => {
              if (this.editorVisible()) this.requestUi('detailBackRequest')
              else this.isRightOpen = false
            })
        }
        Column() {
          this.detailPanelContent()
        }
        .width(this.detailFloats() ? this.detailDrawerWidth() : this.inspectorWidth())
        .height('100%').clip(true).alignItems(HorizontalAlign.Start)
        .backgroundColor(this.sidebarBackground)
        .position({ x: this.detailFloats() ? this.detailDrawerX() : this.contentAreaWidth - this.inspectorWidth(), y: 0 })
        .visibility(!this.pdfFocused && this.isRightOpen ? Visibility.Visible : Visibility.Hidden)
        .translate({ x: !this.pdfFocused && this.isRightOpen ? 0 : '100%' })
        .shadow({ radius: !this.pdfFocused && this.detailFloats() && this.isRightOpen ? 24 : 0, color: this.shadowColor, offsetY: 4 })
        .zIndex(this.detailFloats() ? (this.topDrawerSide === 'right' ? 93 : 91) : 1)
        .animation({ duration: this.resizingPane ? 0 : SIDEBAR_ANIM_DURATION, curve: SIDEBAR_ANIM_CURVE })
        if (this.contentAreaWidth >= 840 && !this.navigationFloats() && this.navigationVisible()) {
          this.paneHandle(true)
        }
        if (!this.pdfFocused && this.contentAreaWidth >= 840 && !this.detailFloats() && this.isRightOpen &&
          !(this.rssView() && (this.fold.expanded || this.contentAreaWidth < 1024))) {
          this.paneHandle(false)
        }
      }
      .width('100%')
      .layoutWeight(1)
      .focusable(true)
      .keyboardShortcut('f', [ModifierKey.CTRL], () => {
        if (this.modalOpen()) return
        if (this.activeTabType === 'pdf') {
          this.pdfSearchFocusTrigger = Date.now()
        } else {
          this.ftsSearchController.open()
        }
      })
    }
    .width('100%')
    .height('100%')

    if (this.showCitationDialog || this.showBibRules) {
      Stack({ alignContent: this.contentAreaWidth < 600 ? Alignment.Bottom : Alignment.Center }) {
        Column().width('100%').height('100%').backgroundColor($r('app.color.hover_overlay'))
          .expandSafeArea([SafeAreaType.SYSTEM, SafeAreaType.CUTOUT],
            [SafeAreaEdge.TOP, SafeAreaEdge.START, SafeAreaEdge.END])
          .onClick(() => { this.dismissCitation() })
        Column() {
          if (this.showBibRules) {
            BibKeyRules({ folded: this.fold.expanded, onClose: () => { this.showBibRules = false } })
          } else {
            CitationExportDialog({
              folded: this.fold.expanded, articles: this.citationArticles, collection: this.citationCollection,
              prepare: (items: LiteratureItem[], collection: number): Promise<LiteratureItem[]> =>
                MetadataDraft.prepareExport(items, collection, (key: number) => this.handleLocalArticleUpdated(key)),
              onKeySaved: (id: number) => { this.handleLocalArticleUpdated(id) },
              onClose: () => { this.dismissCitation() }
            })
          }
        }
        .width(LayoutMetrics.dialogWidth(this.contentAreaWidth))
        .height(LayoutMetrics.dialogHeight(this.contentAreaWidth, this.windowHeight))
        .focusable(true)
        .keyboardShortcut(FunctionKey.ESC, [], () => this.dismissCitation())
        .backgroundColor(this.componentBackground)
        .borderRadius(18).clip(true)
        .shadow({ radius: 20, color: this.shadowColor, offsetY: 4 })
      }
      .width('100%').height('100%').zIndex(200)
    }

    // Global welcome dialog overlay (first-launch storage setup)
    if (this.showInitialStorage) {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor($r('app.color.hover_overlay'))
        .expandSafeArea([SafeAreaType.SYSTEM, SafeAreaType.CUTOUT],
          [SafeAreaEdge.TOP, SafeAreaEdge.START, SafeAreaEdge.END])

      Column() {
        WelcomeStorageDialog({
          onConfigured: (): void => {
            this.completeInitialStorageSetup()
            this.showInitialStorage = false
            this.scheduleVisibleWork()
          },
          onSkip: (): void => {
            // "Later" is a one-time choice too — the user can change the
            // storage mode in Settings, so don't re-prompt on every launch.
            this.completeInitialStorageSetup()
            this.showInitialStorage = false
            this.scheduleVisibleWork()
          }
        })
      }
      .width(this.ui.compactWindow ? '94%' : '86%')
      .height(Math.min(620, this.windowHeight * (this.windowHeight < 600 ? 0.94 : 0.80)))
      .constraintSize({ maxWidth: 480, maxHeight: this.windowHeight < 600 ? '94%' : '80%' })
      .backgroundColor(this.componentBackground)
      .borderRadius(16)
      .shadow({ radius: 20, color: this.shadowColor, offsetY: 4 })
      .clip(true)
    }

    // Settings dialog overlay
    if (this.showSettings) {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor($r('app.color.hover_overlay'))
        .expandSafeArea([SafeAreaType.SYSTEM, SafeAreaType.CUTOUT],
          [SafeAreaEdge.TOP, SafeAreaEdge.START, SafeAreaEdge.END])
        .onClick(() => {
          this.requestUi('settingsBackRequest')
        })

      Column() {
        StorageSettingsDialog({
          openStorage: this.storageEntry,
          openCloud: this.showCloudSync,
          registerNavigation: (action: ((destination: number | null) => void) | null): void => {
            this.settingsNavigation = action
          },
          onSectionChange: (section: number): void => {
            this.showCloudSync = section === 5
            this.storageEntry = section === 1
          },
          onRestored: () => { this.localDataVersion++ },
          windowWidth: this.contentAreaWidth, windowHeight: this.windowHeight,
          onBibRules: () => {
            this.citationRequest++
            this.showBibRules = true
          },
          currentColorMode: this.currentColorMode,
          onThemeModeChange: (mode: number): void => {
            this.handleThemeModeChange(mode)
          },
          onRequestClose: (): void => this.closeSettings()
        })
      }
      .width(this.fold.expanded ? '100%' : this.ui.compactWindow ? '96%' : LayoutMetrics.dialogWidth(this.contentAreaWidth))
      .constraintSize({ maxWidth: 960 })
      .height(Math.min(760, this.windowHeight * (this.windowHeight < 600 ? 0.96 : 0.92)))
      .backgroundColor($r('app.color.settings_card_bg'))
      .borderRadius(16)
      .shadow({ radius: 20, color: $r('app.color.shadow_color'), offsetY: 4 })
      .clip(true)
    }

    TransferTaskOverlay({ windowWidth: this.contentAreaWidth, settingsOpen: this.showSettings,
      onMinimize: () => { this.settingsNavigation?.(null) } })
    CloudSyncOverlay({
      windowWidth: this.contentAreaWidth,
      windowHeight: this.windowHeight,
      settingsOpen: this.showSettings,
      onMinimize: () => { this.settingsNavigation?.(null) },
      onSettings: () => this.openSettings(5)
    })
    }
    .width('100%')
    .height('100%')
    .enabled(!this.playLaunchSignature)
    .accessibilityLevel(this.playLaunchSignature ? 'no-hide-descendants' : 'auto')
    .onAppear((): void => {
      this.workspaceMounted = true
      this.scheduleVisibleWork()
    })
    .onAreaChange((_old: Area, area: Area) => this.measureWorkspace(area))
  }

  private showToast(message: ResourceStr): void {
    try {
      this.getUIContext().getPromptAction().showToast({ message: message })
    } catch (_e) {
    }
  }

  /**
   * Entry gate for folder batch import. Devices that support FolderSelection
   * (PC / 2in1) go straight to the folder picker; phone and tablet cannot
   * return a folder URI, so first explain the "pick any file inside the folder
   * to locate it" flow (with a direct multi-select PDF fallback).
   */
  /**
   * Right-click "AI Summary": runs the LLM summary for the article and
   * appends it to the article's single note document (with AI source line).
   */
  /** Summarize one article and write the result into its single note doc. */
  /** Generate and archive the summary for one article.
   * Returns a short usage string (e.g. "3.2k tokens") for the queue row. */
  private async aiSummarizeOne(articleId: number,
    onPhase: (phase: string) => void = (_phase: string) => {}): Promise<string> {
    const item: LiteratureItem | null = await DBHelper.queryLiteratureItemById(articleId)
    if (item === null) {
      throw new Error('文献不存在: ' + articleId.toString())
    }
    const sourceId = await DBHelper.aiSourceId(articleId)
    let meta: string = item.summary.length > 0 ? '摘要：' + item.summary : ''
    const fullText: string = this.pdfFullText(articleId)
    if (fullText.length > 200) {
      meta = '文献全文（可能被截断）：\n' + fullText + '\n' + meta
    } else {
      // Strict mode (reference behavior): without an analyzable full text the
      // abstract alone is too thin for a faithful summary — refuse instead of
      // producing a plausible-but-ungrounded note.
      throw new Error('无可分析内容：尚未提取 PDF 全文（在应用内打开一次该 PDF 即可提取）')
    }
    hilog.info(DOMAIN, TAG, `summarize input: article=${articleId} title=${item.title.substring(0, 30)} ` +
      `fullTextLen=${fullText.length} head=${fullText.substring(0, 40).replace(new RegExp('\\s+', 'g'), ' ')}`)
    let promptTokens: number = 0
    let completionTokens: number = 0
    const onUsage = (u: LlmUsage): void => {
      promptTokens += u.promptTokens
      completionTokens += u.completionTokens
    }
    // Conversation modes: single-shot | multi-round concat | multi-round + fold
    const mode: string = PreferencesUtil.getAiSummaryMode()
    let answer: string = ''
    if (mode === 'multiConcat' || mode === 'multiSum') {
      const rounds: Array<RoundPrompt> = LlmService.getRoundPrompts()
      const parts: Array<string> = []
      for (let r: number = 0; r < rounds.length; r++) {
        onPhase(`第 ${r + 1}/${rounds.length} 轮 · ${rounds[r].title}`)
        const part: string = await LlmService.chat(
          LlmService.buildRoundMessages(item.title, meta, rounds[r]), 2048,
          { taskKind: 'summary', onUsage: onUsage })
        parts.push('## ' + rounds[r].title + '\n\n' + part)
      }
      answer = parts.join('\n\n')
      if (mode === 'multiSum') {
        onPhase('合并各轮内容生成整体总结…')
        const folded: string = await LlmService.chat(
          LlmService.buildRoundFoldMessages(answer), 2048,
          { taskKind: 'summary', onUsage: onUsage })
        if (folded.length > 100) {
          answer = answer + '\n\n## 整体总结\n\n' + folded
        }
      }
    } else {
      onPhase('正在生成总结…')
      answer = await LlmService.chat(
        LlmService.buildSummaryMessages(item.title, meta), 2048,
        { taskKind: 'summary', onUsage: onUsage })
    }
    // Two-pass quality loop: when full text is available, run a reviewer pass
    // that checks the draft against the paper and fixes errors/omissions.
    if (meta.indexOf('文献全文') >= 0) {
      try {
        onPhase('对照原文审校中…')
        const reviewMessages: Array<LlmMessage> = []
        reviewMessages.push({
          role: 'system',
          content: '你是严格的学术审稿人。对照原文逐条核对这份笔记：纠正与原文不符的表述，' +
            '补足缺失的关键信息（方法细节、实验数值、小节号），删除笔记中原文没有依据的内容。' +
            '保持原 Markdown 结构与 $...$ 公式格式，直接输出修改后的完整笔记，不要附加说明。'
        })
        reviewMessages.push({ role: 'user', content: '原文献：\n' + meta })
        reviewMessages.push({ role: 'user', content: '待核对笔记：\n' + answer })
        const refined: string = await LlmService.chat(reviewMessages, 2048,
          { taskKind: 'summary', onUsage: onUsage })
        if (refined.length > 100) {
          answer = refined
        }
      } catch (_reviewError) {
        // Review pass is best-effort; keep the draft on failure
      }
    }
    onPhase('写入笔记…')
    // Record the batch result as a persisted chat session so the AI history
    // view (and the dialog's restore flow) can surface it later.
    try {
      const chatId: number = await DBHelper.insertAiChat(articleId, item.title,
        PreferencesUtil.getAiModel(), sourceId)
      await DBHelper.appendAiMessage(chatId, 'assistant', 'summary', answer,
        promptTokens, completionTokens)
    } catch (_historyError) {
    }
    if (sourceId !== await DBHelper.aiSourceId(articleId)) {
      throw new Error('生成期间 PDF 版本已变化，未覆盖当前笔记')
    }
    // Replace only a complete, unedited generated summary. Never fold
    // unrelated user notes or follow-ups into a background summary.
    const rows: Note[] = await DBHelper.queryNotesByArticleId(articleId)
    const content = LlmService.noteBlock('## AI 总结', answer, sourceId)
    const prefix = '<!--AI-META:{"sourceId":' + JSON.stringify(sourceId) + ','
    const previous = rows.find((row: Note) => row.type === 'item' && row.content.startsWith(prefix) &&
      row.content.indexOf('<!--AI-META:', 1) < 0 &&
      row.content.includes('## AI 总结') && !LlmService.stripAiSummaries(row.content).trim())
    if (previous) {
      const summary = previous.clone()
      summary.content = content
      await DBHelper.updateNote(summary, [], previous.content, sourceId)
    } else if (await DBHelper.insertNote(articleId, content, 0, 0, 'item', true, sourceId) <= 0) {
      throw new Error('Failed to save summary')
    }
    PreferencesUtil.addAiActivity('summary', item.title, true)
    const totalTokens: number = promptTokens + completionTokens
    return totalTokens > 0 ? `${totalTokens.toString()} tokens` : ''
  }

  /** Patch one queued task and refresh the @State array for re-render. */
  private updateAiTask(articleId: number, status: string, phase: string, error: string): void {
    const arr: Array<AiTaskRec> = this.aiTasks.slice(0)
    for (let i: number = 0; i < arr.length; i++) {
      if (arr[i].articleId === articleId) {
        arr[i].status = status
        arr[i].phase = phase
        arr[i].error = error
      }
    }
    this.aiTasks = arr
  }

  /** Cached PDF full text (file-backed; falls back to the legacy preference key). */
  private pdfFullText(articleId: number): string {
    const ctx: common.UIAbilityContext | undefined =
      AppStorage.get<common.UIAbilityContext>('abilityContext')
    if (ctx === undefined) return ''
    return PdfTextCache.readSync(ctx, articleId)
  }

  /** Retry one failed queue task from the task-queue dialog. */
  private async retryAiTask(task: AiTaskRec): Promise<void> {
    if (this.aiSummaryRunning) {
      this.showToast($r('app.string.ai_summarizing'))
      this.aiTaskQueueController.open()
      return
    }
    this.aiSummaryRunning = true
    this.updateAiTask(task.articleId, 'running', '', '')
    try {
      const usage: string = await this.aiSummarizeOne(task.articleId, (phase: string): void => {
        this.updateAiTask(task.articleId, 'running', phase, '')
      })
      this.updateAiTask(task.articleId, 'done', usage, '')
      this.localDataVersion++
    } catch (e) {
      this.updateAiTask(task.articleId, 'failed', '', (e as Error).message)
      PreferencesUtil.addAiActivity('summary', task.title, false)
    }
    this.aiSummaryRunning = false
  }

  private assistantWidth(): number {
    if (this.contentAreaWidth < 700) return this.contentAreaWidth
    if (this.fold.expanded) return Math.floor(this.contentAreaWidth / 2)
    return Math.min(480, Math.max(324, Math.round(this.contentAreaWidth * 0.41)))
  }

  private async jumpToSource(id: number, page: number, source?: string): Promise<void> {
    if (!this.aiEnabled || id !== this.aiStreamArticleId || !Number.isInteger(page) || page < 1) return
    const token = ++this.aiJumpToken
    const expected = source || this.aiStreamSourceId
    try {
      if (!expected || await DBHelper.aiSourceId(id) !== expected) throw new Error('Source changed')
      if (token !== this.aiJumpToken || id !== this.aiStreamArticleId) return
      if (this.activeTabType !== 'pdf' || this.activePdfArticleId !== id) await this.handleLocalArticleDoubleClick(id)
      if (await DBHelper.aiSourceId(id) !== expected) throw new Error('Source changed')
      if (token !== this.aiJumpToken || this.aiStreamArticleId !== id ||
        this.activePdfArticleId !== id || this.activeTabType !== 'pdf') return
      this.aiPageSource = expected
      this.aiPageRequest = this.aiPageRequest === page ? -page : page
      if (this.contentAreaWidth < 700) this.assistantOpen = false
    } catch (_) {
      if (token === this.aiJumpToken) this.showToast(PreferencesUtil.isAppLanguageZh() ?
        '原文版本已变化或不可用，请核对 PDF 版本' : 'Source changed or unavailable. Check the PDF version.')
    }
  }

  private aiAvailabilityChanged(): void {
    if (this.aiEnabled) return
    this.assistantOpen = false
    this.aiJumpToken++
    this.aiPageSource = ''
    this.aiPageRequest = 0
    this.aiStreamController.close()
  }

  private async runAiSummaryForArticle(articleId: number): Promise<void> {
    if (!this.aiEnabled) return
    const sourceTab = this.activeTabId
    const sourceIntent = this.openingPaper
    if (this.aiSummaryRunning) {
      this.showToast($r('app.string.ai_summarizing'))
      return
    }
    if (!LlmService.isConfigured()) {
      this.showToast($r('app.string.ai_need_config'))
      return
    }
    this.aiSummaryRunning = true
    this.showToast($r('app.string.ai_summarizing'))
    try {
      const item: LiteratureItem | null = await DBHelper.queryLiteratureItemById(articleId)
      if (item === null) {
        this.showToast($r('app.string.empty_no_literature'))
        this.aiSummaryRunning = false
        return
      }
      if (!this.aiEnabled || sourceTab !== this.activeTabId || sourceIntent !== this.openingPaper) {
        this.aiSummaryRunning = false
        return
      }
      const source = await DBHelper.aiSourceId(articleId)
      const live = await DBHelper.queryActiveLiteratureItemById(articleId)
      if (!live || !this.aiEnabled || sourceTab !== this.activeTabId || sourceIntent !== this.openingPaper) {
        this.aiSummaryRunning = false
        return
      }
      this.aiJumpToken++
      this.aiStreamSourceId = source
      this.aiPageSource = ''
      this.aiPageRequest = 0
      this.aiStreamArticleId = articleId
      this.aiStreamTitle = live.title
      this.aiStreamAbstract = live.summary
      this.aiSummaryRunning = false
      if (this.contentAreaWidth >= 700 && this.activeTabType === 'pdf' && this.activePdfArticleId === articleId) {
        this.assistantOpen = true
        this.isRightOpen = false
      } else {
        this.aiStreamController.open()
      }
    } catch (e) {
      hilog.error(DOMAIN, TAG, `runAiSummaryForArticle failed: ${(e as Error).message}`)
      this.showToast((e as Error).message)
    }
    this.aiSummaryRunning = false
  }

  private async changeReaderVersion(id: number, current: Attachment | null, history: Attachment | null,
    digest: string = ''): Promise<void> {
    if (this.versionReturnPending || this.manualPdfImportRunning || this.activeTabType !== 'pdf' ||
      this.activePdfArticleId !== id || (current && current.itemId !== id) || (history && history.itemId !== id)) return
    const readerId = this.activeTabId
    this.versionReturnPending = true
    TabManager.switchToContext()
    const contextId = this.activeTabId
    const intent = this.openingPaper
    try {
      // Let the reader unmount and register its final queued writes before validation.
      await new Promise<void>((resolve: () => void) => {
        this.getUIContext().postFrameCallback(new AfterReaderClose(resolve))
      })
      if (this.activeTabId !== contextId || this.openingPaper !== intent || !TabManager.isTabOpen(readerId)) return
      if (current && history) await this.restorePdf(current, history, intent)
      else if (digest) await this.downloadVersion(id, digest, intent)
    } catch (_) {
      this.showToast(PreferencesUtil.isAppLanguageZh() ? '切换版本失败，请重试' : 'Unable to switch versions. Retry.')
    } finally {
      this.versionReturnPending = false
      if (this.activeTabId === contextId && this.openingPaper === intent && TabManager.isTabOpen(readerId)) {
        TabManager.switchTab(readerId)
      }
    }
  }

  private async checkPdfVersionReady(id: number): Promise<boolean> {
    if (!await readerReadyForReplacement(id) || (this.activeTabType === 'pdf' && this.activePdfArticleId === id)) {
      this.showToast(PreferencesUtil.isAppLanguageZh() ? '请先保存批注并返回文献库，再切换版本' :
        'Save your annotations and return to the library before switching versions.')
      return false
    }
    return true
  }

  private async reviewPdf(item: LiteratureItem, old: Attachment, file: Attachment): Promise<PdfVersionSwitch | null> {
    const context = AppStorage.get<common.UIAbilityContext>('abilityContext')
    if (!context || !await this.checkPdfVersionReady(item.id)) return null
    const path = StorageService.resolveIncomingFilePath(file.relativePath, context, true)
    const digest = await StorageService.sha256File(path, true)
    if (!digest) throw new Error('无法核对新 PDF 内容')
    const preview = await PdfVersionService.preview(context, item.title, old, file)
    const choice = await this.chooseVersion(preview)
    if (choice < 0 || !await this.checkPdfVersionReady(item.id)) return null
    if (path !== preview.path || digest !== await StorageService.sha256File(path, true)) {
      throw new Error('新 PDF 内容已变化，请重新选择')
    }
    return PdfVersionService.decide(context, preview, choice)
  }

  private async chooseVersion(preview: PdfVersionPreview): Promise<number> {
    if (this.pdfVersionController) return -1
    try {
      return await new Promise<number>((resolve: (value: number) => void) => {
        this.pdfVersionController = new CustomDialogController({
          builder: PdfVersionDialog({ preview: preview, onChoose: (option: number): void => { resolve(option) } }),
          alignment: DialogAlignment.Center, customStyle: true, autoCancel: false,
          cancel: (): void => { resolve(-1) }
        })
        this.pdfVersionController.open()
      })
    } finally {
      this.pdfVersionController = null
    }
  }

  private async downloadVersion(id: number, digest: string, readerIntent?: number): Promise<void> {
    const context = AppStorage.get<common.UIAbilityContext>('abilityContext')
    if (!context || this.manualPdfImportRunning) {
      this.showToast($r('app.string.msg_pdf_upload_busy'))
      return
    }
    this.manualPdfImportRunning = true
    let current: Attachment | null = null
    let target: Attachment | null = null
    const zh = PreferencesUtil.isAppLanguageZh()
    try {
      const article = await DBHelper.queryActiveLiteratureItemById(id)
      if (!article || !await this.checkPdfVersionReady(id)) return
      this.showToast(zh ? '正在核对云端版本…' : 'Checking cloud version…')
      if (!await CloudSyncService.downloadPdfVersion(article, context, digest)) throw new Error('PDF changed')
      this.localDataVersion++
      current = await DBHelper.queryPrimaryAttachment(id)
      for (const file of await DBHelper.queryAttachmentsByItemId(id)) {
        if (file.isPrimary) continue
        const data = await DBHelper.pdfVersionData(id, file.id)
        if (data?.digest === digest) {
          target = file
          break
        }
      }
      if (!current || !target) {
        this.showToast(current && !target ? (zh ? '已下载并核对主 PDF' : 'Primary PDF downloaded and verified') :
          (zh ? '已重新核对附件，请查看版本历史' : 'Check the updated files in history.'))
      }
    } catch (_) {
      this.showToast(zh ? '云端版本不可用或同步占用中，请重新同步后重试' : 'Version unavailable or sync busy. Sync and retry.')
    } finally {
      this.manualPdfImportRunning = false
    }
    if (current && target && (readerIntent !== undefined ? readerIntent === this.openingPaper :
      id === this.selectedLocalArticleId)) await this.restorePdf(current, target, readerIntent)
  }

  private async restorePdf(current: Attachment, history: Attachment, readerIntent?: number): Promise<void> {
    const context = AppStorage.get<common.UIAbilityContext>('abilityContext')
    if (!context || this.manualPdfImportRunning) {
      this.showToast($r('app.string.msg_pdf_upload_busy'))
      return
    }
    const zh = PreferencesUtil.isAppLanguageZh()
    this.manualPdfImportRunning = true
    try {
      if (!await this.checkPdfVersionReady(current.itemId)) return
      const article = await DBHelper.queryActiveLiteratureItemById(current.itemId)
      if (!article) return
      const preview = await PdfVersionService.preview(context, article.title, current, history, true)
      if (readerIntent !== undefined && (readerIntent !== this.openingPaper ||
        !TabManager.isTabOpen('pdf_' + current.itemId))) return
      const choice = await this.chooseVersion(preview)
      if (choice < 0 || !await this.checkPdfVersionReady(current.itemId)) return
      if (readerIntent !== undefined && (readerIntent !== this.openingPaper ||
        !TabManager.isTabOpen('pdf_' + current.itemId))) return
      if (choice === 0) {
        await DBHelper.acknowledgePdfVersion(current.itemId, history.id)
        this.localDataVersion++
        this.showToast(zh ? '已保留两版，继续使用本机版' : 'Both versions kept. Local version remains active.')
        return
      }
      const synced = await PdfVersionService.restore(context, current, history, preview, choice === 1)
      this.localDataVersion++
      this.showToast(synced ? (zh ? '已恢复 PDF 版本' : 'PDF version restored') :
        $r('app.string.msg_pdf_attach_sync_failed'))
    } catch (_error) {
      this.showToast(zh ? '无法恢复，文件不可用或版本已变化，请刷新后重试' :
        'File unavailable or version changed. Refresh and try again.')
    } finally {
      this.manualPdfImportRunning = false
    }
  }

  private async uploadPdfToCollection(collectionId: number): Promise<void> {
    if (this.manualPdfImportRunning) {
      this.showToast($r('app.string.msg_pdf_upload_busy'))
      return
    }
    const context: common.UIAbilityContext | undefined =
      AppStorage.get<common.UIAbilityContext>('abilityContext')
    if (context === undefined) {
      this.showToast($r('app.string.msg_pdf_upload_failed'))
      return
    }
    this.manualPdfImportRunning = true
    try {
      const result: ManualPdfImportResult =
        await ManualPdfImportService.pickAndImport(collectionId, context)
      if (result.cancelled) return
      if (this.showPdfRecovery(result)) return
      if (result.imported > 0) {
        this.localDataVersion++
      }
      const hostContext: Context = this.getUIContext().getHostContext() as Context
      if (result.syncFailed) {
        this.showToast(I18nUtil.format(hostContext,
          $r('app.string.msg_pdf_upload_sync_failed').id, result.imported.toString()))
      } else if (result.imported > 0 && result.failed > 0) {
        this.showToast(I18nUtil.format(hostContext,
          $r('app.string.msg_pdf_upload_partial').id,
          result.imported.toString(), result.failed.toString()))
      } else if (result.imported > 0) {
        this.showToast(I18nUtil.format(hostContext,
          $r('app.string.msg_pdf_upload_success').id, result.imported.toString()))
      } else {
        this.showToast($r('app.string.msg_pdf_upload_failed'))
      }
    } catch (e) {
      hilog.error(DOMAIN, TAG, `uploadPdfToCollection failed: ${(e as Error).message}`)
      this.showToast($r('app.string.msg_pdf_upload_failed'))
    } finally {
      this.manualPdfImportRunning = false
    }
  }

  private async attachPdfToArticle(articleId: number): Promise<void> {
    if (this.manualPdfImportRunning) {
      this.showToast($r('app.string.msg_pdf_upload_busy'))
      return
    }
    const context: common.UIAbilityContext | undefined =
      AppStorage.get<common.UIAbilityContext>('abilityContext')
    if (context === undefined) {
      this.showToast($r('app.string.msg_pdf_upload_failed'))
      return
    }
    this.manualPdfImportRunning = true
    try {
      const result: ManualPdfImportResult =
        await ManualPdfImportService.pickAndAttachToArticle(articleId, context, this.reviewPdfReplacement, this.migrateOldPdf)
      if (result.cancelled) return
      if (this.showPdfRecovery(result)) return
      if (result.imported > 0) {
        this.localDataVersion++
        this.showToast(result.syncFailed ?
          $r('app.string.msg_pdf_attach_sync_failed') :
          $r('app.string.msg_pdf_attach_success'))
      } else {
        this.showToast(result.errorMessage || $r('app.string.msg_pdf_upload_failed'))
      }
    } catch (e) {
      hilog.error(DOMAIN, TAG, `attachPdfToArticle failed: ${(e as Error).message}`)
      this.showToast($r('app.string.msg_pdf_upload_failed'))
    } finally {
      this.manualPdfImportRunning = false
    }
  }

  private showPdfRecovery(result: ManualPdfImportResult): boolean {
    if (!result.recoveryMessage) return false
    // Retaining a file can create or update a literature record even when
    // the requested import did not succeed.
    this.localDataVersion++
    let message: string = result.recoveryMessage
    if (result.syncFailed || (result.imported > 0 && result.failed > 0)) {
      const context: Context = this.getUIContext().getHostContext() as Context
      const summary: string = result.syncFailed ?
        I18nUtil.format(context, $r('app.string.msg_pdf_upload_sync_failed').id, result.imported.toString()) :
        I18nUtil.format(context, $r('app.string.msg_pdf_upload_partial').id,
          result.imported.toString(), result.failed.toString())
      message = summary + '\n' + message
    }
    this.showToast(message)
    return true
  }

  private handlePdfDrop(event: DragEvent): void {
    if (this.manualPdfImportRunning || !AppStorage.get<common.UIAbilityContext>('abilityContext')) {
      event.setResult(DragResult.DRAG_FAILED)
      this.showToast(this.manualPdfImportRunning ? $r('app.string.msg_pdf_upload_busy') : $r('app.string.msg_pdf_upload_failed'))
      return
    }
    let data: unifiedDataChannel.UnifiedData | null = null
    try {
      data = event.getData()
    } catch (_e) {
      event.setResult(DragResult.DRAG_FAILED)
      return
    }
    if (data === null) {
      event.setResult(DragResult.DRAG_FAILED)
      return
    }
    const records: Array<unifiedDataChannel.UnifiedRecord> = data.getRecords()
    const pdfUris: Array<string> = []
    for (let i: number = 0; i < records.length; i++) {
      const record: unifiedDataChannel.UnifiedRecord = records[i]
      const recordType: string = record.getType()
      if (recordType === uniformTypeDescriptor.UniformDataType.FILE) {
        const fileData: unifiedDataChannel.File = record as unifiedDataChannel.File
        const uri: string = fileData.uri ?? ''
        if (uri.length > 0 && uri.toLowerCase().endsWith('.pdf')) {
          pdfUris.push(uri)
        }
      } else if (recordType === uniformTypeDescriptor.UniformDataType.PLAIN_TEXT) {
        const plainText: unifiedDataChannel.PlainText = record as unifiedDataChannel.PlainText
        const text: string = plainText.textContent ?? ''
        if (text.length > 0 && text.toLowerCase().endsWith('.pdf') &&
          (text.startsWith('file://') || text.startsWith('/'))) {
          pdfUris.push(text)
        }
      }
    }
    if (pdfUris.length === 0) {
      event.setResult(DragResult.DRAG_FAILED)
      this.showToast($r('app.string.drag_drop_pdf_only'))
      return
    }
    event.setResult(DragResult.DRAG_SUCCESSFUL)
    this.importDroppedPdfUris(pdfUris)
  }

  private async importDroppedPdfUris(uris: Array<string>): Promise<void> {
    if (this.manualPdfImportRunning) {
      this.showToast($r('app.string.msg_pdf_upload_busy'))
      return
    }
    const context: common.UIAbilityContext | undefined =
      AppStorage.get<common.UIAbilityContext>('abilityContext')
    if (context === undefined) {
      this.showToast($r('app.string.msg_pdf_upload_failed'))
      return
    }
    const collectionId: number = this.getCurrentCollectionId()
    this.manualPdfImportRunning = true
    try {
      const result: ManualPdfImportResult =
        await ManualPdfImportService.importUris(uris, collectionId, context)
      if (this.showPdfRecovery(result)) return
      if (result.imported > 0) {
        this.localDataVersion++
      }
      const hostContext: Context = this.getUIContext().getHostContext() as Context
      if (result.syncFailed) {
        this.showToast(I18nUtil.format(hostContext,
          $r('app.string.msg_pdf_upload_sync_failed').id, result.imported.toString()))
      } else if (result.imported > 0 && result.failed > 0) {
        this.showToast(I18nUtil.format(hostContext,
          $r('app.string.msg_pdf_upload_partial').id,
          result.imported.toString(), result.failed.toString()))
      } else if (result.imported > 0) {
        this.showToast(I18nUtil.format(hostContext,
          $r('app.string.msg_pdf_upload_success').id, result.imported.toString()))
      } else {
        this.showToast($r('app.string.msg_pdf_upload_failed'))
      }
    } catch (e) {
      hilog.error(DOMAIN, TAG, `importDroppedPdfUris failed: ${(e as Error).message}`)
      this.showToast($r('app.string.msg_pdf_upload_failed'))
    } finally {
      this.manualPdfImportRunning = false
    }
  }

  private dismissCitation(): void {
    if (this.showBibRules || AppStorage.get<boolean>('citationRulesOpen')) {
      AppStorage.setOrCreate<number>('bibRulesBack', (AppStorage.get<number>('bibRulesBack') ?? 0) + 1)
      return
    }
    if (AppStorage.get<boolean>('citationGuard')) return
    this.showCitationDialog = false
    this.citationArticles = []
  }

  private requestUi(name: string): void {
    AppStorage.setOrCreate<number>(name, (AppStorage.get<number>(name) ?? 0) + 1)
  }

  private modalOpen(): boolean {
    return (this.isRightOpen && this.rightPaneMode === 'detail' && !!AppStorage.get<boolean>('detailEditorOpen')) || this.showSettings || this.showInitialStorage || this.showCloudSync || this.showCitationDialog ||
      this.rssReadPanel || this.feedManagerOpen || this.showBibRules || !!AppStorage.get<boolean>('cloudTaskOpen') || !!AppStorage.get<boolean>('transferTaskOpen')
  }

  private workspaceKey(event: KeyEvent): boolean {
    if (this.playLaunchSignature) return true
    if (event.type !== KeyType.Down) return false
    if (event.keyCode === KeyCode.KEYCODE_ESCAPE) return this.onBackPress()
    if (!event.getModifierKeyState || !event.getModifierKeyState(['Ctrl']) || this.modalOpen() || event.getModifierKeyState(['Alt'])) return false
    if (event.keyCode === KeyCode.KEYCODE_F && event.getModifierKeyState(['Shift'])) {
      this.ftsSearchController.open()
    } else if (event.keyCode === KeyCode.KEYCODE_TAB) {
      const tabs = TabManager.getTabs()
      if (tabs.length < 2) return false
      const index = tabs.findIndex((t: WorkspaceTab) => t.id === this.activeTabId)
      TabManager.switchTab(tabs[(index + tabs.length + (event.getModifierKeyState(['Shift']) ? -1 : 1)) % tabs.length].id)
    } else if (event.keyCode === KeyCode.KEYCODE_W && this.activeTabType === 'pdf') {
      this.notifyDismiss(TabManager.dismissPdfs(this.activeTabId, 'single'))
    } else if (event.keyCode === KeyCode.KEYCODE_I && this.isLibraryView) {
      this.importRequest++
      this.openLibraryImport('')
    } else if (event.keyCode === KeyCode.KEYCODE_E && this.isLibraryView && this.activeTabId !== 'col_trash' &&
      this.visibleLibrarySelection()) {
      this.exportCurrent(this.selectedLocalArticleId)
    } else if (event.keyCode === KeyCode.KEYCODE_S && !this.pdfFocused && this.isRightOpen && this.selectedLocalArticleId > 0) {
      this.requestUi(this.rightPaneMode === 'notes' ? 'notesSaveRequest' : 'metadataSaveRequest')
    } else return false
    return true
  }

  onBackPress(): boolean {
    if (this.playLaunchSignature) return true
    if (AppStorage.get<boolean>('cloudTaskOpen')) this.requestUi('cloudTaskBack')
    else if (AppStorage.get<boolean>('transferTaskOpen')) this.requestUi('transferTaskBack')
    else if (this.feedManagerOpen) this.feedManagerBack?.()
    else if (this.showCitationDialog || this.showBibRules) this.dismissCitation()
    else if (this.showCloudSync) this.requestUi('cloudBackRequest')
    else if (this.showSettings) this.requestUi('settingsBackRequest')
    else if (this.isRightOpen && this.rightPaneMode === 'detail' && AppStorage.get<boolean>('detailEditorOpen')) {
      this.requestUi('detailBackRequest')
    } else if (this.showInitialStorage) return false
    else if (this.pdfFocused) {
      if (AppStorage.get<boolean>('pdfReaderLayerOpen')) this.requestUi('pdfReaderLayerBack')
      else this.pdfFocused = false
    }
    else if (this.assistantOpen) this.assistantOpen = false
    else if (this.rssReadPanel) return true
    else if (this.isLeftOpen && (this.isNarrowLayout || this.rssDrawer) &&
      (this.topDrawerSide === 'left' || !this.isRightOpen)) {
      this.isLeftOpen = false
    } else if (this.isRightOpen && this.rightPaneMode === 'notes') this.requestUi('notesBackRequest')
    else if (this.isRightOpen && this.detailFloats()) this.isRightOpen = false
    else if (this.activeTabType === 'pdf' && AppStorage.get<boolean>('pdfReaderLayerOpen')) this.requestUi('pdfReaderLayerBack')
    else if (this.activeTabType === 'websites') return BrowserTabManager.goBack()
    else return false
    return true
  }

  private exportIntent: number = 0

  private async exportCurrent(id: number): Promise<void> {
    const request = ++this.citationRequest
    const intent = ++this.exportIntent
    const current = (): boolean => request === this.citationRequest && intent === this.exportIntent
    try {
      const row = await DBHelper.queryActiveLiteratureItemById(id)
      if (!current()) return
      if (!row) {
        this.showToast($r('app.string.empty_no_literature'))
        return
      }
      const draft = MetadataDraft.open(row)
      if (draft.manual || !await draft.flush((key: number) => this.handleLocalArticleUpdated(key)) || draft.dirty) {
        if (current()) this.showToast(draft.message())
        return
      }
      const latest = await DBHelper.queryActiveLiteratureItemById(id)
      if (!current()) return
      if (!latest || latest.dateAdded !== row.dateAdded || draft.dirty) {
        this.showToast($r('app.string.msg_export_citation_failed'))
        return
      }
      this.citationCollection = -1
      this.citationArticles = [latest]
      this.showCitationDialog = true
    } catch (_) {
      if (current()) this.showToast($r('app.string.msg_export_citation_failed'))
    }
  }

  private exportArticlesCitation(articleIds: Array<number>): void {
    if (articleIds.length === 1 && this.isLibraryView) {
      this.exportCurrent(articleIds[0])
      return
    }
    this.citationRequest++
    const articles: Array<LiteratureItem> = []
    for (let i: number = 0; i < articleIds.length; i++) {
      const article: LiteratureItem | null = this.findLocalArticleById(articleIds[i])
      if (article !== null) {
        articles.push(article)
      }
    }
    if (articles.length > 0) {
      this.citationCollection = -1
      this.citationArticles = articles
      this.showCitationDialog = true
    }
  }

  private async exportCollectionCitations(collectionId: number): Promise<void> {
    // A later single-item export, rule editor, or category request owns the dialog.
    const request = ++this.citationRequest
    try {
      let articles: Array<LiteratureItem> = []
      let beforeDateAdded: number = 0
      let beforeId: number = 0
      const pageSize: number = 250
      while (articles.length <= MAX_INTERACTIVE_CITATION_EXPORT_ITEMS) {
        const page: Array<LiteratureItem> = collectionId === 0 ?
          await DBHelper.queryLiteratureItemsKeysetPage(beforeDateAdded, beforeId, pageSize) :
          await DBHelper.queryLiteratureItemsByCollectionIdKeysetPage(
            collectionId, beforeDateAdded, beforeId, pageSize)
        if (request !== this.citationRequest) return
        if (page.length === 0) break
        articles = articles.concat(page)
        const last: LiteratureItem = page[page.length - 1]
        beforeDateAdded = last.dateAdded
        beforeId = last.id
        if (page.length < pageSize) break
        await new Promise<void>((resolve: () => void): void => {
          setTimeout(resolve, 0)
        })
        if (request !== this.citationRequest) return
      }
      if (articles.length > MAX_INTERACTIVE_CITATION_EXPORT_ITEMS) {
        this.showToast($r('app.string.citation_export_selection_too_large'))
        return
      }
      if (articles.length === 0) {
        this.showToast($r('app.string.empty_no_literature_in_category'))
        return
      }
      this.citationCollection = collectionId
      this.citationArticles = articles
      this.showCitationDialog = true
    } catch (e) {
      if (request !== this.citationRequest) return
      hilog.error(DOMAIN, TAG, `exportCollectionCitations failed: ${(e as Error).message}`)
      this.showToast($r('app.string.msg_export_citation_failed'))
    }
  }

  private findLocalArticleById(id: number): LiteratureItem | null {
    for (let i: number = 0; i < this.localArticles.length; i++) {
      if (this.localArticles[i].id === id) {
        return this.localArticles[i]
      }
    }
    return null
  }

  // ===== Watch handlers =====

  private onSelectedLocalArticleIdChanged(): void {
    PreferencesUtil.setSelectedLocalArticleId(this.selectedLocalArticleId)
  }

  private onSelectedFeedIdChanged(): void {
    const feedId: number = this.selectedFeedId
    hilog.info(DOMAIN, TAG, `onSelectedFeedIdChanged: feedId=${feedId}`)
    PreferencesUtil.setSelectedFeedId(feedId)
    if (feedId === 0) {
      // Removing a background subscription must not close the PDF inspector.
      if (this.activeTabType === 'pdf') return
      if (this.tabRestored && this.isAggregateFeedView()) {
        // Entering the aggregate view: load it instead of clearing the list
        // (which would flash an empty pane). Detail selection and the right
        // drawer are still reset, mirroring the non-aggregate semantics;
        // loadAggregateFeedData clears any stale error message itself.
        this.rssLoadingMore = false
        this.rssLoadToken++
        this.selectedArticleId = 0
        this.selectedArticle = new RssArticle()
        this.isRightOpen = false
        this.loadAggregateFeedData()
        return
      }
      this.selectedFeedTitle = ''
      this.articles = []
      this.rssHasMore = false
      this.rssLoadingMore = false
      this.rssLoadToken++
      this.selectedArticleId = 0
      this.selectedArticle = new RssArticle()
      this.isRightOpen = false
      this.loadErrorMessage = ''
      if (this.tabRestored && this.isLibraryView) {
        this.selectedLocalArticleId = 0
        this.selectedLocalArticle = new LocalArticle()
        this.loadLocalArticles()
      }
      return
    }
    this.selectedLocalArticleId = 0
    this.selectedLocalArticle = new LocalArticle()
    this.localArticles = []
    if (this.tabRestored) {
      this.loadFeedData(feedId)
    }
  }

  private onLeftOpenChanged(): void {
    if (!this.isLeftOpen) this.rssDrawer = false
    this.rssVisibilityChanged()
    if (this.prefsInitialized && !this.navigationFloats()) {
      PreferencesUtil.setIsLeftOpen(this.isLeftOpen)
    }
  }

  private onNewlyAddedFeedIdChanged(): void {
    if (this.newlyAddedFeedId > 0 && this.isFirstLaunch) {
      this.isFirstLaunch = false
      // Same verified persistence as the storage dialog itself: adding a
      // subscription without ever seeing the picker is a setup decision too.
      const markDone = async (): Promise<void> => {
        try {
          await PreferencesUtil.setFirstLaunchDoneAndWait()
          await PreferencesUtil.setStorageSetupDoneAndWait()
        } catch (e) {
          hilog.error(DOMAIN, TAG,
            `storage setup markers failed: ${(e as Error).message}`)
          PreferencesUtil.setFirstLaunchDone()
        }
      }
      markDone()
    }
  }

  private onRightOpenChanged(): void {
    const floating = this.detailFloats()
    if (!this.isRightOpen) {
      this.globalPreviewId = 0
      this.notesExpanded = false
      this.rssDrawer = false
      this.clearArticleReadTimer()
    }
    if (this.isRightOpen) this.assistantOpen = false
    this.rssVisibilityChanged()
    if (this.prefsInitialized && !floating && !this.assistantOpen && !this.rssView()) {
      PreferencesUtil.setIsRightOpen(this.isRightOpen)
    }
  }

  private rssRefreshStarted: boolean = false
  // Per-feed error backoff (Zotero records lastCheckError but never backs
  // off — a dead feed got hammered every interval). In-memory only: a restart
  // gives the feed the benefit of the doubt.
  private rssFailCount: Map<number, number> = new Map<number, number>()
  private rssRetryNotBefore: Map<number, number> = new Map<number, number>()
  private rssRetryGeneration: Map<number, string> | undefined = undefined

  /** Register the RSS refresh timer + fire the on-open fetch, but only once
   * preferences AND the database are ready — queryAllFeeds on a null store
   * returns an empty list and the whole pass would be a silent no-op. */
  private startRssRefreshWhenReady(): void {
    if (this.rssRefreshStarted || this.prefsReady <= 0 || this.dbReady <= 0) {
      return
    }
    this.rssRefreshStarted = true
    this.refreshTimerId = setInterval(() => {
      this.autoRefresh(false)
    }, 5 * 60 * 1000)
    // Cold open: fetch fresh content RIGHT AWAY instead of waiting for the
    // first 5-minute timer tick. The 10-minute per-feed gate keeps quick
    // background resumes from hammering feed servers.
    this.autoRefresh(true)
  }

  private onPrefsReady(): void {
    if (this.prefsReady > 0 && !this.prefsInitialized) {
      this.prefsInitialized = true
      const savedFeedId = PreferencesUtil.getSelectedFeedId()
      if (savedFeedId > 0 && this.selectedFeedId === 0) this.selectedFeedId = savedFeedId
      this.leftWidth = LayoutMetrics.sidebar(PreferencesUtil.getLayoutNumber('leftWidth', 260), true)
      this.rightWidth = LayoutMetrics.sidebar(PreferencesUtil.getLayoutNumber('rightWidth', 350), false)
      this.density = Math.max(0, Math.min(3, Math.round(PreferencesUtil.getLayoutNumber('density', 0))))
      this.textSize = Math.max(0, Math.min(2, Math.round(PreferencesUtil.getLayoutNumber('text', 0))))
      const layout = PreferencesUtil.getLayoutNumber('deviceLayout', 0)
      this.deviceLayout = layout > 0 ? LayoutMetrics.layoutChoice(layout) : 0
      const direction = PreferencesUtil.getLayoutNumber('screenDirection', 0)
      this.screenDirection = direction > 0 ? DisplayPolicy.normalize(direction) : 0
      if (this.screenDirection > 0 && !this.rssInBackground) DisplayPolicy.apply(this.getUIContext())
      this.isNarrowLayout = this.deviceLayout === 1 ||
        (this.contentAreaWidth > 0 && this.contentAreaWidth < this.leftWidth + LayoutMetrics.minCenter(false))
      this.isLeftOpen = !this.isNarrowLayout && PreferencesUtil.getIsLeftOpen()
      // First-launch state must be read here, after PreferencesUtil has
      // actually loaded — reading it in aboutToAppear races the async init
      // and made the welcome storage dialog pop on every cold start.
      this.isFirstLaunch = PreferencesUtil.isFirstLaunch()
      this.rightPaneMode = PreferencesUtil.getRightPaneMode()
      this.requestInitialStorageLocation()
    }
    this.connectWorkspaceWhenReady()
  }

  private onDbReady(): void {
    this.connectWorkspaceWhenReady()
  }

  private onCloudSyncDataVersionChanged(): void {
    CloudSyncService.cancelDeferredPullRetry()
    this.autoCatalogTarget = PreferencesUtil.cloudTargetPrefix()
    this.autoCatalogDirty = !PreferencesUtil.markCloudCatalogPending?.(this.autoCatalogTarget)
    this.scheduleAutoCloudSync(3500)
  }

  private onAutoPolicyChanged(): void {
    if (this.autoCatalogTarget !== PreferencesUtil.cloudTargetPrefix()) this.autoCatalogDirty = false
    if (this.autoCloudSyncTimerId !== -1) clearTimeout(this.autoCloudSyncTimerId)
    this.autoCloudSyncTimerId = -1
    this.autoCloudSyncPending = false
    if (PreferencesUtil.isCloudSyncConfigured(true)) this.scheduleAutoCloudSync(1000, true)
  }

  private scheduleAutoCloudSync(delayMs: number, appOpened: boolean = false): void {
    if (this.pageDisposed || this.prefsReady <= 0 || this.dbReady <= 0 ||
      !PreferencesUtil.isCloudSyncConfigured(true)) {
      return
    }
    // An app-open probe must never override a data-change sync that is
    // already scheduled: data changes have priority over the idle probe.
    if (appOpened && this.autoCloudSyncTimerId !== -1) {
      return
    }
    const remaining: number = this.autoCloudRetryTarget === PreferencesUtil.cloudTargetPrefix() ?
      this.autoCloudRetryUntil - Date.now() : 0
    this.autoCloudSyncAppOpen = appOpened
    if (this.autoCloudSyncRunning) {
      this.autoCloudSyncPending = true
      return
    }
    if (this.autoCloudSyncTimerId !== -1) clearTimeout(this.autoCloudSyncTimerId)
    const scheduledTarget = PreferencesUtil.cloudTargetPrefix()
    this.autoCloudSyncTimerId = setTimeout((): void => {
      this.autoCloudSyncTimerId = -1
      if (scheduledTarget !== PreferencesUtil.cloudTargetPrefix()) return
      this.runAutoCloudSync(this.autoCloudSyncAppOpen)
    }, Math.max(0, remaining, delayMs, PreferencesUtil.getCloudPushBlockedUntil() - Date.now()))
  }

  private async runAutoCloudSync(appOpened: boolean = false): Promise<void> {
    if (this.pageDisposed || this.autoCloudSyncRunning || !PreferencesUtil.isCloudSyncConfigured(true)) return
    // An earlier timer may fire after another sync has extended the provider cooldown.
    if (PreferencesUtil.getCloudPushBlockedUntil() > Date.now()) {
      this.scheduleAutoCloudSync(0, appOpened)
      return
    }
    if (CloudSyncService.isSyncInProgress() || AppStorage.get<boolean>('cloudEditing') === true) {
      this.scheduleAutoCloudSync(10000, appOpened)
      return
    }
    const probeTarget = PreferencesUtil.cloudTargetPrefix()
    let hasPending: boolean = true
    try {
      hasPending = await DBHelper.hasPendingCloudSyncEvents()
    } catch (_unavailable) {
      // A failed shortcut must fall through to the guarded queue read.
    }
    if (this.pageDisposed) return
    if (appOpened && !hasPending && !this.autoCatalogDirty && typeof CloudSyncService.hasAutoCloudWork === 'function') {
      try {
        hasPending = await CloudSyncService.hasAutoCloudWork(probeTarget)
      } catch (_unavailable) {
        // Never use an inconclusive queue lookup as an all-clear.
        hasPending = true
      }
    }
    if (this.pageDisposed || !PreferencesUtil.isCloudSyncConfigured(true) || probeTarget !== PreferencesUtil.cloudTargetPrefix()) return
    if (AppStorage.get<boolean>('cloudEditing') === true) {
      this.scheduleAutoCloudSync(10000, appOpened)
      return
    }
    // App-open syncs are a silent courtesy pull, not a full pass: when the
    // canonical archive has not moved since our last pull and nothing is
    // pending locally, one HEAD probe replaces the whole sync.
    if (appOpened && !hasPending && !this.autoCatalogDirty) {
      const storedEtag: string = PreferencesUtil.getCloudRemoteEtag()
      if (storedEtag.length > 0 &&
        !(await CloudSyncService.hasRemoteLibraryChanged())) {
        // The etag here is a local FUSE stand-in that never moves until the
        // daemon delivers — without a time bound this gate could skip the
        // open-screen pull forever. After 6h without a real pull, fall
        // through into a full sync pass.
        if (Date.now() - PreferencesUtil.getCloudLastForcedPullAt() < 6 * 60 * 60 * 1000) {
          hilog.info(DOMAIN, TAG,
            'open sync skipped: cloud unchanged since last pull')
          return
        }
        hilog.info(DOMAIN, TAG,
          'open sync: forced full pass (etag short-circuit bound reached)')
      }
    }
    const context: common.UIAbilityContext | undefined =
      AppStorage.get<common.UIAbilityContext>('abilityContext') ?? undefined
    if (this.pageDisposed || !context) return
    if (!PreferencesUtil.isCloudSyncConfigured(true) || probeTarget !== PreferencesUtil.cloudTargetPrefix()) return
    // A manual transfer can acquire the same lock during either of the awaits above.
    // Leave the deferred-pull ladder intact if this attempt has to wait.
    if (this.autoCloudSyncRunning || CloudSyncService.isSyncInProgress() ||
      AppStorage.get<boolean>('cloudEditing') === true) {
      this.scheduleAutoCloudSync(10000, appOpened)
      return
    }
    const target: string = PreferencesUtil.cloudTargetPrefix()
    if (appOpened) CloudSyncService.resumeAutoSyncRetries?.()
    this.autoCloudSyncRunning = true
    this.autoCloudSyncPending = false
    const catalogDirty = this.autoCatalogDirty
    this.autoCatalogDirty = false
    let published: boolean = false
    try {
      hilog.info(DOMAIN, TAG,
        `Automatic cloud sync started: localPending=${hasPending}`)
      // Light mode for the automatic sync: archive deltas/tombstones and the
      // per-item artifacts travel, but the recursive visible-tree scan and
      // per-file verification are reserved for manual syncs (Jianguoyun
      // rate-limits aggressive request bursts with HTTP 503).
      const result: CloudSyncResult = await CloudSyncService.uploadArchive(
        context, (_stage: ResourceStr): void => {}, false, false, [], catalogDirty)
      published = result.catalogPublished || result.success
      // Deferred-pull bookkeeping runs for BOTH success and failure outcomes
      // and before any early return below: only a deferred result keeps the
      // gradient retry ladder alive; a real completion (or failure) cancels
      // whatever rungs are left.
      if (result.moreDownloads && target === PreferencesUtil.cloudTargetPrefix()) {
        if (!result.scanningOnly) CloudSyncService.cancelDeferredPullRetry()
        this.autoCloudSyncPending = true
      } else if (result.deferred && target === PreferencesUtil.cloudTargetPrefix()) {
        CloudSyncService.scheduleDeferredPullRetry(true)
      } else {
        CloudSyncService.cancelDeferredPullRetry()
      }
      if (result.changed) this.localDataVersion++
      if (!result.success) {
        hilog.warn(DOMAIN, TAG, `Automatic cloud sync failed: ${result.message}`)
        // Rate-limit / quota backoff: retry after a longer cooldown. Jianguoyun
        // answers 503 for request bursts and 409 when the download bandwidth
        // quota is exhausted — both are transient, so keep backing off quietly.
        if (!result.deferred && (result.rateLimited || /\b(?:HTTP|GET|PUT)\s+(?:409|503)\b/i.test(result.message))) {
          // Keep the deadline through finally and any new local change events.
          this.autoCloudRetryTarget = target
          this.autoCloudRetryUntil = Date.now() + 30 * 60 * 1000
          this.autoCloudSyncPending = true
          return
        }
      } else if (result.changed) {
        hilog.info(DOMAIN, TAG, 'Automatic cloud sync completed with changes')
      } else {
        hilog.info(DOMAIN, TAG, 'Automatic cloud sync completed: already up to date')
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, `Automatic cloud sync failed: ${(e as Error).message}`)
    } finally {
      this.autoCloudSyncRunning = false
      if (catalogDirty && !published && target === PreferencesUtil.cloudTargetPrefix()) this.autoCatalogDirty = true
      if (target === PreferencesUtil.cloudTargetPrefix() && PreferencesUtil.getCloudPushBlockedUntil() > Date.now()) {
        this.autoCloudSyncPending = true
      }
      if (this.autoCloudSyncPending) this.scheduleAutoCloudSync(3500)
    }
  }

  private onDbInitError(): void {
    // Startup failures have a persistent recovery view. Avoid leaking a store
    // path or platform error into the restored RSS list.
    if (this.dbInitError && this.tabRestored) this.tabRestored = false
  }

  private onStorageInitError(): void {
    if (this.storageInitError.length > 0) {
      this.loadErrorMessage = this.storageInitError
      if (!this.playLaunchSignature && !this.rssInBackground) this.showToast(this.storageInitError)
    }
  }

  private finishLaunchSignature(): void {
    if (!this.playLaunchSignature) return
    this.playLaunchSignature = false
    if (this.storageInitError && !this.dbInitError && !this.rssInBackground) this.showToast(this.storageInitError)
    if (this.pendingSmartImport) this.onPendingSmartImport()
  }

  private onExternalPermissionLost(): void {
    if (this.externalPermissionLost && StorageService.isExternalStorage()) {
      this.showPermissionBanner = true
    } else {
      this.showPermissionBanner = false
    }
  }

  @Builder
  PermissionLostBanner() {
    Row() {
      SymbolGlyph($r('sys.symbol.exclamationmark_triangle'))
        .fontSize(16)
        .fontColor([this.fontWarning])
        .margin({ right: 8 })

      Text($r('app.string.storage_permission_lost_banner'))
        .fontSize(this.ui.caption)
        .fontColor(this.fontWarning)
        .layoutWeight(1)

      Button($r('app.string.storage_reauthorize'))
        .fontSize(this.ui.caption)
        .height(this.ui.control)
        .padding({ left: 12, right: 12 })
        .fontColor(Color.White)
        .backgroundColor(this.brandPrimary)
        .borderRadius(6)
        .onClick(() => {
          this.openSettings(1)
        })
    }
    .width('100%')
    .padding({ left: 12, right: 12, top: 6, bottom: 6 })
    .backgroundColor(this.warningBackground)
    .borderRadius(6)
    .margin({ left: 8, right: 8, top: 2, bottom: 2 })
  }

  private startLibraryMaintenanceWhenReady(): void {
    if (this.libraryMaintenanceStarted || this.prefsReady <= 0 || this.dbReady <= 0) {
      return
    }
    this.libraryMaintenanceStarted = true
    this.runLibraryMaintenance()
  }

  private async runLibraryMaintenance(): Promise<void> {
    const context: common.UIAbilityContext | undefined = AppStorage.get<common.UIAbilityContext>('abilityContext')
    if (context === undefined) {
      this.libraryMaintenanceStarted = false
      return
    }
    try {
      const needsMigration: boolean = await MigrationService.needsMigration()
      if (this.pageDisposed) return
      if (needsMigration) {
        const migratedCount: number = await MigrationService.runMigration(context)
        if (this.pageDisposed) return
        hilog.info(DOMAIN, TAG, `V2 migration completed: ${migratedCount} items migrated`)
      }
      const lastMaintenance: number = PreferencesUtil.getLastLibraryMaintenance()
      const maintenanceInterval: number = 7 * 24 * 60 * 60 * 1000
      if (!needsMigration && lastMaintenance > 0 && Date.now() - lastMaintenance < maintenanceInterval) {
        // Normal mutations publish their own affected data. Avoid a full
        // relation scan and filesystem rebuild on every application launch.
        return
      }
      const synced: boolean = await StorageService.syncLibraryStructure(context)
      if (this.pageDisposed) return
      if (synced) {
        this.localDataVersion++
      }
      const missing: Array<Attachment> = await MigrationService.integrityCheck(context)
      if (this.pageDisposed) return
      AppStorage.setOrCreate<number>('missingAttachmentCount', missing.length)
      if (missing.length > 0) {
        hilog.warn(DOMAIN, TAG, `Integrity check: ${missing.length} attachment files missing`)
      }
      if (synced && missing.length === 0) {
        await PreferencesUtil.setLastLibraryMaintenanceAndWait(Date.now())
      }
    } catch (e) {
      hilog.error(DOMAIN, TAG, `Library maintenance failed: ${(e as Error).message}`)
    }
  }

  /** The Huawei transport self-healed after a warm-up outage: run a full
   * sync so data flows again without the user doing anything. */
  private onCloudSessionRecovered(): void {
    if (this.cloudSessionRecovered <= 0 || PreferencesUtil.getCloudProvider() !== 'huawei') return
    hilog.info(DOMAIN, TAG, 'cloud session recovered — triggering sync')
    this.scheduleAutoCloudSync(1000)
  }

  /** A deferred-pull retry rung fired (cloud archive was not delivered at
   * the last sync): re-enter the normal auto-sync path — it re-evaluates
   * the retry ladder from its own result, so no concurrent double-run. */
  private onCloudDeferredRetry(): void {
    if (this.cloudDeferredRetryTick <= 0) return
    hilog.info(DOMAIN, TAG, 'cloud deferred retry tick — triggering sync')
    this.scheduleAutoCloudSync(1000)
  }

  private onFeedDataVersionChanged(): void {
    hilog.info(DOMAIN, TAG, `onFeedDataVersionChanged: selectedFeedId=${this.selectedFeedId}`)
    if (!this.tabRestored) {
      return
    }
    if (this.selectedFeedId > 0) {
      // Supersede both pending initial queries as one load. A title-only
      // refresh would skip the empty feed's first network request.
      if (this.isLoadingArticles && this.refreshingFeedId !== this.selectedFeedId && this.activeTabType === 'feed') {
        this.loadFeedData(this.selectedFeedId)
        return
      }
      this.refreshFeedTitle(this.selectedFeedId, this.feedDataVersion)
      this.loadArticles(this.selectedFeedId)
    } else if (this.isAggregateFeedView()) {
      this.loadAggregateArticles()
    }
  }

  private async refreshFeedTitle(id: number, version: number): Promise<void> {
    try {
      const feeds: RssFeed[] = await DBHelper.queryAllFeeds()
      if (version !== this.feedDataVersion || this.selectedFeedId !== id || this.activeTabType !== 'feed') return
      this.selectedFeedTitle = feeds.find((feed: RssFeed): boolean => feed.id === id)?.title ?? ''
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'Cannot refresh feed title: ' + (e as Error).message)
    }
  }

  // ===== Data loading =====

  private async loadFeedData(feedId: number): Promise<void> {
    if (this.activeTabType !== 'feed' || this.selectedFeedId !== feedId) return
    const view: number = ++this.feedViewToken
    const refresh: number = this.feedRefreshToken
    // Keep this pass's result even if the cache query finishes after refresh.
    const downloads: Map<number, string> | undefined = this.feedDownloads
    const version: number = this.feedDataVersion
    hilog.info(DOMAIN, TAG, `loadFeedData: feedId=${feedId}`)
    this.isLoadingArticles = true
    this.loadErrorMessage = ''
    try {
      const feeds: Array<RssFeed> = await DBHelper.queryAllFeeds()
      if (view !== this.feedViewToken || version !== this.feedDataVersion ||
        this.activeTabType !== 'feed' || this.selectedFeedId !== feedId) return
      let downloadKey: string = ''
      for (let i = 0; i < feeds.length; i++) {
        if (feeds[i].id === feedId) {
          downloadKey = RssParser.downloadKey(feeds[i])
          this.selectedFeedTitle = feeds[i].title
          break
        }
      }
      this.selectedArticleId = 0
      this.selectedArticle = new RssArticle()
      await this.loadArticles(feedId)
      if (view !== this.feedViewToken || version !== this.feedDataVersion ||
        this.activeTabType !== 'feed' || this.selectedFeedId !== feedId) return
      hilog.info(DOMAIN, TAG, `loadFeedData done: title="${this.selectedFeedTitle}", articles=${this.articles.length}`)

      const covered: boolean = downloads?.get(feedId) === downloadKey
      // Render cached rows first. Returning to a populated feed should
      // still check for new items without resetting the reading position.
      if (this.articles.length > 0 && this.rssRefreshStarted && !covered &&
        (!this.isRefreshing || (this.refreshingFeedId > 0 && this.refreshingFeedId !== feedId))) {
        this.autoRefresh(true, feedId)
      }
      if (!this.pageDisposed && !this.rssInBackground && !this.loadErrorMessage &&
        this.articles.length === 0 && refresh === this.feedRefreshToken) {
        if (this.isRefreshing && this.refreshingFeedId !== feedId) {
          this.pendingEmptyFeedView = view
        } else if (!covered) {
          await this.refreshCurrentFeed()
        }
      }
    } catch (e) {
      const errMsg: string = (e as Error).message
      hilog.error(DOMAIN, TAG, `loadFeedData failed: ${errMsg}`)
      if (view === this.feedViewToken && version === this.feedDataVersion) this.loadErrorMessage = errMsg
    } finally {
      if (view === this.feedViewToken) this.isLoadingArticles = false
    }
  }

  /** Aggregate view state: the "Subscriptions" overview tab is active and no
   *  single feed is selected. selectedFeedId keeps its existing meaning
   *  (0 = non-feed view) — this predicate, not a sentinel value, decides
   *  which data path (aggregate vs per-feed) serves the article list. */
  private isAggregateFeedView(): boolean {
    return this.activeTabType === 'subscription' && this.selectedFeedId <= 0
  }

  /** Aggregate counterpart of loadFeedData: sets the localized "All
   *  Subscriptions" title, clears the detail selection and loads the first
   *  page of the globally ordered mixed list. */
  private async loadAggregateFeedData(): Promise<void> {
    if (!this.isAggregateFeedView()) return
    const view: number = ++this.feedViewToken
    hilog.info(DOMAIN, TAG, 'loadAggregateFeedData')
    this.isLoadingArticles = true
    this.loadErrorMessage = ''
    try {
      const context: common.UIAbilityContext | undefined =
        AppStorage.get<common.UIAbilityContext>('abilityContext')
      if (context !== undefined) {
        this.selectedFeedTitle =
          I18nUtil.getString(context, $r('app.string.nav_all_subscriptions').id)
      }
      this.selectedArticleId = 0
      this.selectedArticle = new RssArticle()
      await this.loadAggregateArticles()
      if (this.rssRefreshStarted && (!this.isRefreshing || this.refreshingFeedId > 0) &&
        view === this.feedViewToken && this.isAggregateFeedView()) {
        this.autoRefresh(true)
      }
      hilog.info(DOMAIN, TAG, `loadAggregateFeedData done: articles=${this.articles.length}`)
    } catch (e) {
      const errMsg: string = (e as Error).message
      hilog.error(DOMAIN, TAG, `loadAggregateFeedData failed: ${errMsg}`)
      if (view === this.feedViewToken) this.loadErrorMessage = errMsg
    } finally {
      if (view === this.feedViewToken) this.isLoadingArticles = false
    }
  }

  /** Aggregate counterpart of loadArticles: first page of the cross-feed
   *  keyset query; stale results (view switched away or a newer load
   *  started) are discarded by the token/view guard. */
  // A URL replacement clears the old cache while retaining the feed ID.
  // An off-page selection is still valid until the database row is gone.
  private async checkRssSelection(token: number): Promise<void> {
    const id: number = this.selectedArticleId
    this.verifiedRssDetailToken = -1
    if (!(id > 0)) return
    const listed = this.articles.find((row: RssArticle) => row.id === id)
    if (listed) {
      this.selectedArticle = listed.clone()
      return
    }
    try {
      const readVersion = this.rssReadVersion
      const selected: RssArticle | null = await DBHelper.queryArticleById(id)
      if (token !== this.rssLoadToken || id !== this.selectedArticleId) return
      if (readVersion !== this.rssReadVersion) return this.checkRssSelection(token)
      if (selected !== null) {
        const sameArticle = selected.id === id && selected.feedId === this.selectedArticle.feedId &&
          selected.dateAdded === this.selectedArticle.dateAdded
        this.selectedArticle = this.withRssReadPreview(selected, true)
        if (sameArticle) {
          this.verifiedRssDetailToken = token
          // The timer may have fired while the off-page row was being verified.
          if (!this.selectedArticle.isRead && this.isRightOpen && this.articleReadTimerId === -1 &&
            !this.rssRowWrites.has(this.rssRowKey(selected))) this.rssVisibilityChanged()
        }
        return
      }
      this.isRightOpen = false
      this.clearArticleReadTimer()
      this.selectedArticleId = 0
      this.selectedArticle = new RssArticle()
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'Cannot verify selected RSS article: ' + (e as Error).message)
    }
  }

  private async restoredRssWindow(loaded: RssArticle[], token: number, feedId: number): Promise<RssArticle[]> {
    // Rebuild through the old reading position with the same stable keyset
    // cursor as Load more. Never assume an arbitrary OFFSET is still valid.
    const through = Math.max(RSS_ARTICLE_PAGE_SIZE, (this.rssAnchor || 0) + 12)
    while (token === this.rssLoadToken && loaded.length > RSS_ARTICLE_PAGE_SIZE && loaded.length <= through) {
      const last = loaded[loaded.length - 1]
      const rows = feedId > 0 ?
        await DBHelper.queryArticlesByFeedIdPage(feedId, last.dateAdded, last.id, RSS_ARTICLE_PAGE_SIZE + 1, this.rssFilter) :
        await DBHelper.queryAllFeedsArticlesPage(last.dateAdded, last.id, RSS_ARTICLE_PAGE_SIZE + 1, this.rssFilter)
      loaded = loaded.concat(rows)
      if (rows.length <= RSS_ARTICLE_PAGE_SIZE) {
        if (token === this.rssLoadToken) this.rssHasMore = false
        return loaded
      }
    }
    if (token === this.rssLoadToken) this.rssHasMore = loaded.length > RSS_ARTICLE_PAGE_SIZE
    return loaded.length > RSS_ARTICLE_PAGE_SIZE ? loaded.slice(0, -1) : loaded
  }

  private async loadAggregateArticles(): Promise<void> {
    if (!this.isAggregateFeedView()) return
    const token: number = ++this.rssLoadToken
    const readVersion = this.rssReadVersion
    this.rssLoadingMore = false
    try {
      const loaded: Array<RssArticle> = await DBHelper.queryAllFeedsArticlesPage(
        0, 0, RSS_ARTICLE_PAGE_SIZE + 1, this.rssFilter)
      if (this.isAggregateFeedView() && this.rssLoadToken === token) {
        const visible = await this.restoredRssWindow(loaded, token, 0)
        if (this.rssLoadToken !== token) return
        if (readVersion !== this.rssReadVersion) return this.loadAggregateArticles()
        this.articles = this.withRssReadPreviews(visible)
        if (visible.length > 0) this.loadErrorMessage = ''
        await this.checkRssSelection(token)
      }
      hilog.info(DOMAIN, TAG, `loadAggregateArticles: count=${loaded.length}`)
    } catch (e) {
      hilog.error(DOMAIN, TAG, `loadAggregateArticles failed: ${(e as Error).message}`)
      if (this.isAggregateFeedView() && this.rssLoadToken === token && !this.articles.length) {
        this.loadErrorMessage = (e as Error).message
        this.rssHasMore = false
      }
    }
  }

  private async loadArticles(feedId: number): Promise<void> {
    if (this.activeTabType !== 'feed' || this.selectedFeedId !== feedId || feedId <= 0) return
    const token: number = ++this.rssLoadToken
    const readVersion = this.rssReadVersion
    this.rssLoadingMore = false
    try {
      const loaded: Array<RssArticle> = await DBHelper.queryArticlesByFeedIdPage(
        feedId, 0, 0, RSS_ARTICLE_PAGE_SIZE + 1, this.rssFilter)
      if (this.selectedFeedId === feedId && this.rssLoadToken === token) {
        const visible = await this.restoredRssWindow(loaded, token, feedId)
        if (this.rssLoadToken !== token) return
        if (readVersion !== this.rssReadVersion) return this.loadArticles(feedId)
        this.articles = this.withRssReadPreviews(visible)
        if (visible.length > 0) this.loadErrorMessage = ''
        await this.checkRssSelection(token)
      }
      hilog.info(DOMAIN, TAG, `loadArticles: feedId=${feedId}, count=${loaded.length}`)
    } catch (e) {
      hilog.error(DOMAIN, TAG, `loadArticles failed: ${(e as Error).message}`)
      // A transient local read error must not replace an already displayed
      // page with an empty state. Never reuse rows of a different feed.
      if (this.selectedFeedId === feedId && this.rssLoadToken === token &&
        (!this.articles.length || this.articles.some((row: RssArticle) => row.feedId !== feedId))) {
        this.loadErrorMessage = (e as Error).message
        this.articles = []
        this.rssHasMore = false
      }
    }
  }

  private async loadMoreRssArticles(): Promise<void> {
    if (this.rssLoadingMore || !this.rssHasMore || this.articles.length === 0) return
    const aggregate = this.isAggregateFeedView()
    const feedId = this.selectedFeedId
    if (!aggregate && feedId <= 0) return
    const token = this.rssLoadToken
    this.rssLoadingMore = true
    try {
      // A refresh may replace the first page during a load-more query.
      // Keep the lock and retry from the current tail if the cursor moved.
      while (token === this.rssLoadToken && this.rssHasMore && this.articles.length > 0) {
        const last = this.articles[this.articles.length - 1]
        const version = this.rssReadVersion
        const rows = aggregate ?
          await DBHelper.queryAllFeedsArticlesPage(last.dateAdded, last.id, RSS_ARTICLE_PAGE_SIZE + 1, this.rssFilter) :
          await DBHelper.queryArticlesByFeedIdPage(feedId, last.dateAdded, last.id, RSS_ARTICLE_PAGE_SIZE + 1, this.rssFilter)
        if (token !== this.rssLoadToken || (aggregate ? !this.isAggregateFeedView() : this.selectedFeedId !== feedId)) return
        const tail = this.articles[this.articles.length - 1]
        if (!tail || tail.id !== last.id || tail.dateAdded !== last.dateAdded || version !== this.rssReadVersion) continue
        this.rssHasMore = rows.length > RSS_ARTICLE_PAGE_SIZE
        const page = this.rssHasMore ? rows.slice(0, RSS_ARTICLE_PAGE_SIZE) : rows
        this.articles = this.articles.concat(this.withRssReadPreviews(page))
        return
      }
    } catch (e) {
      hilog.error(DOMAIN, TAG, `loadMoreRssArticles failed: ${(e as Error).message}`)
    } finally {
      if (this.rssLoadToken === token) this.rssLoadingMore = false
    }
  }

  // ===== Article actions =====

  // Zotero-style delayed auto-read: selecting an article is not the same as
  // reading it. A short dwell timer marks the article read only when it is
  // STILL selected when the timer fires — quick click-through scanning does
  // not mark everything read.
  private articleReadTimerId: number = -1

  private clearArticleReadTimer(): void {
    this.readingArticleId = 0
    if (this.articleReadTimerId !== -1) {
      clearTimeout(this.articleReadTimerId)
      this.articleReadTimerId = -1
    }
  }

  private verifiedRssDetailToken: number = -1

  private rssReadingTarget(id: number): RssArticle | undefined {
    const listed = this.articles.find((item: RssArticle) => item.id === id)
    if (listed) return listed
    // A disappearing row alone is not sufficient proof of a valid detail.
    if (this.verifiedRssDetailToken >= 0 && this.verifiedRssDetailToken === this.rssLoadToken &&
      this.selectedArticle.id === id) return this.selectedArticle
    return undefined
  }

  private rssObscured(): boolean {
    return this.rssInBackground || this.rssDrawer || (this.isNarrowLayout && this.isLeftOpen) ||
      this.rssReadPanel || this.feedManagerOpen || this.showSettings || this.showCloudSync || this.showInitialStorage ||
      this.showCitationDialog || this.showBibRules || this.rssCloudBlock || this.rssTransferBlock || this.assistantOpen
  }

  private rssVisibilityChanged(): void {
    this.clearArticleReadTimer()
    if (this.rssObscured() || !this.isRightOpen || this.rightPaneMode !== 'detail' ||
      (this.activeTabType !== 'feed' && this.activeTabType !== 'subscription') ||
      this.rssManualUnread === this.selectedArticleId) return
    const target = this.rssReadingTarget(this.selectedArticleId)
    if (!target || target.isRead) return
    const view = this.feedViewToken
    const id = target.id
    // Give immediate visual feedback without committing a quick scan as a read.
    this.readingArticleId = id
    const timer = setTimeout((): void => {
      if (this.articleReadTimerId !== timer) return
      this.articleReadTimerId = -1
      if (this.selectedArticleId !== id || view !== this.feedViewToken || this.rssObscured() ||
        !this.isRightOpen || this.rightPaneMode !== 'detail' || this.rssManualUnread === id ||
        (this.activeTabType !== 'feed' && this.activeTabType !== 'subscription')) {
        this.readingArticleId = 0
        return
      }
      const row = this.rssReadingTarget(id)
      if (row && !row.isRead && row.feedId === target.feedId && row.dateAdded === target.dateAdded) {
        this.persistRssRead(row, true)
      } else this.readingArticleId = 0
    }, 1500)
    this.articleReadTimerId = timer
  }

  private async openArticleFeed(): Promise<void> {
    const article = this.selectedArticle
    const view = this.feedViewToken
    try {
      const feeds = await DBHelper.queryAllFeeds()
      if (!this.isRightOpen || this.feedViewToken !== view || this.selectedArticleId !== article.id) return
      const feed = feeds.find((source: RssFeed) => source.id === article.feedId)
      if (feed) TabManager.openTab(WorkspaceTab.feed(feed.id, feed.title))
      else this.showToast($r('app.string.empty_load_failed'))
    } catch (_) {
      this.showToast($r('app.string.empty_load_failed'))
    }
  }

  private reloadRssPage(): void {
    if (this.isAggregateFeedView()) this.loadAggregateArticles()
    else this.loadArticles(this.selectedFeedId)
  }

  private handleArticleClick(id: number): void {
    this.clearArticleReadTimer()
    this.verifiedRssDetailToken = -1
    const target = this.articles.find((row: RssArticle) => row.id === id)
    if (!target) return
    this.selectedArticleId = id
    this.selectedArticle = target.clone()
    this.rightPaneMode = 'detail'
    this.topDrawerSide = 'right'
    if (this.isNarrowLayout || this.rssDrawer) this.isLeftOpen = false
    this.rssDrawer = false
    this.rssManualUnread = 0
    this.isRightOpen = true
    this.rssVisibilityChanged()
  }

  private async persistRssRead(target: RssArticle, value: boolean): Promise<void> {
    const id = target.id
    const version = this.feedDataVersion
    // A delayed link action may repeat an automatic read. Deduplicate only
    // the latest intent so a quick read → unread → read keeps the last tap.
    if (this.rssRowWrites.has(this.rssRowKey(target)) && this.withRssReadPreview(target, false).isRead === value) return
    const operation = this.beginRssRead(target.feedId, target, value)
    if (this.readingArticleId === id && this.articleReadTimerId === -1) this.readingArticleId = 0
    let committed = false
    try {
      await DBHelper.updateArticleReadStatus(id, value)
      committed = true
      this.rssReadVersion++
    } catch (e) {
      this.showToast($r('app.string.msg_status_update_failed'))
    } finally {
      this.finishRssRead(operation, committed)
    }
    // Ordinary commits already have their final appearance. Reconcile only
    // when the underlying feed changed or the current filter excludes reads.
    if (version !== this.feedDataVersion) this.feedDataVersion++
    else if (committed && this.rssFilter === 1) this.reloadRssPage()
  }

  // Publish one new @StorageLink record even when an entire folder is read.
  private setFeedUnreadCount(changes: Map<string, number>): void {
    if (changes.size === 0) return
    const updated: Record<string, number> = {}
    for (const key of Object.keys(this.feedUnreadCounts)) updated[key] = this.feedUnreadCounts[key]
    changes.forEach((count: number, key: string) => { updated[key] = count })
    this.feedUnreadCounts = updated
  }

  // Each row/badge keeps its confirmed value at key 0, followed by pending
  // operations in click order. A failed write drops only its own contribution.
  private rssReadSequence: number = 0
  private readonly rssRowWrites: Map<string, Map<number, boolean>> = new Map<string, Map<number, boolean>>()
  private readonly rssBadgeWrites: Map<string, Map<number, number>> = new Map<string, Map<number, number>>()
  private readonly rssSingleKeys: Map<number, string> = new Map<number, string>()

  private rssRowKey(row: RssArticle): string {
    return row.feedId + ':' + row.id + ':' + row.dateAdded
  }

  private withRssReadPreview(row: RssArticle, fromStore: boolean): RssArticle {
    const writes = this.rssRowWrites.get(this.rssRowKey(row))
    if (!writes) return row
    if (fromStore) writes.set(0, row.isRead)
    let read = row.isRead
    writes.forEach((value: boolean) => { read = value })
    if (read === row.isRead) return row
    const updated = row.clone()
    updated.isRead = read
    return updated
  }

  private withRssReadPreviews(rows: RssArticle[], fromStore: boolean = true): RssArticle[] {
    if (!this.rssRowWrites.size) return rows
    let result = rows
    for (let i = 0; i < rows.length; i++) {
      const next = this.withRssReadPreview(rows[i], fromStore)
      if (next === rows[i]) continue
      if (result === rows) result = rows.slice()
      result[i] = next
    }
    return result
  }

  private publishRssReads(): void {
    if (!this.rssRowWrites.size) return
    const rows = this.withRssReadPreviews(this.articles, false)
    if (rows !== this.articles) this.articles = rows
    if (this.selectedArticleId > 0) {
      const detail = this.withRssReadPreview(this.selectedArticle, false)
      if (detail !== this.selectedArticle) this.selectedArticle = detail
    }
  }

  private queueRssBadge(key: string, operation: number, delta: number): void {
    const changes = this.rssBadgeWrites.get(key) ?? new Map<number, number>()
    if (!changes.size) changes.set(0, this.feedUnreadCounts[key] ?? 0)
    changes.set(operation, delta)
    this.rssBadgeWrites.set(key, changes)
  }

  private nextRssBadge(count: number, operation: number, delta: number, omit: number = -1): number {
    if (delta === 0) return 0
    // A read followed by an explicit unread changes the count only once
    // if the first write fails. Replay from that row's confirmed state.
    const key = this.rssSingleKeys.get(operation)
    const writes = key ? this.rssRowWrites.get(key) : undefined
    if (writes) {
      let previous = writes.get(0)
      writes.forEach((read: boolean, id: number) => {
        if (id < operation && id !== omit) previous = read
      })
      if (previous === writes.get(operation)) return count
    }
    return Math.max(0, count + delta)
  }

  private rssBadgeValue(changes: Map<number, number>, omit: number = -1): number {
    let count = changes.get(0) ?? 0
    changes.forEach((delta: number, id: number) => {
      if (id !== 0 && id !== omit) count = this.nextRssBadge(count, id, delta, omit)
    })
    return count
  }

  private beginRssRead(feedId: number, target: RssArticle | null, value: boolean): number {
    const operation = ++this.rssReadSequence
    this.rssPendingReadCount = (this.rssPendingReadCount ?? 0) + 1
    const include = (row: RssArticle): void => {
      if (feedId > 0 && row.feedId !== feedId) return
      const key = this.rssRowKey(row)
      const writes = this.rssRowWrites.get(key) ?? new Map<number, boolean>()
      if (!writes.size && row.isRead === value) return
      if (!writes.size) writes.set(0, row.isRead)
      writes.set(operation, value)
      this.rssRowWrites.set(key, writes)
    }
    if (target) {
      include(target)
      this.rssSingleKeys.set(operation, this.rssRowKey(target))
      if (target.isRead !== value) {
        if (value) this.decrementUnreadCount(target.feedId, operation)
        else this.queueRssBadge('feed_' + target.feedId, operation, 1)
      }
    } else {
      // Snapshot visible identities, never an entire feed predicate. Articles
      // received after this click must stay unread on a concurrent reload.
      for (const row of this.articles ?? []) include(row)
      if (this.selectedArticleId > 0) include(this.selectedArticle)
      const keys = feedId > 0 ? ['feed_' + feedId] : Object.keys(this.feedUnreadCounts)
      for (const key of keys) this.queueRssBadge(key, operation, 0)
    }
    this.publishRssReads()
    const counts = new Map<string, number>()
    this.rssBadgeWrites.forEach((changes: Map<number, number>, key: string) => {
      if (changes.has(operation)) counts.set(key, this.rssBadgeValue(changes))
    })
    this.setFeedUnreadCount(counts)
    return operation
  }

  private finishRssRead(operation: number, committed: boolean): void {
    const counts = new Map<string, number>()
    this.rssBadgeWrites.forEach((changes: Map<number, number>, key: string) => {
      const delta = changes.get(operation)
      if (delta === undefined) return
      if (committed) changes.set(0, this.nextRssBadge(changes.get(0) ?? 0, operation, delta))
      else if (this.feedUnreadCounts[key] === this.rssBadgeValue(changes)) {
        counts.set(key, this.rssBadgeValue(changes, operation))
      }
      changes.delete(operation)
      if (changes.size === 1) this.rssBadgeWrites.delete(key)
    })
    this.rssSingleKeys.delete(operation)
    this.rssRowWrites.forEach((writes: Map<number, boolean>) => {
      const value = writes.get(operation)
      if (value === undefined) return
      if (committed) writes.set(0, value)
      writes.delete(operation)
    })
    if (!committed) this.publishRssReads()
    this.rssRowWrites.forEach((writes: Map<number, boolean>, key: string) => {
      if (writes.size === 1) this.rssRowWrites.delete(key)
    })
    this.setFeedUnreadCount(counts)
    this.rssPendingReadCount--
  }

  private decrementUnreadCount(feedId: number, operation: number): void {
    const key = 'feed_' + feedId
    // An unknown badge is still loading and must not be advertised as zero.
    if (this.feedUnreadCounts[key] !== undefined) this.queueRssBadge(key, operation, -1)
  }


  private async handleArticleDoubleClick(id: number): Promise<void> {
    const target = this.articles.find((row: RssArticle) => row.id === id)
    if (!target) return
    const url = target.pdfLink || target.link
    if (!url) {
      this.handleArticleClick(id)
      return
    }
    await this.openRssLink(target, url, target.title)
  }

  private async openRssLink(target: RssArticle, url: string, title: string): Promise<void> {
    if (!url || !this.openUrl(url, title)) return
    this.clearArticleReadTimer()
    if (!target.isRead) await this.persistRssRead(target, true)
  }

  private readonly rssBulkRequests: Map<number, number> = new Map<number, number>()

  private async requestMarkFeedRead(feedId: number): Promise<void> {
    if (!Number.isSafeInteger(feedId) || feedId < 0) return
    const version = this.feedDataVersion
    if (this.rssBulkRequests.get(feedId) === version) return
    this.rssBulkRequests.set(feedId, version)
    try {
      await this.markAllRead(feedId)
      this.showToast(feedId === 0 ? $r('app.string.rss_all_read_done') : $r('app.string.rss_feed_read_done'))
    } catch (e) {
      this.showToast($r('app.string.msg_status_update_failed'))
    } finally {
      if (this.rssBulkRequests.get(feedId) === version) this.rssBulkRequests.delete(feedId)
    }
  }

  // Only the subscriptions root targets all feeds (0). A menu on an unselected
  // feed must never follow a later selection or the currently displayed tab.
  private async markAllRead(feedId: number = this.isAggregateFeedView() ? 0 : (this.selectedFeedId || -1)): Promise<void> {
    if (!Number.isSafeInteger(feedId) || feedId < 0) return
    const version = this.feedDataVersion
    const view = this.feedViewToken
    const token = this.rssLoadToken
    const size = this.articles?.length
    const operation = this.beginRssRead(feedId, null, true)
    if (this.selectedArticleId > 0 && (feedId === 0 || this.selectedArticle.feedId === feedId)) {
      this.rssManualUnread = 0
      if (this.readingArticleId > 0) this.clearArticleReadTimer()
    }
    let committed = false
    try {
      if (feedId === 0) await DBHelper.markAllRssArticlesRead()
      else await DBHelper.markAllReadByFeedId(feedId)
      committed = true
      this.rssReadVersion++
    } finally {
      this.finishRssRead(operation, committed)
    }
    // Rows fetched on another page while the write was pending were not
    // part of the UI snapshot. Ask the store rather than blanket-marking them.
    if (version !== this.feedDataVersion || view !== this.feedViewToken) this.feedDataVersion++
    else if (token !== this.rssLoadToken || size !== this.articles?.length || this.rssFilter === 1) this.reloadRssPage()
  }

  // ===== Other actions =====

  private markSingleArticleRead(id: number): void {
    if (this.selectedArticleId === id) {
      this.clearArticleReadTimer()
      this.rssManualUnread = id
    }
    const target = this.articles.find((row: RssArticle) => row.id === id) ??
      (this.selectedArticleId === id ? this.selectedArticle : null)
    if (target) this.persistRssRead(target, !target.isRead)
  }

  private viewArticleOnline(id: number): void {
    this.handleArticleDoubleClick(id)
  }

  private openUrl(url: string, title: string, sourceArticleId: number = 0, expectedDoi?: string): boolean {
    // Route into the browser multi-tab session: ensure the websites workspace
    // context is open (switching into it when the browser is not active),
    // then open/activate a browser tab for the URL. Same-URL tabs are
    // activated instead of duplicated (BrowserTabManager.activateOrOpen).
    const currentContext: WorkspaceTab = TabManager.getCurrentContext()
    const activeTab: WorkspaceTab | null = TabManager.getActiveTab()
    if (currentContext.type !== 'websites') {
      TabManager.openTab(WorkspaceTab.websites())
    } else if (activeTab !== null && activeTab.type === 'pdf') {
      TabManager.switchToContext()
    }
    if (BrowserTabManager.activateOrOpen(url, title)) {
      BrowserTabManager.setDownloadSource(BrowserTabManager.getActiveTabId(), sourceArticleId, expectedDoi)
      if (sourceArticleId > 0) {
        DBHelper.recordArticleVisit(sourceArticleId).catch((error: Error) => {
          hilog.warn(DOMAIN, TAG, 'Cannot record online reading: ' + error.message)
        })
      }
      return true
    }
    return false
  }

  private handleThemeModeChange(mode: number): void {
    // mode: 0=dark, 1=light, 2=auto
    this.currentColorMode = mode
    const schemeId = AppStorage.get<string>('currentColorScheme') ?? DEFAULT_SCHEME_ID
    const initialDark = resolveIsDark(mode)
    applyThemeToAppStorage(schemeId, initialDark)

    const context: common.UIAbilityContext | undefined =
      AppStorage.get<common.UIAbilityContext>('abilityContext')
    if (context !== undefined) {
      try {
        const colorModes: Array<ConfigurationConstant.ColorMode> = [
          ConfigurationConstant.ColorMode.COLOR_MODE_DARK,
          ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT,
          ConfigurationConstant.ColorMode.COLOR_MODE_NOT_SET,
        ]
        context.getApplicationContext().setColorMode(colorModes[mode])
        // Configuration callbacks may arrive before context.config is updated.
        // Only use the context again if it actually changed during this call.
        if (mode === 2) {
          const dark = resolveIsDark(mode)
          if (dark !== initialDark && dark !== AppStorage.get<boolean>('themeIsDark')) {
            applyThemeToAppStorage(schemeId, dark)
          }
        }
      } catch (e) {
        hilog.error(DOMAIN, TAG, 'handleThemeModeChange failed: %{public}s', (e as Error).message)
      }
    }

    // Show confirmation message
    const modeLabels: Resource[] = [
      $r('app.string.theme_dark'),
      $r('app.string.theme_light'),
      $r('app.string.theme_follow_system')
    ]
    const modeLabel: string = I18nUtil.getString(this.getUIContext().getHostContext() as Context, modeLabels[mode].id)
    this.showToast(I18nUtil.format(this.getUIContext().getHostContext() as Context, $r('app.string.msg_theme_changed').id, modeLabel))
  }

  private async refreshCurrentFeed(forceAll: boolean = false, previous?: Map<number, string>): Promise<void> {
    let completed: Map<number, string> | undefined = previous
    while (this.isRefreshing) {
      if (!forceAll || !this.feedRefreshPass) return
      // Another manual request can start during the final cache check.
      // Wait for that pass too, preserving successful bodies from both.
      const full: boolean = this.refreshingAllFull
      const current: Map<number, string> | undefined = this.feedDownloads
      await this.feedRefreshPass
      if (full) return
      if (current) {
        if (!completed) completed = new Map<number, string>()
        const merged: Map<number, string> = completed
        current.forEach((key: string, id: number): void => { merged.set(id, key) })
      }
    }
    this.refreshingAllFull = forceAll
    const pass: Promise<void> = this.runFeedRefresh(forceAll, completed)
    this.feedRefreshPass = pass
    try {
      await pass
    } finally {
      if (this.feedRefreshPass === pass) this.feedRefreshPass = undefined
    }
  }

  private async runFeedRefresh(forceAll: boolean, completed?: Map<number, string>): Promise<void> {
    const canStart = (): boolean => !this.pageDisposed && !this.rssInBackground
    if (!canStart()) return
    this.feedRefreshToken++
    if (forceAll || this.isAggregateFeedView()) {
      // Aggregate refresh: sync every feed, then reload the mixed list.
      // The feedDataVersion bump also refreshes the sidebar unread badges.
      this.isRefreshing = true
      this.loadErrorMessage = ''
      try {
        const parser: RssParser = new RssParser()
        this.feedDownloads = completed ?? new Map<number, string>()
        await parser.syncAllFeeds(this.feedDownloads, forceAll,
          (feed: RssFeed): void => this.clearManualRssRetry(feed), canStart)
        this.feedDataVersion++
        if (this.isAggregateFeedView()) await this.loadAggregateArticles()
      } catch (e) {
        const errMsg: string = (e as Error).message
        hilog.error(DOMAIN, TAG, `Aggregate refresh failed: ${errMsg}`)
        if (this.isAggregateFeedView()) this.loadErrorMessage = errMsg
      } finally {
        await this.finishFeedRefresh()
      }
      return
    }
    if (this.selectedFeedId === 0) {
      return
    }
    const requestedFeedId: number = this.selectedFeedId
    let requestedKey: string = ''
    let inserted: number | undefined = undefined
    // A sidebar refresh may join this single request before it completes.
    // Keep the same map through a deferred fetch or a URL replacement.
    const downloads: Map<number, string> = completed ?? new Map<number, string>()
    this.feedDownloads = downloads
    this.refreshingFeedId = requestedFeedId
    this.isRefreshing = true
    this.loadErrorMessage = ''
    try {
      const feeds: Array<RssFeed> = await DBHelper.queryAllFeeds()
      if (!canStart()) return
      let targetFeed: RssFeed = new RssFeed()
      for (let i = 0; i < feeds.length; i++) {
        if (feeds[i].id === requestedFeedId) {
          targetFeed = feeds[i]
          break
        }
      }
      if (targetFeed.id === 0) { this.showToast($r('app.string.msg_subscription_not_found')); return }
      requestedKey = RssParser.downloadKey(targetFeed)
      const parser: RssParser = new RssParser()
      // Manual refresh always downloads the full feed: conditional-request
      // validators can be answered 304 by a stale CDN edge even when the
      // origin has newer items, which would leave the list empty.
      inserted = await parser.syncFeed(targetFeed, true, canStart)
      if (canStart()) {
        this.clearManualRssRetry(targetFeed)
        if (!targetFeed.notModifiedStreak) downloads.set(requestedFeedId, requestedKey)
      }
      const expired = await DBHelper.cleanupExpiredArticles(targetFeed.id, targetFeed.unreadRetentionDays,
        targetFeed.readRetentionDays, 'read')
      if (inserted > 0 || expired) {
        // Removing expired articles also changes the list and unread count.
        this.feedDataVersion++
      }
      if (this.activeTabType === 'feed' && this.selectedFeedId === requestedFeedId) {
        await this.loadArticles(requestedFeedId)
      }
    } catch (e) {
      const errMsg: string = (e as Error).message
      hilog.error(DOMAIN, TAG, `Refresh failed: ${errMsg}`)
      const committed: number | undefined = inserted ?? RssParser.insertedBeforeFailure(e as Error)
      if (committed !== undefined) {
        if (committed > 0) this.feedDataVersion++
        await this.loadArticles(requestedFeedId)
      }
      if (this.activeTabType === 'feed' && this.selectedFeedId === requestedFeedId) {
        // ArticleTable's error panel replaces the list. Keep usable cached
        // rows visible even on a later refresh where every good row is a duplicate.
        if (this.articles.length > 0) this.showToast(errMsg)
        else this.loadErrorMessage = errMsg
      }
    } finally {
      await this.finishFeedRefresh(requestedFeedId, requestedKey)
    }
  }

  private async finishFeedRefresh(requestedId: number = 0, requestedKey: string = ''): Promise<void> {
    const sameFeed: boolean = requestedId > 0 && this.selectedFeedId === requestedId && !!requestedKey
    const pending: number = sameFeed ? this.feedViewToken : this.pendingEmptyFeedView
    const downloads: Map<number, string> | undefined = this.feedDownloads
    this.feedDownloads = undefined
    this.pendingEmptyFeedView = 0
    this.refreshingFeedId = 0
    this.isRefreshing = false
    // A previous query or an aggregate refresh may have populated the cache.
    // Only the still-visible empty feed should make a follow-up request.
    const feedId: number = this.selectedFeedId
    if ((sameFeed || pending > 0) && pending === this.feedViewToken && this.activeTabType === 'feed' && feedId > 0 &&
      this.articles.length === 0) {
      // Another refresh can start and finish while this cache read is waiting.
      const refresh: number = this.feedRefreshToken
      if (!sameFeed) await this.loadArticles(feedId)
      // The settings dialog can change the URL after the initial cache
      // query. Compare with the subscription that is visible now.
      if ((sameFeed || downloads?.has(feedId)) && this.articles.length === 0) {
        try {
          const feeds: RssFeed[] = await DBHelper.queryAllFeeds()
          const current: RssFeed | undefined = feeds.find((feed: RssFeed): boolean => feed.id === feedId)
          if (!current || RssParser.downloadKey(current) === (sameFeed ? requestedKey : downloads?.get(feedId))) return
        } catch (e) {
          hilog.warn(DOMAIN, TAG, 'Cannot recheck feed URL: ' + (e as Error).message)
          return
        }
      }
      if (!this.pageDisposed && !this.rssInBackground && pending === this.feedViewToken &&
        this.activeTabType === 'feed' && this.selectedFeedId === feedId &&
        this.articles.length === 0 && !this.isRefreshing && refresh === this.feedRefreshToken) {
        await this.refreshCurrentFeed(false, downloads)
      }
    }
  }

  private clearManualRssRetry(feed: RssFeed): void {
    // A delayed success from an old URL must not cancel the new feed's retry.
    if (this.rssRetryGeneration?.get(feed.id) !== RssParser.downloadKey(feed)) return
    this.rssFailCount.delete(feed.id)
    this.rssRetryNotBefore.delete(feed.id)
    this.rssRetryGeneration?.delete(feed.id)
  }

  private async autoRefresh(onOpen: boolean = false, onlyFeedId: number = 0, merged: boolean = false): Promise<void> {
    if (merged) this.rssMergePending = true
    if (this.pageDisposed || this.rssInBackground) return
    const fullPass: boolean = onlyFeedId === 0 && !merged
    if (fullPass && this.autoRefreshRunning) {
      if (onOpen) this.rssRefreshQueued = true
      return
    }
    // A slow origin must not hold the next visible feed behind an entire
    // timer pass. Bound rapid switching and retain only the latest focus.
    if (onlyFeedId > 0) {
      if (this.rssFocusedChecks >= 2) {
        this.rssNextFocus = onlyFeedId
        return
      }
      this.rssFocusedChecks = (this.rssFocusedChecks ?? 0) + 1
    }
    if (fullPass) this.autoRefreshRunning = true
    // A focused fetch can finish while the same source is still queued
    // behind a slow timer worker. Share claims only among overlapping passes.
    const downloads: Map<number, string> = this.rssActiveDownloads ?? new Map<number, string>()
    const passes: Set<Map<number, string>> = this.rssPassClaims ?? new Set<Map<number, string>>()
    this.rssActiveDownloads = downloads
    this.rssPassClaims = passes
    const claimed: Map<number, string> = new Map<number, string>(downloads)
    passes.add(claimed)
    let publishTimer: number = -1
    try {
      const version: number = this.feedDataVersion
      const feeds: Array<RssFeed> = await DBHelper.queryAllFeeds()
      if (this.pageDisposed || this.rssInBackground) return
      if (this.rssMergePending && version === this.feedDataVersion && this.tabRestored && onlyFeedId === 0) {
        this.rssMergePending = false
        this.feedCount = feeds.length
        const context = TabManager.getCurrentContext()
        if (context.type === 'feed') {
          const id: number = Number(context.id.substring(5))
          const current = feeds.find((feed: RssFeed): boolean => feed.id === id)
          if (id > 0 && !current) this.finishFeedChanges([id], false)
          else if (current?.title) TabManager.updateTabLabel(context.id, current.title)
        }
      }
      const now: number = Date.now()
      const parser: RssParser = new RssParser()
      // Due feeds synced by a small worker pool: one slow feed (server
      // timing out) must not delay the rest or hold the pass past the next
      // timer tick.
      const due: Array<RssFeed> = []
      const retention: RssFeed[] = []
      const retries: Map<number, string> = this.rssRetryGeneration ?? new Map<number, string>()
      this.rssRetryGeneration = retries
      // Discard a failed request's delay when the ID now represents a
      // different URL or a newer registration of the same URL.
      const active: Map<number, string> = new Map<number, string>()
      for (const feed of feeds) active.set(feed.id, RssParser.downloadKey(feed))
      retries.forEach((key: string, id: number): void => {
        if (active.get(id) !== key) {
          this.rssFailCount.delete(id)
          this.rssRetryNotBefore.delete(id)
          retries.delete(id)
        }
      })
      for (let i = 0; i < feeds.length; i++) {
        const feed: RssFeed = feeds[i]
        if (onlyFeedId > 0 && onlyFeedId !== feed.id) continue
        // On-open passes use a short 10-minute minimum gap so a cold start
        // always fetches fresh content; the periodic timer honours each
        // feed's configured interval (default 60 min).
        const intervalMs: number = onOpen ?
          Math.min(10 * 60000, feed.refreshIntervalMinutes * 60000) :
          feed.refreshIntervalMinutes * 60000
        const retryNotBefore: number = this.rssRetryNotBefore.get(feed.id) ?? 0
        // An archive merge delivers subscriptions and read state, not an
        // instruction to download every already populated feed again.
        const fetchDue = intervalMs > 0 && (!merged || feed.lastSyncTime <= 0) &&
          (now - feed.lastSyncTime >= intervalMs || feed.lastSyncTime > now + 60000) && now >= retryNotBefore
        if (fetchDue && feed.id === this.selectedFeedId) due.unshift(feed)
        else if (fetchDue) due.push(feed)
        if (fetchDue || feed.readRetentionDays > 0 || feed.unreadRetentionDays > 0) retention.push(feed)
      }
      // Publish the first committed result without waiting on slow feeds.
      // Coalesce completions in the same burst and flush the final change.
      let lastPublished: number = 0
      let dirty: boolean = false
      const publish = (): void => {
        if (publishTimer !== -1) clearTimeout(publishTimer)
        publishTimer = -1
        if (this.pageDisposed) return
        dirty = false
        lastPublished = Date.now()
        this.feedDataVersion++
      }
      const changed = (): void => {
        dirty = true
        const elapsed = Date.now() - lastPublished
        if (!lastPublished || elapsed >= 250 || elapsed < 0) publish()
        else if (publishTimer === -1) publishTimer = setTimeout(publish, 250 - elapsed)
      }
      const expire = async (feed: RssFeed): Promise<boolean> => {
        try {
          return await DBHelper.cleanupExpiredArticles(feed.id, feed.unreadRetentionDays, feed.readRetentionDays, 'read')
        } catch (e) {
          // Retention failures retry on the next local pass. Do not mark
          // a successful network fetch as failed or lose its new rows.
          hilog.warn(DOMAIN, TAG, `RSS cleanup failed for ${feed.id}: ${(e as Error).message}`)
          return false
        }
      }
      const maintain = async (): Promise<void> => {
        for (const feed of retention) {
          if (this.pageDisposed || this.rssInBackground) return
          if (await expire(feed) === true) changed()
        }
      }
      let cursor: number = 0
      const worker = async (): Promise<void> => {
        while (!this.pageDisposed && !this.rssInBackground && cursor < due.length) {
          const feed: RssFeed = due[cursor]
          cursor++
          const key: string = RssParser.downloadKey(feed)
          if (claimed.get(feed.id) === key) continue
          passes.forEach((pass: Map<number, string>): void => { pass.set(feed.id, key) })
          downloads.set(feed.id, key)
          let inserted: number = 0
          let downloaded = false
          try {
            inserted = await parser.syncFeed(feed)
            if (downloads.get(feed.id) !== key) continue
            downloaded = inserted > 0 || !feed.notModifiedStreak
            if (this.activeTabType === 'feed' && this.selectedFeedId === feed.id) this.loadErrorMessage = ''
            this.rssFailCount.delete(feed.id)
            this.rssRetryNotBefore.delete(feed.id)
            retries.delete(feed.id)
          } catch (e) {
            if (downloads.get(feed.id) !== key) continue
            inserted = RssParser.insertedBeforeFailure(e as Error) ?? 0
            downloaded = inserted > 0
            // Exponential backoff: 2→4→…→60 min, so a dead or rate-limiting
            // server is probed gently instead of every timer tick.
            const failures: number = (this.rssFailCount.get(feed.id) ?? 0) + 1
            retries.set(feed.id, RssParser.downloadKey(feed))
            this.rssFailCount.set(feed.id, failures)
            const delayMs: number = Math.min(60 * 60000, 2 * 60000 * Math.pow(2, failures - 1))
            this.rssRetryNotBefore.set(feed.id, Date.now() + delayMs)
            hilog.error(DOMAIN, TAG, `Auto refresh feed ${feed.id} failed (${failures.toString()}x, ` +
              `retry in ${Math.round(delayMs / 60000).toString()}min): ${(e as Error).message}`)
          } finally {
            if (downloads.get(feed.id) === key) downloads.delete(feed.id)
          }
          // Newly delivered items can inherit an expired read from another device.
          if (inserted > 0) await expire(feed)
          if (downloaded) changed()
        }
      }
      const workers: Array<Promise<void>> = []
      for (let k = 0; k < Math.min(3, due.length); k++) {
        workers.push(worker())
      }
      // Local retention must progress even when every HTTP worker is waiting.
      workers.push(maintain())
      await Promise.all(workers)
      if (dirty) publish()
      // Once tabs have been restored, the version watcher owns the reload.
      if (lastPublished && !this.tabRestored && !this.pageDisposed && this.selectedFeedId > 0) {
        await this.loadArticles(this.selectedFeedId)
      }
      // RSS refresh must NOT drag the library cloud sync along: per the sync
      // model, only literature add/remove and manual syncs touch the cloud.
    } catch (e) {
      hilog.error(DOMAIN, TAG, `Auto refresh failed: ${(e as Error).message}`)
    } finally {
      if (publishTimer !== -1) clearTimeout(publishTimer)
      passes.delete(claimed)
      if (fullPass) {
        this.autoRefreshRunning = false
        if (this.rssRefreshQueued) {
          this.rssRefreshQueued = false
          this.autoRefresh(true)
        }
      } else if (onlyFeedId > 0) {
        this.rssFocusedChecks--
        const next: number = this.rssNextFocus
        this.rssNextFocus = 0
        if (next > 0 && this.selectedFeedId === next) this.autoRefresh(true, next)
      }
    }
  }

  // ===== Local article helpers =====

  private get isLibraryView(): boolean {
    const nodeId: string = (this.activeTabType === 'library' && this.activeTabId !== 'col_unfiled' &&
      this.activeTabId !== 'col_reading' && this.activeTabId !== 'col_recent' &&
      this.activeTabId !== 'col_trash') ? 'root_library' : this.activeTabId
    return nodeId === 'root_library' || nodeId === 'library' || nodeId === 'col_unfiled' ||
      nodeId === 'col_reading' || nodeId === 'col_recent' || nodeId === 'col_trash' ||
      nodeId.startsWith('col_')
  }

  private onRecentReadingChanged(): void {
    // A closing reader can commit after the first query. Only this view
    // needs to re-read the ordered list, using the existing load token.
    if (this.tabRestored && this.activeTabId === 'col_reading') this.loadLocalArticles(true, true)
  }

  private onLocalDataVersionChanged(): void {
    if (!this.tabRestored) return
    if (this.isLibraryView) this.loadLocalArticles(true, true)
    // Cloud merges and archive imports publish both versions in one turn.
    // The feed watcher already reloads the visible page in that case.
    const version: number = this.feedDataVersion
    const local: number = this.localDataVersion
    const token: number = this.rssLoadToken
    Promise.resolve().then((): void => {
      if (this.pageDisposed || local !== this.localDataVersion || !this.tabRestored) return
      if (version !== this.feedDataVersion) {
        if (this.rssRefreshStarted) this.autoRefresh(false, 0, true)
      } else if (token === this.rssLoadToken && (this.activeTabType === 'feed' || this.activeTabType === 'subscription')) {
        this.reloadRssPage()
      }
    })
    // The inspector owns a separate object. Re-read by ID even when the item
    // isn't in the current page/filter, or the user is reading a PDF.
    const ids: Set<number> = new Set<number>()
    if (this.selectedLocalArticleId > 0 && this.activeTabId !== 'col_trash') ids.add(this.selectedLocalArticleId)
    if (this.activeTabType === 'pdf' && this.activePdfArticleId > 0) ids.add(this.activePdfArticleId)
    for (const tab of TabManager.getPdfTabs()) ids.add(tab.articleId)
    ids.forEach((id: number): void => { this.refreshArticleSnapshot(id) })
  }

  private async onBibKeyVersionChanged(): Promise<void> {
    // The selected detail is a separate copy, including while reading a PDF.
    const libraryVersion: number = this.localDataVersion
    const version: number = this.bibKeyVersion
    const id: number = this.selectedLocalArticleId
    const token: number = this.selectionToken
    try {
      if (id > 0) {
        const item: LiteratureItem | null = await DBHelper.queryActiveLiteratureItemById(id)
        if (item && this.selectedLocalArticleId === id && this.selectionToken === token &&
          this.localDataVersion === libraryVersion && this.bibKeyVersion === version && item.dateModified >= this.selectedLocalArticle.dateModified) {
          this.selectedLocalArticle = item
        }
      }
    } catch (_) {
      hilog.warn(DOMAIN, TAG, 'Unable to refresh the selected BibKey')
    }
    const context = AppStorage.get<common.UIAbilityContext>('abilityContext')
    if (!context || version !== this.bibKeyVersion) return
    try {
      if (await StorageService.syncLibraryStructure(context)) return
    } catch (_) {
      hilog.warn(DOMAIN, TAG, 'Metadata refresh failed after changing BibKeys')
    }
    this.showToast($r('app.string.msg_category_deleted_sync_failed'))
  }

  private onPendingSmartImport(): void {
    if (this.pageDisposed || this.playLaunchSignature || this.rssInBackground || this.showInitialStorage || this.tabRestored === false ||
      this.workspaceMounted === false || this.pendingSmartImport.length === 0) {
      return
    }
    const data: string = this.pendingSmartImport
    this.importRequest++
    try {
      this.openLibraryImport(data)
      if (this.pendingSmartImport === data) this.pendingSmartImport = ''
    } catch (_) {
      // Leave the request queued for the next visible window.
      hilog.warn(DOMAIN, TAG, 'Shared import deferred until the window is ready')
    }
  }

  private openLibraryImport(data: string): void {
    AppStorage.setOrCreate<string>('smartImportDoi', data)
    AppStorage.setOrCreate<number>('smartImportCollectionId', this.getCurrentCollectionId())
    this.smartImportController = new CustomDialogController({
      builder: SmartImportDialog({
        onImported: (articleId: number): void => {
          this.handleSmartImported(articleId)
        }
      }),
      alignment: this.ui.compactWindow ? DialogAlignment.Bottom : DialogAlignment.Center,
      customStyle: true
    })
    this.smartImportController.open()
  }

  private onHelpGuideRequested(): void {
    if (this.openHelpGuideTrigger <= 0) {
      return
    }
    if (this.helpRequestTimerId !== -1) clearTimeout(this.helpRequestTimerId)
    this.helpRequestTimerId = setTimeout(() => {
      this.helpRequestTimerId = -1
      this.openHelpGuide()
    }, 80)
  }

  private manageFeeds(editId: number = 0): void {
    if (this.feedManagerOpen) return
    this.feedManagerEditId = editId
    this.feedManagerOpen = true
    try {
      this.feedManagerController.open()
    } catch (_) {
      this.feedManagerOpen = false
      this.showToast(PreferencesUtil.isAppLanguageZh() ? '无法打开订阅管理，请重试。' : 'Could not open feed settings.')
    }
  }

  private feedsSaved(plan: FeedManagementPlan, added: number): void {
    if (!plan.dataChanged) {
      // Moving a sidebar row must not reload the time-ordered article page.
      this.requestUi('feedOrderVersion')
      return
    }
    if (this.feedCount === 0 && this.isAggregateFeedView()) {
      const context = AppStorage.get<common.UIAbilityContext>('abilityContext')
      if (context) this.selectedFeedTitle = I18nUtil.getString(context, $r('app.string.nav_all_subscriptions').id)
    }
    this.feedCount = plan.order.length
    if (added > 0) this.newlyAddedFeedId = added
    for (const feed of plan.edits) {
      if (feed.id <= 0) continue
      if (plan.expected.some((old: RssFeed) => old.id === feed.id && old.url !== feed.url)) {
        // URL changes reuse the same numeric ID but retire its previous cache.
        this.articles = this.articles.filter((row: RssArticle) => row.feedId !== feed.id)
        if (this.selectedArticleId > 0 && this.selectedArticle.feedId === feed.id && this.rssView()) {
          this.clearArticleReadTimer()
          this.selectedArticleId = 0
          this.selectedArticle = new RssArticle()
          this.isRightOpen = false
        }
      }
      TabManager.updateTabLabel('feed_' + feed.id, feed.title || feed.url)
      if (feed.id === this.selectedFeedId) this.selectedFeedTitle = feed.title || feed.url
    }
    this.finishFeedChanges(plan.removed)
  }

  private finishFeedChanges(removed: number[], publish: boolean = true): void {
    const context = TabManager.getCurrentContext()
    if (context.type === 'feed' && removed.some((id: number) => context.id === 'feed_' + id)) {
      // Do not take an active document out of the foreground when its
      // background subscription is removed.
      TabManager.setContext(WorkspaceTab.subscription(), true)
      if (this.activeTabType === 'pdf') {
        this.selectedFeedId = 0
        PreferencesUtil.setSelectedNodeId('root_subscriptions')
        this.bumpSelectedNodeVersion()
      }
    }
    if (publish) this.feedDataVersion++
  }

  private onOpenAddFeedDialog(): void {
    if (this.openAddFeedDialog > 0) {
      this.addFeedController.open()
    }
  }

  private onOpenAddWebsite(): void {
    if (this.openAddWebsiteTrigger > 0) {
      this.addWebsiteController.open()
    }
  }

  private onOpenStorageSettings(): void {
    if (this.openStorageSettingsTrigger > 0) {
      this.openSettings(1)
    }
  }

  private handleSmartImported(articleId: number): void {
    this.localDataVersion++
    hilog.info(DOMAIN, TAG, `handleSmartImported: articleId=${articleId}, activeTabType=${this.activeTabType}`)
    if (articleId > 0) {
      // Only open the article detail in the right sidebar when the user is
      // in a library/collection view. When importing from a website tab,
      // the user's focus is on the browser — forcing the sidebar open is
      // disruptive and shifts the layout unexpectedly.
      if (this.activeTabType === 'library' || this.activeTabType === 'collection') {
        // An automatic import preview is not a user opening the paper.
        this.handleLocalArticleClick(articleId, false)
      }
    }
  }

  private async checkWebViewFallback(articleId: number, request: number, origin: BrowserImportRequest): Promise<void> {
    const tabId: string = origin.tabId
    const url: string = origin.url
    hilog.info(DOMAIN, TAG, `checkWebViewFallback: enter, articleId=${articleId}, activeTabType=${this.activeTabType}`)
    // A different tab may already be showing a different publisher's PDF.
    const article: LocalArticle | null = await DBHelper.queryLocalArticleById(articleId)
    if (article === null) {
      return
    }
    const existingAttachment: Attachment | null = await DBHelper.queryPrimaryAttachment(articleId)
    if (existingAttachment !== null) {
      // Verify the file actually exists — a stale DB row without a file
      // should not prevent us from re-acquiring the PDF.
      const attachContext: common.UIAbilityContext | undefined = AppStorage.get<common.UIAbilityContext>('abilityContext')
      let fileExists: boolean = false
      if (attachContext) {
        const resolvedPath: string = StorageService.resolveAttachmentPath(existingAttachment, attachContext)
        if (resolvedPath.length > 0) {
          try {
            fileExists = fs.accessSync(resolvedPath) && SmartImportService.hasCompletePdf(resolvedPath, existingAttachment)
          } catch (_e) {
            // File not accessible
          }
        }
      }
      if (fileExists) {
        hilog.info(DOMAIN, TAG, 'checkWebViewFallback: article already has a valid PDF attachment, skipping')
        return
      }
      hilog.info(DOMAIN, TAG, 'checkWebViewFallback: attachment row exists but file is missing, proceeding to re-acquire')
    }
    // Only bind a download when a request actually starts on the original page.
    if (request !== this.importRequest || this.activeTabType !== 'websites' ||
      tabId !== BrowserTabManager.getActiveTabId() || !BrowserTabManager.sameDocument(url, this.browserCurrentUrl) ||
      (origin.currentPage && !origin.currentPage())) return
    if (url.toLowerCase().indexOf('ncpssd') >= 0) {
      hilog.info(DOMAIN, TAG, 'checkWebViewFallback: NCPSSD page, triggering in-page download button')
      this.fetchPdfTrigger = BrowserTabManager.queuePdf(tabId, url, articleId, '', '', origin.expectedDoi ?? article.doi)
      return
    }

    if (!SmartImportService.needsWebViewFallback(article)) {
      hilog.info(DOMAIN, TAG, 'checkWebViewFallback: page is not eligible for PDF fallback, skipping')
      return
    }
    // Google Scholar: no PDF download attempt
    const isScholar: boolean = url.toLowerCase().indexOf('scholar.google') >= 0
    if (isScholar) {
      hilog.info(DOMAIN, TAG, 'checkWebViewFallback: Google Scholar URL, metadata only')
      return
    }
    // IEEE: extract PDF URL from stamp.jsp page
    const isIeee: boolean = IeeeService.isIeeeUrl(url)
    let pdfUrl: string = ''
    if (isIeee) {
      const arnumber: string = IeeeService.extractArnumber(url)
      if (arnumber.length > 0) {
        // If on stamp.jsp, try to extract PDF URL from page
        if (url.indexOf('stamp.jsp') >= 0) {
          // WebView is already on the stamp page, extract from there
          hilog.info(DOMAIN, TAG, `checkWebViewFallback: IEEE stamp.jsp, extracting PDF URL from page for arnumber=${arnumber}`)
        }
        // Build getPDF.jsp URL as fallback
        pdfUrl = IeeeService.buildGetPdfUrl(arnumber)
        hilog.info(DOMAIN, TAG, `checkWebViewFallback: IEEE PDF URL=${pdfUrl}`)
      }
    }
    // Both the page and the native fallback URL belong to this import.
    if (pdfUrl.length === 0) pdfUrl = origin.pdfUrl
    // If still no pdfUrl, skip PDF download — the current page URL is an HTML page, not a PDF.
    // Using it would download an HTML file instead of a PDF.
    if (pdfUrl.length === 0) {
      hilog.info(DOMAIN, TAG, 'checkWebViewFallback: no PDF URL available, skipping WebView fetch')
      return
    }
    const hexId: string = await StorageService.generateHexId()
    if (request !== this.importRequest || this.activeTabType !== 'websites' ||
      tabId !== BrowserTabManager.getActiveTabId() || !BrowserTabManager.sameDocument(url, this.browserCurrentUrl) ||
      (origin.currentPage && !origin.currentPage())) return
    this.fetchPdfTrigger = BrowserTabManager.queuePdf(tabId, url, articleId, pdfUrl, hexId,
      origin.expectedDoi ?? article.doi)
    hilog.info(DOMAIN, TAG,
      `checkWebViewFallback: triggering PDF fetch, trigger=${this.fetchPdfTrigger}, hexId=${hexId}`)
  }

  private async handleWebsiteImport(origin: BrowserImportRequest): Promise<number> {
    if (!origin.url) return 0
    // Closing ArkWeb can reject the in-flight JS call. If the delegate already
    // validated the PDF, retain it under the page captured at download start.
    if (origin.pageDownload && origin.detached && origin.fileReady && !origin.metadata) {
      const item: LiteratureItem = new LiteratureItem()
      item.link = origin.url
      item.title = origin.pageTitle || origin.url.split('?')[0]
      item.doi = SmartImportService.extractDoiFromUrl(origin.url)
      origin.expectedDoi = item.doi
      if (!item.doi) {
        const context: common.UIAbilityContext | undefined = AppStorage.get<common.UIAbilityContext>('abilityContext')
        if (!context) return 0
        const result: SmartImportResult = await SmartImportService.registerBrowserDownload(item, origin, context)
        if (result.articleId > 0) this.localDataVersion++
        if (result.errorMessage) this.showToast(result.errorMessage)
        return result.articleId
      }
      return DBHelper.insertLiteratureItem(item, (match: LiteratureItem): void => {
        origin.expectedDoi = match.doi
      })
    }
    // A late background download may still be stored, but cannot supersede
    // the live tab's request or start a fallback there.
    const foregroundPage = (): boolean => !origin.detached && this.activeTabType === 'websites' &&
      origin.tabId === BrowserTabManager.getActiveTabId() &&
      BrowserTabManager.sameDocument(origin.url, this.browserCurrentUrl)
    const foreground: boolean = foregroundPage()
    const request: number = foreground ? ++this.importRequest : -1
    const captureSession = async (): Promise<void> => {
      try {
        await BrowserImportRequest.bounded<void>(CookieManager.captureCookiesFromUrl(origin.url), 2500)
      } catch (_e) {
        hilog.warn(DOMAIN, TAG, 'Website cookie capture unavailable')
      }
    }
    if (origin.pageDownload) {
      await captureSession()
      const context: common.UIAbilityContext | undefined = AppStorage.get<common.UIAbilityContext>('abilityContext')
      if (!context) return 0
      // The dialog and the file completion share this exact operation. Neither
      // consumes the other's metadata or starts a competing native PDF fetch.
      origin.pending = SmartImportService.sharedWebsiteImport(origin, context)
    } else {
      origin.captureSession = captureSession
      origin.currentDialog = (): boolean => request === this.importRequest && foregroundPage()
    }
    if (request === this.importRequest && foregroundPage()) {
      AppStorage.setOrCreate<number>('smartImportCollectionId', this.getCurrentCollectionId())
      this.websiteImportController = new CustomDialogController({
        builder: SmartImportDialog({
          website: origin,
          onImported: (articleId: number, _hexId: string, fallback: boolean = false): void => {
            this.handleSmartImported(articleId)
            if (fallback && !origin.pageDownload && request === this.importRequest) {
              this.checkWebViewFallback(articleId, request, origin).catch((e: Error): void => {
                this.handlePdfFetchError(e.message)
              })
            }
          }
        }),
        alignment: this.importAlignment,
        customStyle: true
      })
      this.websiteImportController.open()
    }
    if (origin.pending === null) return 0
    const result: SmartImportResult = await origin.pending
    origin.expectedDoi = result.article.doi
    if (result.articleId > 0) {
      if (!origin.handledDownload) {
        AppStorage.setOrCreate<string>('browserPdfStatus', result.articleId.toString() + ':pending')
      }
      this.localDataVersion++
    }
    return result.articleId
  }

  private async handlePdfFetchComplete(filePath: string, hexId: string, articleId: number,
    request: BrowserImportRequest | null = null): Promise<void> {
    if (request) request.attaching = true
    try {
      await this.finishBrowserAttachment(filePath, hexId, articleId, request)
    } finally {
      if (request) request.attaching = false
    }
  }

  private async finishBrowserAttachment(filePath: string, hexId: string, articleId: number,
    request: BrowserImportRequest | null): Promise<void> {
    const context: common.UIAbilityContext | undefined = AppStorage.get<common.UIAbilityContext>('abilityContext')
    if (!context) return
    const staged: Attachment = request?.stagedAttachment ??
      SmartImportService.captureBrowserDownload(filePath, hexId, context)
    if (request) request.stagedAttachment = staged
    if (articleId <= 0 && request !== null && request.owner !== null) articleId = await request.owner
    if (request?.handledDownload) {
      if (articleId > 0) AppStorage.setOrCreate<string>('browserPdfStatus', articleId.toString() + ':' + request.savedHexId)
      return
    }
    if (filePath.length > 0 && articleId <= 0) {
      if (request?.timedOut) {
        // Keep validated bytes for recovery even when their page metadata
        // timed out. The cancelled owner cannot subsequently insert a row.
        const warning = await SmartImportService.recoverDownload(staged, context, request.expectedDoi, true)
        this.localDataVersion++
        if (warning) this.showToast(warning)
        return
      }
      if (SmartImportService.browserDownloadUnchanged(staged, context)) {
        StorageService.discardIncomingFile(filePath, context)
      }
      this.showToast($r('app.string.msg_pdf_download_needs_import'))
      return
    }
    if (filePath.length > 0 && articleId > 0) {
      try {
        const saved: string = await this.attachBrowserPdf(filePath, hexId, articleId, staged, request?.expectedDoi)
        if (request !== null) request.savedHexId = saved
        AppStorage.setOrCreate<string>('browserPdfStatus', articleId.toString() + ':' + saved)
      } catch (e) {
        AppStorage.setOrCreate<string>('browserPdfStatus', articleId.toString() + ':')
        throw new Error((e as Error).message)
      }
    }
  }

  private async publishBrowserPrimary(articleId: number, primary: Attachment, context: common.UIAbilityContext,
    expectedDoi: string): Promise<string> {
    const path: string = StorageService.resolveAttachmentPath(primary, context)
    if (!SmartImportService.hasCompletePdf(path, primary)) return ''
    if (!await SmartImportService.publishDownload(articleId, primary.id, context, expectedDoi)) {
      this.showToast($r('app.string.transfer_import_incomplete'))
      return ''
    }
    return primary.id
  }

  private async attachBrowserPdf(filePath: string, hexId: string, articleId: number,
    staged: Attachment, expectedDoi?: string): Promise<string> {
    const existingAttach: Attachment | null = await DBHelper.queryPrimaryAttachment(articleId)
    const context: common.UIAbilityContext | undefined = AppStorage.get<common.UIAbilityContext>('abilityContext')
    if (!context) return ''
    const validHexId: boolean = new RegExp('^[0-9a-fA-F]{8}$').test(hexId)
    const normalizedIncomingPath: string = filePath.replace(new RegExp('\\\\', 'g'), '/')
    if (!validHexId || normalizedIncomingPath.indexOf('Storage/' + hexId + '/') !== 0 ||
      staged.id !== hexId || staged.relativePath !== filePath) {
      if (staged.relativePath === filePath && SmartImportService.browserDownloadUnchanged(staged, context)) {
        StorageService.discardIncomingFile(filePath, context)
      }
      hilog.error(DOMAIN, TAG, 'handlePdfFetchComplete: attachment id/path mismatch')
      return ''
    }
    const article: LiteratureItem | null = await DBHelper.queryActiveLiteratureItemById(articleId)
    staged.itemId = articleId
    if (!SmartImportService.browserDownloadUnchanged(staged, context)) {
      const warning: string = await SmartImportService.recoverDownload(staged, context, expectedDoi, true)
      if (warning) {
        this.localDataVersion++
        this.showToast(warning)
      }
      return ''
    }
    if (article === null || (expectedDoi !== undefined && article.doi !== undefined &&
      DBHelper.importDoi(article.doi) !== DBHelper.importDoi(expectedDoi))) {
      StorageService.discardIncomingFile(filePath, context)
      return ''
    }
    // Another import may already have staged a primary. Publish it before
    // emitting a successful receipt for this browser request.
    if (existingAttach !== null) {
      const resolvedPath: string = StorageService.resolveAttachmentPath(existingAttach, context)
      let fileExists: boolean = false
      if (resolvedPath.length > 0) {
        try {
          fileExists = fs.accessSync(resolvedPath) && SmartImportService.hasCompletePdf(resolvedPath, existingAttach)
        } catch (_e) {
          // File not accessible
        }
      }
      if (fileExists) {
        if (existingAttach.id !== hexId) StorageService.discardIncomingFile(filePath, context)
        return this.publishBrowserPrimary(articleId, existingAttach, context, expectedDoi ?? article.doi)
      }
    }

    const attachment: Attachment = SmartImportService.nameBrowserDownload(staged, article.title, context)
    if (!SmartImportService.browserDownloadUnchanged(attachment, context)) {
      this.showToast(await SmartImportService.recoverDownload(attachment, context, expectedDoi, true))
      this.localDataVersion++
      return ''
    }
    const resolvedPath: string = StorageService.resolveIncomingFilePath(attachment.relativePath, context)
    try {
      const warning: string = await SmartImportService.commitDownloadedAttachment(
        attachment, existingAttach, context, expectedDoi ?? article.doi)
      if (warning) {
        this.localDataVersion++
        this.showToast(warning)
        return ''
      }
    } catch (e) {
      // A different request can commit while this one is still staging.
      // Never discard the winning file, even on a repeated completion.
      const winner: Attachment | null = await DBHelper.queryPrimaryAttachment(articleId)
      if (winner && winner.id === existingAttach?.id && winner.id !== attachment.id &&
        SmartImportService.hasCompletePdf(resolvedPath, attachment)) {
        try {
          // A denied lookup is not evidence that the old primary is missing.
          const oldPath: string = StorageService.resolveAttachmentPath(winner, context, true)
          if (oldPath) fs.statSync(oldPath)
        } catch (_unavailable) {
          // The old record is still authoritative. Keep the newly validated
          // download separately so the user can resolve the conflict.
          const warning: string = await SmartImportService.recoverDownload(
            attachment, context, expectedDoi ?? article.doi, true)
          this.localDataVersion++
          this.showToast('无法读取原附件，请检查存储权限。' + warning)
          return ''
        }
      }
      if (winner?.id !== attachment.id) {
        const warning: string = await SmartImportService.recoverDownload(
          attachment, context, expectedDoi ?? article.doi)
        if (warning) {
          this.localDataVersion++
          this.showToast(warning)
        }
      }
      if (winner && winner.id !== existingAttach?.id) {
        return this.publishBrowserPrimary(articleId, winner, context, expectedDoi ?? article.doi)
      }
      hilog.error(DOMAIN, TAG, `handlePdfFetchComplete: DB insert failed: ${(e as Error).message}`)
      return ''
    }
    const synced: boolean = await SmartImportService.publishDownload(articleId, attachment.id, context,
      expectedDoi ?? article.doi)
    if (!synced) this.showToast($r('app.string.transfer_import_incomplete'))
    this.localDataVersion++
    hilog.info(DOMAIN, TAG,
      `PDF Attachment created: itemId=${articleId}, hexId=${attachment.id}, relativePath=${filePath}`)
    return synced ? attachment.id : ''
  }

  private handlePdfFetchError(message: string): void {
    hilog.error(DOMAIN, TAG, `handlePdfFetchError: ${message}`)
    try {
       this.showToast($r('app.string.msg_pdf_download_failed_metadata_saved'))
    } catch (_e) {
    }
  }

  private async openContainingFolder(articleId: number): Promise<void> {
    try {
      const context: common.UIAbilityContext | undefined = AppStorage.get<common.UIAbilityContext>('abilityContext')
      if (!context) { return }

      const preferredFolderUri: string = await StorageService.getBrowsableItemFolderUri(
        articleId, this.getCurrentCollectionId()
      )
      if (preferredFolderUri.length > 0) {
        StorageService.openFolderInFileManager(preferredFolderUri, context)
        return
      }

      // Fall back to the canonical attachment directory.
      const attachment: Attachment | null = await DBHelper.queryPrimaryAttachment(articleId)
      if (attachment !== null) {
        const browsableFolderUri: string = StorageService.getBrowsableAttachmentFolderUri(attachment)
        if (browsableFolderUri.length > 0) {
          StorageService.openFolderInFileManager(browsableFolderUri, context)
          return
        }

        const resolvedPath: string = StorageService.resolveAttachmentPath(attachment, context)
        if (resolvedPath.length > 0) {
          StorageService.openFileWithSystem(resolvedPath, context)
          return
        }
        this.showToast($r('app.string.msg_no_local_attachment'))
        return
      }

      // Fallback: try legacy filePath
      const article: LocalArticle | null = await DBHelper.queryLocalArticleById(articleId)
      if (article !== null && article.filePath.length > 0) {
        const legacy: string = StorageService.resolveLegacyFilePath(article.filePath, context, '', false, articleId)
        if (legacy) {
          StorageService.openFileWithSystem(legacy, context)
          return
        }
      }

      hilog.warn(DOMAIN, TAG, 'openContainingFolder: no attachment or file found')
      this.showToast($r('app.string.msg_no_local_attachment'))
    } catch (e) {
      hilog.error(DOMAIN, TAG, `openContainingFolder failed: ${(e as Error).message}`)
    }
  }

  private cancelLocalSearch(): void {
    if (this.localSearchTimer !== -1) clearTimeout(this.localSearchTimer)
    this.localSearchTimer = -1
    this.localLoadToken++
    this.localLoadingMore = false
    this.localHasMore = false
  }

  private onLocalSearchChange(value: string): void {
    this.selectionToken++
    this.exportIntent++
    this.globalPreviewId = 0
    this.localSearchQuery = value
    if (this.selectedLocalArticleId > 0 && !this.visibleLibrarySelection()) this.clearLibrarySelection()
    // These views intentionally contain only the most recent 50 rows.
    if (this.activeTabId === 'col_recent' || this.activeTabId === 'col_reading') return
    this.cancelLocalSearch()
    if (value.trim().length === 0) {
      this.loadLocalArticles()
      return
    }
    this.localSearchTimer = setTimeout((): void => {
      this.localSearchTimer = -1
      this.loadLocalArticles()
    }, 200)
  }

  private async loadLocalArticles(reset: boolean = true, preservePages: boolean = false): Promise<void> {
    const previousMore = this.localHasMore
    if (!reset && (this.localLoadingMore || !this.localHasMore)) {
      return
    }
    if (reset) {
      this.localHasMore = false
    } else {
      this.localLoadingMore = true
    }
    const token: number = ++this.localLoadToken
    const nodeId: string = (this.activeTabType === 'library' && this.activeTabId !== 'col_unfiled' &&
      this.activeTabId !== 'col_reading' && this.activeTabId !== 'col_recent' &&
      this.activeTabId !== 'col_trash') ? 'root_library' : this.activeTabId
    let loaded: Array<LocalArticle> = []
    let title: ResourceStr = ''
    const targetSize = preservePages ? Math.max(LOCAL_ARTICLE_PAGE_SIZE, this.localArticles.length) :
      LOCAL_ARTICLE_PAGE_SIZE
    let cursor: LocalArticle | null = !reset && this.localArticles.length > 0 ?
      this.localArticles[this.localArticles.length - 1] : null
    let hasMore: boolean = false
    try {
      const yearOrder: number = this.localYearOrder ?? 0
      // Queries are capped in DBHelper. Walk the same keyset pages as normal
      // scrolling, then replace the list once, without flashing the first page.
      do {
        const beforeDateAdded: number = cursor === null ? 0 : cursor.dateAdded
        const beforeId: number = cursor === null ? 0 : cursor.id
        const queryLimit: number = Math.min(LOCAL_ARTICLE_PAGE_SIZE, targetSize - loaded.length) + 1
        let page: Array<LocalArticle> = []
        if ((this.localSearchQuery.trim().length > 0 || yearOrder !== 0) &&
          nodeId !== 'col_recent' && nodeId !== 'col_reading') {
          const collectionId: number = nodeId === 'col_unfiled' ? -1 : this.getCurrentCollectionId()
          page = await DBHelper.searchLibraryPage(
            this.localSearchQuery, collectionId, nodeId === 'col_trash', cursor, queryLimit, yearOrder)
          if (collectionId > 0) {
            const category: Collection | null = await DBHelper.queryCollectionById(collectionId)
            title = category !== null ? category.name : $r('app.string.nav_categories')
          } else {
            title = nodeId === 'col_trash' ? $r('app.string.nav_trash') :
              nodeId === 'col_unfiled' ? $r('app.string.nav_unfiled') : $r('app.string.nav_my_library')
          }
        } else if (nodeId === 'root_library' || nodeId === 'library') {
          page = await DBHelper.queryLiteratureItemsKeysetPage(beforeDateAdded, beforeId, queryLimit)
          title = $r('app.string.nav_my_library')
        } else if (nodeId === 'col_unfiled') {
          page = await DBHelper.queryUnfiledLiteratureItemsKeysetPage(beforeDateAdded, beforeId, queryLimit)
          title = $r('app.string.nav_unfiled')
        } else if (nodeId === 'col_reading') {
          page = await DBHelper.queryRecentlyReadArticles(50)
          title = $r('app.string.nav_recently_read')
        } else if (nodeId === 'col_recent') {
          page = await DBHelper.queryRecentLocalArticles(50)
          title = $r('app.string.nav_recently_added')
        } else if (nodeId === 'col_trash') {
          // Trash mutations delete rows while iterating; offset 0 stays stable and
          // the UI never keeps enough trash items resident to cause a deep scan.
          page = await DBHelper.queryTrashedLiteratureItemsPage(reset ? loaded.length : this.localArticles.length, queryLimit)
          title = $r('app.string.nav_trash')
        } else if (nodeId.startsWith('col_')) {
          const colId: number = parseInt(nodeId.substring(4))
          page = await DBHelper.queryLiteratureItemsByCollectionIdKeysetPage(
            colId, beforeDateAdded, beforeId, queryLimit)
          const col: Collection | null = await DBHelper.queryCollectionById(colId)
          title = col !== null ? col.name : $r('app.string.nav_categories')
        }
        if (token !== this.localLoadToken) return
        hasMore = nodeId !== 'col_reading' && nodeId !== 'col_recent' && page.length >= queryLimit
        if (hasMore) page.pop()
        for (const row of page) loaded.push(row)
        if (page.length === 0) break
        cursor = page[page.length - 1]
      } while (hasMore && loaded.length < targetSize)
      if (reset) {
        this.localArticles = loaded
      } else {
        this.localArticles = this.localArticles.concat(loaded)
      }
      this.localHasMore = hasMore
      this.localFeedTitle = title
      if (preservePages && this.activeTabType === 'collection' && typeof title === 'string') {
        TabManager.updateTabLabel(nodeId, title)
      }
      if (nodeId === 'col_trash') {
        this.selectedLocalArticleId = 0
        this.selectedLocalArticle = new LocalArticle()
        this.isRightOpen = false
      }
    } catch (e) {
      hilog.error(DOMAIN, TAG, `loadLocalArticles failed: ${(e as Error).message}`)
      if (reset && this.localLoadToken === token) {
        if (preservePages) this.localHasMore = previousMore
        else this.localArticles = []
      }
    } finally {
      if (token === this.localLoadToken) {
        this.localLoadingMore = false
      }
    }
  }

  private loadMoreLocalArticles(): void {
    this.loadLocalArticles(false)
  }

  private selectSearchResult(id: number): void {
    // Global results can be outside the current category, page, or even workspace.
    if (!this.isLibraryView || this.activeTabId === 'col_trash') {
      TabManager.setContext(WorkspaceTab.library())
    }
    this.handleLocalArticleClick(id, true, true)
  }

  private async handleLocalArticleClick(id: number, markRead: boolean = true, preview: boolean = false): Promise<void> {
    const token: number = ++this.selectionToken
    this.pendingLibrarySelection = token
    this.openingPaper = (this.openingPaper ?? 0) + 1
    this.exportIntent++
    try {
      let version = this.localDataVersion
      // A debounce or a cancelled page request can leave a deleted row on
      // screen. Resolve every selection from the active store by primary key.
      let article = await DBHelper.queryActiveLiteratureItemById(id)
      while (token === this.selectionToken && version !== this.localDataVersion) {
        version = this.localDataVersion
        article = await DBHelper.queryActiveLiteratureItemById(id)
      }
      if (token !== this.selectionToken) return
      if (article === null) {
        if (this.selectedLocalArticleId > 0) this.refreshArticleSnapshot(this.selectedLocalArticleId)
        this.showToast($r('app.string.empty_no_literature'))
        return
      }
      const unread: boolean = markRead && article.readStatus === ReadStatus.Unread
      if (unread) article.readStatus = ReadStatus.Reading
      this.selectedLocalArticle = article.clone()
      this.globalPreviewId = preview ? article.id : 0
      this.selectedLocalArticleId = article.id
      this.pendingLibrarySelection = 0
      this.rightPaneMode = 'detail'
      this.isRightOpen = true
      this.topDrawerSide = 'right'
      if (markRead) {
        try {
          // Keep a second tap or the next arrow key on the intended row.
          // The new order applies when the user returns to Recently Read.
          const keepOrder = this.activeTabId === 'col_reading' && !preview &&
            this.localArticles.some((row: LocalArticle): boolean => row.id === id)
          await DBHelper.recordArticleVisit(id, !keepOrder)
        } catch (e) {
          hilog.warn(DOMAIN, TAG, 'Cannot record detail reading: ' + (e as Error).message)
        }
      }
      if (unread) {
        await this.saveLocalReadStatus(id, ReadStatus.Reading, true)
      }
    } catch (e) {
      hilog.error(DOMAIN, TAG, `select article failed: ${(e as Error).message}`)
      this.localDataVersion++
    } finally {
      if (this.pendingLibrarySelection === token) this.pendingLibrarySelection = 0
    }
  }

  private async readableLocalPdf(path: string, expectedSize: number = 0): Promise<boolean> {
    if (!path) return false
    try {
      const size: number = (await fs.stat(path)).size
      return size > 100 && (size >= expectedSize || StorageService.hasPdfEnvelope(path))
    } catch (_unavailable) {
      return false
    }
  }

  private async handleLocalArticleDoubleClick(id: number): Promise<void> {
    this.openingPaper = (this.openingPaper ?? 0) + 1
    const request = this.openingPaper
    try {
      await this.resolvePaper(id, request)
    } catch (e) {
      if (request === this.openingPaper) this.showToast($r('app.string.msg_no_local_attachment'))
      hilog.warn(DOMAIN, TAG, 'Failed to resolve article: ' + (e as Error).message)
    }
  }

  private async resolvePaper(id: number, request: number): Promise<void> {
    const article: LiteratureItem | null = await DBHelper.queryLocalArticleById(id)
    if (request !== this.openingPaper) return
    if (article === null || article.deletedAt > 0) {
      this.showToast($r('app.string.empty_no_literature'))
      return
    }
    // Query the attachment at click time instead of trusting the cached list
    // flag. Zotero imports and manual attachment changes can update it later.
    const context: common.UIAbilityContext | undefined =
      AppStorage.get<common.UIAbilityContext>('abilityContext')
    const attachment: Attachment | null = await DBHelper.queryPrimaryAttachment(article.id)
    // Cloud sync carries metadata only, so a PDF exists if and only if this
    // device has the file. No local copy → pull it from the cloud mirror
    // (on-demand, the same content the other device uploaded); when the
    // cloud cannot provide it, fall back to the article's web page.
    let pdfPath: string = attachment !== null && context ?
      StorageService.resolveAttachmentPath(attachment, context) : ''
    const expectedSize: number = attachment?.fileSize ?? 0
    if (!await this.readableLocalPdf(pdfPath, expectedSize)) {
      // Restoring a reader tab uses the same local-first order.
      const legacy: string = article.filePath && context ?
        StorageService.resolveLegacyFilePath(article.filePath, context, attachment?.id ?? '', false, id) : ''
      let verified: boolean = await this.readableLocalPdf(legacy, expectedSize)
      if (verified && !attachment && (article.fileType === 'pdf-fragment' || article.fileType === 'pdf-fragment-known' ||
        /^Storage[\\/]/i.test(article.filePath) || article.title.startsWith('待恢复 - '))) {
        try {
          verified = !await ManualPdfImportService.isUnverifiedRecovery(article, legacy)
        } catch (_unavailable) {
          verified = false
        }
      }
      pdfPath = verified ? legacy : ''
    }
    if (request !== this.openingPaper) return
    if (pdfPath.length === 0 && context !== undefined) {
      hilog.info(DOMAIN, TAG, `handleLocalArticleDoubleClick: no local pdf for item=${id}, ` +
        `cloudConfigured=${PreferencesUtil.isCloudSyncConfigured()}`)
    }
    if (pdfPath.length === 0 && context !== undefined &&
      PreferencesUtil.isCloudSyncConfigured()) {
      if (CloudSyncService.isSyncInProgress()) {
        this.showToast($r('app.string.cloud_sync_busy'))
        return
      }
      this.showToast($r('app.string.msg_cloud_pdf_fetching'))
      try {
        pdfPath = await CloudSyncService.ensureItemPdfReady(article, context)
      } catch (e) {
        hilog.warn(DOMAIN, TAG, `cloud pdf pull failed: ${(e as Error).message}`)
      }
      hilog.info(DOMAIN, TAG, `handleLocalArticleDoubleClick: cloud pull ` +
        `result=${pdfPath.length > 0 ? 'ok' : 'empty'}`)
      if (pdfPath.length > 0) {
        article.hasPrimaryAttachment = true
        if (request === this.openingPaper) this.showToast($r('app.string.msg_cloud_pdf_pulled'))
        // Refresh the list so the row's PDF indicator appears immediately.
        this.localDataVersion++
      }
    }
    if (request !== this.openingPaper) return
    const valid = await DBHelper.queryLocalArticleById(id)
    if (request !== this.openingPaper) return
    if (!valid || valid.deletedAt > 0 || valid.dateAdded !== article.dateAdded) {
      this.showToast($r('app.string.empty_no_literature'))
      return
    }
    if (pdfPath.length > 0) {
      TabManager.openTab(WorkspaceTab.pdf(valid.id, valid.title))
    } else {
      const url: string = valid.link.length > 0 ? valid.link :
        (valid.doi.length > 0 ? 'https://doi.org/' + valid.doi : '')
      if (url.length > 0) {
        this.openUrl(url, valid.title, valid.id, valid.doi)
      } else {
        this.showToast($r('app.string.msg_no_local_attachment'))
        return
      }
    }
    if (valid.readStatus === ReadStatus.Unread) {
      await this.saveLocalReadStatus(id, ReadStatus.Reading, true)
    }
  }

  private statusReadRequests: Map<number, number> = new Map<number, number>()
  private statusReadSequence: number = 0

  private async saveLocalReadStatus(id: number, status: ReadStatus, onlyIfUnread: boolean): Promise<void> {
    await DBHelper.updateLiteratureReadStatus(id, status, onlyIfUnread)
    const version = this.localDataVersion
    const request = ++this.statusReadSequence
    this.statusReadRequests.set(id, request)
    try {
      const saved = await DBHelper.queryActiveLiteratureItemById(id)
      if (!saved || version !== this.localDataVersion || this.statusReadRequests.get(id) !== request) return
      // A late status response cannot replace a newer title or an attachment.
      // These two fields are the only ones updated by updateLiteratureReadStatus.
      const update = (item: LiteratureItem): void => {
        item.readStatus = saved.readStatus
        item.dateModified = Math.max(item.dateModified, saved.dateModified)
      }
      const row = this.localArticles.find((item: LiteratureItem): boolean => item.id === id)
      if (row) update(row)
      if (this.selectedLocalArticleId === id && this.selectedLocalArticle.id === id) update(this.selectedLocalArticle)
    } finally {
      if (this.statusReadRequests.get(id) === request) this.statusReadRequests.delete(id)
    }
  }

  private async markLocalArticleReadStatus(id: number, status: ReadStatus): Promise<void> {
    await this.saveLocalReadStatus(id, status, false)
  }

  private async deleteLocalArticle(id: number): Promise<void> {
    if (this.localMutationRunning) return
    this.localMutationRunning = true
    const context: common.UIAbilityContext | undefined = AppStorage.get<common.UIAbilityContext>('abilityContext')
    if (!context) {
      this.localMutationRunning = false
      return
    }
    try {
      const synced: boolean = await TrashService.moveToTrash(id, context, (): void => {
        // Recovery may have taken time. Patch only the current live list,
        // then let the version observer refill it with the current filters.
        if (this.isLibraryView && this.activeTabId !== 'col_trash') {
          this.localLoadToken++
          this.localLoadingMore = false
          this.localArticles = this.localArticles.filter((row: LocalArticle): boolean => row.id !== id)
        }
        if (this.activeTabId !== 'col_trash' && this.selectedLocalArticleId === id) {
          this.clearLibrarySelection()
        }
        TabManager.closeTab('pdf_' + id.toString())
        this.localDataVersion++
      })
      this.showToast(synced ? $r('app.string.msg_moved_to_trash') : $r('app.string.msg_moved_to_trash_external'))
    } catch (e) {
      hilog.error(DOMAIN, TAG, `moveToTrash failed: ${(e as Error).message}`)
      this.showToast($r('app.string.msg_move_to_trash_failed'))
    } finally {
      this.localMutationRunning = false
    }
  }

  private handleTrashArticleClick(id: number): void {
    this.selectedLocalArticleId = id
    this.isRightOpen = false
  }

  private async restoreTrashArticle(id: number): Promise<void> {
    if (this.localMutationRunning) return
    this.localMutationRunning = true
    const context: common.UIAbilityContext | undefined = AppStorage.get<common.UIAbilityContext>('abilityContext')
    if (!context) { this.localMutationRunning = false; return }
    try {
      const synced: boolean = await TrashService.restore(id, context)
      this.selectedLocalArticleId = 0
      this.selectedLocalArticle = new LocalArticle()
      this.localDataVersion++
      this.showToast(synced ? $r('app.string.msg_restored') : $r('app.string.msg_restored_external'))
    } catch (e) {
      this.localDataVersion++
      hilog.error(DOMAIN, TAG, `restoreTrashArticle failed: ${(e as Error).message}`)
      this.showToast($r('app.string.msg_restore_failed'))
    } finally {
      this.localMutationRunning = false
    }
  }

  private confirmPermanentDeleteTrashArticle(id: number): void {
    this.getUIContext().showAlertDialog({
      title: $r('app.string.dialog_permanent_delete_title'),
      message: I18nUtil.getString(this.getUIContext().getHostContext() as Context, $r('app.string.msg_permanent_delete_detail').id),
      primaryButton: { value: $r('app.string.btn_cancel'), action: () => {} },
      secondaryButton: {
        value: $r('app.string.btn_permanent_delete'),
        action: () => {
          this.permanentlyDeleteTrashArticle(id)
        }
      }
    })
  }

  private async permanentlyDeleteTrashArticle(id: number): Promise<void> {
    if (this.localMutationRunning) return
    this.localMutationRunning = true
    const context: common.UIAbilityContext | undefined = AppStorage.get<common.UIAbilityContext>('abilityContext')
    if (!context) {
      this.localMutationRunning = false
      return
    }
    try {
      const report: TrashCleanupResult = new TrashCleanupResult()
      const deleted: boolean = await TrashService.permanentlyDelete(id, context, true, undefined, report)
      if (!deleted) {
        this.showToast($r('app.string.msg_file_delete_later'))
        return
      }
      TabManager.closeTab('pdf_' + id.toString())
      this.selectedLocalArticleId = 0
      this.selectedLocalArticle = new LocalArticle()
      this.localDataVersion++
      this.showToast(report.pendingFiles > 0 ? $r('app.string.msg_delete_cleanup_pending') :
        $r('app.string.msg_permanent_deleted'))
    } catch (e) {
      hilog.error(DOMAIN, TAG, `permanentlyDeleteTrashArticle failed: ${(e as Error).message}`)
      this.showToast($r('app.string.msg_permanent_delete_failed'))
    } finally {
      this.localMutationRunning = false
    }
  }

  private confirmEmptyTrash(): void {
    this.getUIContext().showAlertDialog({
      title: $r('app.string.dialog_empty_trash_title'),
      message: I18nUtil.getString(this.getUIContext().getHostContext() as Context, $r('app.string.msg_empty_trash_detail').id),
      primaryButton: { value: $r('app.string.btn_cancel'), action: () => {} },
      secondaryButton: {
        value: $r('app.string.btn_empty_trash'),
        action: () => {
          this.emptyTrash()
        }
      }
    })
  }

  private async emptyTrash(): Promise<void> {
    if (this.localMutationRunning) return
    this.localMutationRunning = true
    const context: common.UIAbilityContext | undefined = AppStorage.get<common.UIAbilityContext>('abilityContext')
    if (!context) {
      this.localMutationRunning = false
      return
    }
    try {
      const result: TrashCleanupResult = await TrashService.emptyTrash(context)
      this.selectedLocalArticleId = 0
      this.selectedLocalArticle = new LocalArticle()
      this.localDataVersion++
      let message: string = I18nUtil.format(this.getUIContext().getHostContext() as Context, $r('app.string.deleted_permanently_count').id, result.deleted.toString())
      if (result.failed > 0) message += I18nUtil.format(context, $r('app.string.deleted_retained_count').id, result.failed.toString())
      if (result.pendingFiles > 0 || result.syncFailed) {
        message += I18nUtil.getString(context, $r('app.string.msg_delete_cleanup_incomplete').id)
      }
      this.showToast(message)
    } catch (e) {
      hilog.error(DOMAIN, TAG, `emptyTrash failed: ${(e as Error).message}`)
      this.showToast($r('app.string.msg_empty_trash_failed'))
    } finally {
      this.localMutationRunning = false
    }
  }

  private viewLocalArticleOnline(id: number): void {
    for (let i: number = 0; i < this.localArticles.length; i++) {
      if (this.localArticles[i].id === id) {
        const article: LocalArticle = this.localArticles[i]
        const url: string = article.link.length > 0 ? article.link :
          (article.doi.length > 0 ? 'https://doi.org/' + article.doi : '')
        if (url.length > 0) {
          this.openUrl(url, article.title, article.id, article.doi)
        } else {
          // Silent no-op reads as a broken button to users and reviewers:
          // always explain why nothing can be opened.
          this.showToast(I18nUtil.getString(this.getUIContext().getHostContext() as Context,
            $r('app.string.err_no_online_link').id))
        }
        break
      }
    }
  }

  private async handleLocalArticleUpdated(articleId: number = this.selectedLocalArticleId): Promise<void> {
    if (articleId <= 0) return
    // Update the visible record and title first. Directory projection may
    // involve external storage and must never block UI invalidation.
    const applied = await this.refreshArticleSnapshot(articleId, true)
    if (applied) this.localDataVersion++
    const context = AppStorage.get<common.UIAbilityContext>('abilityContext')
    if (!context) return
    try {
      if (await StorageService.syncLibraryStructure(context)) return
    } catch (_) {
      hilog.warn(DOMAIN, TAG, 'External metadata projection failed')
    }
    this.showToast($r('app.string.msg_category_deleted_sync_failed'))
  }

  private articleReadSequence: number = 0
  private articleReadRequests: Map<number, number> = new Map<number, number>()

  private async refreshArticleSnapshot(id: number, patchList: boolean = false): Promise<boolean> {
    const request = ++this.articleReadSequence
    this.articleReadRequests.set(id, request)
    const selection = this.selectionToken
    const version = this.localDataVersion
    try {
      const item = await DBHelper.queryLocalArticleById(id)
      if (this.articleReadRequests.get(id) !== request) return false
      if (version !== this.localDataVersion) {
        // Another record may have committed while this edit was being read.
        // The version observer refreshes open inspectors, but not off-screen rows.
        if (patchList) return await this.refreshArticleSnapshot(id, true)
        return false
      }
      const ownsPanel = selection === this.selectionToken &&
        (this.activeTabType === 'pdf' ? this.activePdfArticleId === id :
          this.activeTabId !== 'col_trash' && this.selectedLocalArticleId === id)
      if (item === null || item.deletedAt > 0) {
        if (ownsPanel) {
          this.selectedLocalArticleId = 0
          this.selectedLocalArticle = new LocalArticle()
          this.isRightOpen = false
        }
        TabManager.closeTab('pdf_' + id.toString())
        return true
      }
      if (ownsPanel) {
        this.selectedLocalArticle = item
        this.selectedLocalArticleId = id
      }
      if (patchList) {
        const index = this.localArticles.findIndex((row: LocalArticle): boolean => row.id === id)
        if (index >= 0) {
          const rows = this.localArticles.slice()
          rows[index] = item
          this.localArticles = rows
        }
      }
      TabManager.updateTabLabel('pdf_' + id.toString(), item.title)
      return true
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'Unable to reload edited article: ' + (e as Error).message)
      // A committed edit must still trigger a full refresh when the first read fails.
      return patchList && this.articleReadRequests.get(id) === request
    } finally {
      if (this.articleReadRequests.get(id) === request) this.articleReadRequests.delete(id)
    }
  }

  private editLocalArticle(id: number): void {
    // Context-menu editing participates in the same selection sequencing as
    // row clicks but must not mark unread papers as read.
    this.handleLocalArticleClick(id, false)
  }

  private async batchFillMissingAuthors(): Promise<void> {
    if (this.batchAuthorFillRunning) {
      return
    }
    this.batchAuthorFillRunning = true
    try {
      let afterId: number = 0
      let inspected: number = 0
      let foundAny: boolean = false
      let filled: number = 0
      let failed: number = 0
      while (true) {
        const articles: Array<LiteratureItem> = await DBHelper.queryArticlesMissingAuthorPage(afterId, 100)
        if (articles.length === 0) {
          break
        }
        foundAny = true
        for (let i: number = 0; i < articles.length; i++) {
          const item: LiteratureItem = articles[i]
          afterId = item.id
          inspected++
          if (item.doi.length === 0) {
            failed++
            continue
          }
          const expected = item.clone()
          const fetched: LiteratureItem | null = await DoiService.fetchMetadataByDoiEnhanced(item.doi)
          if (fetched !== null && fetched.author.length > 0) {
            item.author = fetched.author
            if (fetched.title.length > 0 && item.title.length === 0) item.title = fetched.title
            if (fetched.year > 0 && item.year === 0) item.year = fetched.year
            if (fetched.publication.length > 0 && item.publication.length === 0) item.publication = fetched.publication
            if (fetched.volume.length > 0 && item.volume.length === 0) item.volume = fetched.volume
            if (fetched.issue.length > 0 && item.issue.length === 0) item.issue = fetched.issue
            if (fetched.pages.length > 0 && item.pages.length === 0) item.pages = fetched.pages
            if (fetched.publisher.length > 0 && item.publisher.length === 0) item.publisher = fetched.publisher
            if (fetched.summary.length > 0 && item.summary.length === 0) item.summary = fetched.summary
            if (fetched.itemType.length > 0 && item.itemType === 'journalArticle') item.itemType = fetched.itemType
            try {
              await DBHelper.saveArticleMetadata(expected, item, true)
              filled++
            } catch (e) {
              const reason = (e as Error).message
              if (reason !== 'metadata_conflict' && reason !== 'metadata_missing') throw new Error(reason)
              // A concurrent user edit or a cloud deletion wins over enrichment.
              failed++
            }
          } else {
            failed++
          }
        }
        this.showToast(I18nUtil.format(this.getUIContext().getHostContext() as Context,
          $r('app.string.msg_fill_authors_progress_simple').id, inspected.toString()))
        if (articles.length < 100) {
          break
        }
      }
      if (!foundAny) {
        this.showToast($r('app.string.msg_all_authors_filled'))
        return
      }
      this.localDataVersion++
      this.showToast(I18nUtil.format(this.getUIContext().getHostContext() as Context, $r('app.string.msg_fill_authors_done_detail').id, filled.toString(), failed.toString()))
    } catch (e) {
      hilog.error(DOMAIN, TAG, `batchFillMissingAuthors failed: ${e}`)
      this.showToast($r('app.string.msg_fill_authors_failed'))
    } finally {
      this.batchAuthorFillRunning = false
    }
  }

}
