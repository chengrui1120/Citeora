import { applyThemeToAppStorage, DEFAULT_SCHEME_ID, resolveIsDark } from '../utils/ThemePalette'
import { CollectionTree } from '../components/CollectionTree'
import { ArticleTable } from '../components/ArticleTable'
import { ArticleDetail } from '../components/ArticleDetail'
import { LocalArticleTable } from '../components/LocalArticleTable'
import { LocalArticleDetail } from '../components/LocalArticleDetail'
import { WorkspaceHeader } from '../components/WorkspaceHeader'
import { NotesSidePanel } from '../components/NotesSidePanel'
import { PdfReaderView } from '../components/PdfReaderView'
import { EmptyState } from '../components/EmptyState'
import { BrowserView } from '../components/BrowserView'
import { FtsSearchDialog } from '../components/FtsSearchDialog'
import { DeleteParticleAnimation } from '../components/DeleteParticleAnimation'
import { RssFeed } from '../model/RssFeed'
import { RssArticle } from '../model/RssArticle'
import { LocalArticle } from '../model/LocalArticle'
import { LiteratureItem } from '../model/LiteratureItem'
import { Attachment } from '../model/Attachment'
import { ReadStatus } from '../model/ReadStatus'
import { Collection } from '../model/Collection'
import { WorkspaceTab } from '../model/WorkspaceTab'
import { Note } from '../model/Note'
import { MindmapDialog } from '../components/MindmapDialog'
import { AiStreamDialog } from '../components/AiStreamDialog'
import { AiTaskQueueDialog, AiTaskRec } from '../components/AiTaskQueueDialog'
import { LlmMessage, LlmService, LlmUsage, RoundPrompt } from '../services/llm/LlmService'
import { AiReviewResultDialog } from '../components/AiReviewResultDialog'
import { DBHelper } from '../model/DBHelper'
import { DoiService } from '../services/DoiService'
import { RssParser } from '../services/RssParser'
import { WorkspaceSessionManager as TabManager } from '../services/WorkspaceSessionManager'
import { BrowserTabManager } from '../services/BrowserTabManager'
import { SmartImportDialog } from '../components/SmartImportDialog'
import { AddFeedDialog } from '../components/AddFeedDialog'
import { AddWebsiteDialog } from '../components/AddWebsiteDialog'
import { PreferencesUtil } from '../utils/PreferencesUtil'
import { PdfTextCache } from '../utils/PdfTextCache'
import { CookieManager } from '../services/CookieManager'
import { SmartImportService } from '../services/SmartImportService'
import { IeeeService } from '../services/IeeeService'
import { StorageService } from '../services/StorageService'
import { CloudSyncResult, CloudSyncService } from '../services/CloudSyncService'
import { ManualPdfImportResult, ManualPdfImportService } from '../services/ManualPdfImportService'
import { TrashCleanupResult, TrashService } from '../services/TrashService'
import { MigrationService } from '../services/MigrationService'
import { StorageSettingsDialog, WelcomeStorageDialog } from '../components/StorageSettingsDialog'
import { CloudSyncDialog } from '../components/CloudSyncDialog'
import { HelpGuideDialog } from '../components/HelpGuideDialog'
import { CitationExportDialog } from '../components/CitationExportDialog'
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

@Entry
@Component
struct Index {
  @State @Watch('onLeftOpenChanged') isLeftOpen: boolean = true
  @State @Watch('onRightOpenChanged') isRightOpen: boolean = false
  // Phone adaptation: below this width the left sidebar becomes an overlay
  // drawer instead of a push-layout column.
  @State isNarrowLayout: boolean = false
  /** Which drawer opened most recently — the later one layers on top when
   * both are open on a phone. */
  @State topDrawerSide: string = 'right'
  @State contentAreaWidth: number = 0
  @StorageLink('prefsReady') @Watch('onPrefsReady') prefsReady: number = 0
  @StorageLink('dbReady') @Watch('onDbReady') dbReady: number = 0
  @StorageLink('dbInitError') @Watch('onDbInitError') dbInitError: string = ''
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
  @State selectedFeedTitle: string = ''
  @State articles: Array<RssArticle> = []
  @State selectedArticleId: number = 0
  @State selectedArticle: RssArticle = new RssArticle()
  @State isRefreshing: boolean = false
  @State isLoadingArticles: boolean = false
  @State rssHasMore: boolean = false
  @State rssLoadingMore: boolean = false
  @State loadErrorMessage: string = ''
  @State isFirstLaunch: boolean = true
  @StorageLink('localDataVersion') @Watch('onLocalDataVersionChanged') localDataVersion: number = 0
  @StorageLink('cloudSyncDataVersion') @Watch('onCloudSyncDataVersionChanged') cloudSyncDataVersion: number = 0
  @StorageLink('pdfStoreReadyVersion') @Watch('onPdfStoreReadyVersionChanged') pdfStoreReadyVersion: number = 0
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
  @State activePdfArticleId: number = 0
  @State mountedPdfTabs: Array<WorkspaceTab> = []
  @State browserCurrentUrl: string = ''
  @State fetchPdfTrigger: number = 0

  @State fetchPdfUrl: string = ''
  @State pendingImportUrl: string = ''
  @State pendingArticleId: number = 0
  @State tabBarVersion: number = 0
  @StorageLink('pendingSmartImport') @Watch('onPendingSmartImport') pendingSmartImport: string = ''
  @StorageLink('openHelpGuide') @Watch('onHelpGuideRequested') openHelpGuideTrigger: number = 0
  @StorageLink('openAddFeedDialog') @Watch('onOpenAddFeedDialog') openAddFeedDialog: number = 0
  @StorageLink('openAddWebsite') @Watch('onOpenAddWebsite') openAddWebsiteTrigger: number = 0
  @StorageLink('openStorageSettings') @Watch('onOpenStorageSettings') openStorageSettingsTrigger: number = 0
  @StorageLink('helpGuideFirstRun') helpGuideFirstRun: boolean = false
  @StorageLink('themeFontPrimary') fontPrimary: string = ''
  @StorageLink('themeFontSecondary') fontSecondary: string = ''
  @StorageLink('themePageBackground') pageBackground: string = ''
  @StorageLink('themeHoverOverlay') hoverOverlay: string = ''
  @StorageLink('themeBrandPrimary') brandPrimary: string = ''
  @StorageLink('themeComponentBackground') componentBackground: string = ''
  @StorageLink('themeShadowColor') shadowColor: string = ''
  @StorageLink('themeSidebarBackground') sidebarBackground: string = ''
  @StorageLink('themeFontWarning') fontWarning: string = ''
  @StorageLink('themeWarningBackground') warningBackground: string = ''
  @StorageProp('currentColorMode') currentColorMode: number = 1
  @State smartImportDoi: string = ''
  @State searchFocusTrigger: number = 0
  @State pdfSearchFocusTrigger: number = 0
  @State resetSearchTrigger: number = 0
  @State showCitationDialog: boolean = false
  @State showInitialStorage: boolean = false
  @State rightPaneMode: string = 'detail'
  @StorageLink('themeButtonSecondaryBg') rpaneSecondaryBg: string = ''
  @State showSettings: boolean = false
  @State showCloudSync: boolean = false
  @State showPermissionBanner: boolean = false
  @State isDragOver: boolean = false
  @State citationArticles: Array<LiteratureItem> = []
  @State articleDeleteAnimActive: boolean = false
  @State articleDeleteAnimX: number = 0
  @State articleDeleteAnimY: number = 0
  @State articleDeleteAnimKey: number = 0
  smartImportController: CustomDialogController = new CustomDialogController({
    builder: SmartImportDialog({
      onImported: (articleId: number): void => {
        this.handleSmartImported(articleId)
      }
    }),
    alignment: DialogAlignment.Center,
    customStyle: true
  })
  ftsSearchController: CustomDialogController = new CustomDialogController({
    builder: FtsSearchDialog({
      onArticleClick: (articleId: number): void => {
        this.handleLocalArticleClick(articleId)
      },
      onArticleDoubleClick: (articleId: number): void => {
        this.handleLocalArticleDoubleClick(articleId)
      }
    }),
    alignment: DialogAlignment.Center,
    customStyle: true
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

  private leftWidth: number = 260
  private rightWidth: number = 320
  private refreshTimerId: number = -1
  private autoRefreshRunning: boolean = false
  private autoCloudSyncTimerId: number = -1
  private autoCloudSyncRunning: boolean = false
  private autoCloudSyncAppOpen: boolean = false
  private autoCloudSyncPending: boolean = false
  private localLoadToken: number = 0
  private rssLoadToken: number = 0
  private localMutationRunning: boolean = false
  private manualPdfImportRunning: boolean = false
  private aiSummaryRunning: boolean = false
  @State mindmapMarkdown: string = ''
  @State aiStreamArticleId: number = 0
  @State aiStreamTitle: string = ''
  @State aiStreamAbstract: string = ''
  aiStreamController: CustomDialogController = new CustomDialogController({
    builder: AiStreamDialog({
      articleId: $aiStreamArticleId,
      articleTitle: $aiStreamTitle,
      articleAbstract: $aiStreamAbstract,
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
  private initialStorageTimerId: number = -1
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
    if (this.initialStorageTimerId !== -1) clearTimeout(this.initialStorageTimerId)
    this.initialStorageTimerId = setTimeout(() => {
      this.initialStorageTimerId = -1
      if (this.isFirstLaunch && !PreferencesUtil.isStorageSetupDone() &&
        PreferencesUtil.getStorageUri().length === 0) {
        this.showInitialStorage = true
      }
    }, 250)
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
      // A PDF WebView can hold the decoded file plus rendered page caches.
      // With no reading-progress feature there is no benefit in keeping an
      // inactive reader alive; annotations are persisted by PdfReaderView.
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
    AppStorage.setOrCreate('helpGuideFirstRun', false)
    hilog.info(DOMAIN, TAG, 'aboutToAppear')
    // First-launch/storage prompts are evaluated in onPrefsReady, after
    // PreferencesUtil has asynchronously loaded its backing store.
    const savedFeedId: number = PreferencesUtil.getSelectedFeedId()
    if (savedFeedId > 0 && this.selectedFeedId === 0) {
      this.selectedFeedId = savedFeedId
    }
    TabManager.setCallbacks(
      (): void => {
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
    // Do NOT read TabManager state here. TabManager.init() runs asynchronously
    // after PreferencesUtil.init(), and its notifyActiveChanged callback will
    // set the correct activeTabType and trigger content loading. Reading the
    // default 'library' tab here would cause a mismatch: the sidebar shows
    // the previously selected node (restored from prefs), but the middle area
    // shows "我的文库" content.
    this.tabBarVersion++
    // Database-dependent migration, sync and integrity checks start only after
    // both preferences and RDB initialization have completed.
    this.startLibraryMaintenanceWhenReady()
    // RSS auto-refresh registers only after prefs+DB are ready — an early
    // registration would query an empty feed list and silently skip the
    // on-open fetch (see startRssRefreshWhenReady).
    // Auto sync is event-driven only: local add/remove (the DBHelper bumps
    // 'cloudSyncDataVersion') and app start. No idle cloud polling — remote
    // changes are pulled the next time the app opens.
    this.scheduleAutoCloudSync(1000, true)
  }

  aboutToDisappear(): void {
    if (this.refreshTimerId !== -1) {
      clearInterval(this.refreshTimerId)
      this.refreshTimerId = -1
    }
    this.clearArticleReadTimer()
    if (this.initialStorageTimerId !== -1) clearTimeout(this.initialStorageTimerId)
    if (this.helpRequestTimerId !== -1) clearTimeout(this.helpRequestTimerId)
    if (this.autoCloudSyncTimerId !== -1) clearTimeout(this.autoCloudSyncTimerId)
    this.initialStorageTimerId = -1
    this.helpRequestTimerId = -1
    this.autoCloudSyncTimerId = -1
  }

  private onActiveTabChanged(tab: WorkspaceTab): void {
    if (tab.type === 'library' || tab.type === 'collection') {
      this.selectedFeedId = 0
      const nodeId: string = tab.id === 'library' ? 'root_library' : tab.id
      PreferencesUtil.setSelectedNodeId(nodeId)
      this.bumpSelectedNodeVersion()
      this.loadLocalArticles()
      this.restoreSelectedLocalArticle()
    } else if (tab.type === 'feed') {
      const feedId: number = parseInt(tab.id.replace('feed_', ''))
      if (feedId > 0) {
        // Tab activation is the authoritative load point (mirrors the
        // collection branch): load unconditionally — repeat clicks, cold
        // start restore and returns from other views must all show the list.
        // Duplicate loads triggered by the selectedFeedId watcher are
        // de-duplicated by the rssLoadToken guard in loadArticles.
        this.selectedFeedId = feedId
        PreferencesUtil.setSelectedNodeId(tab.id)
        this.bumpSelectedNodeVersion()
        this.loadFeedData(feedId)
      }
    } else if (tab.type === 'subscription') {
      this.selectedFeedId = 0
      PreferencesUtil.setSelectedNodeId('root_subscriptions')
      this.bumpSelectedNodeVersion()
      if (this.feedCount > 0) {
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
      const contextNodeId: string = contextTab.id === 'library' ? 'root_library' : contextTab.id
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

  private async restoreSelectedLocalArticle(): Promise<void> {
    if (this.localArticleRestored) return
    this.localArticleRestored = true
    const savedId: number = PreferencesUtil.getSelectedLocalArticleId()
    if (savedId <= 0) return
    try {
      const article: LiteratureItem | null = await DBHelper.queryLiteratureItemById(savedId)
      if (article === null) {
        PreferencesUtil.setSelectedLocalArticleId(0)
        return
      }
      this.selectedLocalArticleId = savedId
      this.selectedLocalArticle = article
      // Only auto-open the detail panel on wide screens; on phones the
      // floating drawer would cover most of the content area.
      if (!this.isNarrowLayout) {
        this.isRightOpen = true
        this.topDrawerSide = 'right'
      }
      this.topDrawerSide = 'right'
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
    try {
      const article: LiteratureItem | null = await DBHelper.queryLiteratureItemById(articleId)
      // Ignore a late query response after the user has already switched to another PDF.
      if (article === null || this.activeTabType !== 'pdf' || this.activePdfArticleId !== articleId) {
        return
      }
      this.selectedLocalArticleId = articleId
      this.selectedLocalArticle = article
    } catch (e) {
      hilog.error(DOMAIN, TAG, `loadPdfInspector failed: ${(e as Error).message}`)
    }
  }

  private drawerWidth(): number {
    return Math.min(300, Math.max(240, this.contentAreaWidth * 0.78))
  }

  private detailDrawerWidth(): number {
    return Math.min(360, Math.max(280, this.contentAreaWidth * 0.86))
  }

  private detailDrawerX(): number {
    return Math.max(0, this.contentAreaWidth - this.detailDrawerWidth())
  }

  @Builder
  detailPanelContent() {
    Row({ space: 8 }) {
      Column() {
        Text($r('app.string.rpane_detail'))
          .fontSize(12)
          .fontColor(this.rightPaneMode !== 'notes' ? Color.White : this.fontSecondary)
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Center)
      .padding({ top: 6, bottom: 6 })
      .borderRadius(8)
      .backgroundColor(this.rightPaneMode !== 'notes' ? this.brandPrimary : this.rpaneSecondaryBg)
      .onClick(() => {
        this.rightPaneMode = 'detail'
        PreferencesUtil.setRightPaneMode('detail')
      })

      Column() {
        Text($r('app.string.rpane_notes'))
          .fontSize(12)
          .fontColor(this.rightPaneMode === 'notes' ? Color.White : this.fontSecondary)
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Center)
      .padding({ top: 6, bottom: 6 })
      .borderRadius(8)
      .backgroundColor(this.rightPaneMode === 'notes' ? this.brandPrimary : this.rpaneSecondaryBg)
      .onClick(() => {
        this.rightPaneMode = 'notes'
        PreferencesUtil.setRightPaneMode('notes')
      })
    }
    .width('100%')
    .padding(8)
    .backgroundColor(this.componentBackground)

    // Wrapper takes the height remaining below the toggle row; the panels
    // inside size to '100%' of it. Without this wrapper the panel's own
    // height('100%') overflows by the toggle-row height and the bottom of the
    // detail (tags/notes) is clipped off-screen.
    Column() {
      if (this.rightPaneMode === 'notes') {
        NotesSidePanel({
          currentArticleId: this.selectedLocalArticleId,
          currentArticleTitle: this.selectedLocalArticle.title
        })
      } else if (this.activeTabType === 'feed' && this.selectedArticleId > 0) {
        ArticleDetail({
          article: this.selectedArticle,
          onOpenLink: (url: string, title: string): void => {
            this.openUrl(url, title)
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
          article: this.selectedLocalArticle,
          selectedArticleId: this.selectedLocalArticleId,
          onOpenLink: (url: string, title: string): void => {
            this.openUrl(url, title, this.selectedLocalArticleId)
          },
          onArticleUpdated: (): void => {
            this.handleLocalArticleUpdated()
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

  @Builder
  sidebarContent() {
    CollectionTree({
      onExportCollectionCitations: (collectionId: number): void => {
        this.exportCollectionCitations(collectionId)
      },
      onUploadPdfToCollection: (collectionId: number): void => {
        this.uploadPdfToCollection(collectionId)
      },
      onEmptyTrash: (): void => {
        this.confirmEmptyTrash()
      },
      onOpenSettings: (): void => {
        this.showSettings = true
      }
    })
  }

  build() {
    Stack() {
    Column() {
      Row() {
        Stack() {
          Column()
            .width(32)
            .height(32)
            .borderRadius(16)
            .backgroundColor(this.hoverOverlay)
          SymbolGlyph(this.isLeftOpen ? $r('sys.symbol.open_sidebar') : $r('sys.symbol.close_sidebar'))
            .fontSize(16)
            .fontColor([this.fontSecondary])
        }
        .bindTips($r('app.string.tip_toggle_sidebar'))
        .accessibilityText($r('app.string.tip_toggle_sidebar'))
        .onClick(() => {
          this.isLeftOpen = !this.isLeftOpen
          if (this.isLeftOpen) this.topDrawerSide = 'left'
        })

        WorkspaceHeader({ version: this.tabBarVersion })

        if (this.showPermissionBanner) {
          this.PermissionLostBanner()
        }

        Blank()

        Stack() {
          Column()
            .width(32)
            .height(32)
            .borderRadius(16)
            .backgroundColor(this.hoverOverlay)
          SymbolGlyph(this.isRightOpen ? $r('sys.symbol.close_sidebar') : $r('sys.symbol.open_sidebar'))
            .fontSize(16)
            .fontColor([this.fontSecondary])
        }
        .bindTips($r('app.string.tip_toggle_detail'))
        .accessibilityText($r('app.string.tip_toggle_detail'))
        .onClick(() => {
          this.isRightOpen = !this.isRightOpen
          if (this.isRightOpen) this.topDrawerSide = 'right'
        })
      }
      .width('100%')
      .height(48)
      .padding({ left: 8, right: 8 })
      .alignItems(VerticalAlign.Center)
      .backgroundColor(this.pageBackground)
      .shadow({ radius: 2, color: this.hoverOverlay, offsetY: 1 })

      Row() {
        if (this.isNarrowLayout) {
          if (this.isLeftOpen) {
            // Phone drawer: scrim + floating panel over the content. The
            // drawer is taken out of flow via position() so the content
            // keeps full width underneath.
            Column()
              .position({ x: 0, y: 0 })
              .width('100%')
              .height('100%')
              .backgroundColor('rgba(0,0,0,0.32)')
              .zIndex(this.topDrawerSide === 'left' ? 92 : 90)
              .transition(TransitionEffect.OPACITY.animation({ duration: 220, curve: Curve.EaseOut }))
              .onClick(() => {
                this.isLeftOpen = false
              })
            Column() {
              this.sidebarContent()
            }
            .width(this.drawerWidth())
            .height('100%')
            .clip(true)
            .backgroundColor(this.sidebarBackground)
            .shadow({ radius: 24, color: 'rgba(0,0,0,0.25)', offsetY: 4 })
            .position({ x: 0, y: 0 })
            .zIndex(this.topDrawerSide === 'left' ? 93 : 91)
            .transition(TransitionEffect.asymmetric(
              TransitionEffect.translate({ x: -320 }).animation({ duration: 240, curve: Curve.EaseOut }),
              TransitionEffect.translate({ x: -320 }).animation({ duration: 200, curve: Curve.EaseIn })
            ))
          }
        } else {
          Column() {
            this.sidebarContent()
          }
          .width(this.isLeftOpen ? this.leftWidth : 0)
          .height('100%')
          .clip(true)
          .backgroundColor(this.sidebarBackground)
          .animation({ duration: SIDEBAR_ANIM_DURATION, curve: SIDEBAR_ANIM_CURVE })
        }

        Stack() {
          Column() {
            if (!this.tabRestored) {
            // Waiting for TabManager.init() to restore the saved tab.
            // Avoids rendering "我的文库" when the user last had a different view open.
            LoadingProgress()
              .width(40)
              .height(40)
              .color(this.brandPrimary)
          } else if (this.activeTabType === 'feed') {
            ArticleTable({
              articles: $articles,
              selectedArticleId: this.selectedArticleId,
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
              onRefresh: (): void => {
                this.refreshCurrentFeed()
              },
              onMarkAllRead: (): void => {
                this.markAllRead()
              },
              onMarkArticleRead: (id: number): void => {
                this.markSingleArticleRead(id)
              },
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
              onMoveToCollection: (articleId: number, collectionId: number): void => {
                this.moveArticleToCollection(articleId, collectionId)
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
              resetSearchTrigger: this.resetSearchTrigger
            })
          } else if (this.activeTabType === 'subscription') {
            if (this.feedCount === 0) {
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
            } else {
              // Aggregate view (Zotero's "Feeds" row): every subscription's
              // articles in one globally time-ordered list. Reuses the exact
              // ArticleTable wiring of the single-feed branch — only the
              // data source differs (see loadAggregateFeedData).
              ArticleTable({
                articles: $articles,
                selectedArticleId: this.selectedArticleId,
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
                onRefresh: (): void => {
                  this.refreshCurrentFeed()
                },
                onMarkAllRead: (): void => {
                  this.markAllRead()
                },
                onMarkArticleRead: (id: number): void => {
                  this.markSingleArticleRead(id)
                },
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
              onImportClicked: (): void => {
                this.handleWebsiteImport()
              },
              onActiveTabUrlChanged: (url: string): void => {
                this.browserCurrentUrl = url
              },
              onPdfFetchComplete: (filePath: string, hexId: string): void => {
                this.handlePdfFetchComplete(filePath, hexId)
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
              isActive: this.activeTabType === 'pdf' && this.activePdfArticleId === tab.articleId,
              showBackButton: false,
              searchFocusTrigger: this.pdfSearchFocusTrigger,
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

        if (this.isNarrowLayout) {
          if (this.isRightOpen) {
            // Phone drawer: detail panel floats over the full-width content
            // instead of being squeezed/clipped off the screen edge.
            Column()
              .position({ x: 0, y: 0 })
              .width('100%')
              .height('100%')
              .backgroundColor('rgba(0,0,0,0.32)')
              .zIndex(this.topDrawerSide === 'right' ? 92 : 90)
              .transition(TransitionEffect.OPACITY.animation({ duration: 220, curve: Curve.EaseOut }))
              .onClick(() => {
                this.isRightOpen = false
              })
            Column() {
              this.detailPanelContent()
            }
            .width(this.detailDrawerWidth())
            .height('100%')
            .alignItems(HorizontalAlign.Start)
            .justifyContent(FlexAlign.Start)
            .clip(true)
            .backgroundColor(this.sidebarBackground)
            .shadow({ radius: 24, color: 'rgba(0,0,0,0.25)', offsetY: 4 })
            .position({ x: this.detailDrawerX(), y: 0 })
            .zIndex(this.topDrawerSide === 'right' ? 93 : 91)
            .transition(TransitionEffect.asymmetric(
              TransitionEffect.translate({ x: 360 }).animation({ duration: 240, curve: Curve.EaseOut }),
              TransitionEffect.translate({ x: 360 }).animation({ duration: 200, curve: Curve.EaseIn })
            ))
          }
        } else {
          Column() {
            this.detailPanelContent()
          }
          .width(this.isRightOpen ? this.rightWidth : 0)
          .height('100%')
          .alignItems(HorizontalAlign.Start)
          .justifyContent(FlexAlign.Start)
          .clip(true)
          .backgroundColor(this.sidebarBackground)
          .animation({ duration: SIDEBAR_ANIM_DURATION, curve: SIDEBAR_ANIM_CURVE })
        }
      }
      .width('100%')
      .layoutWeight(1)
      .onAreaChange((_oldArea: Area, newArea: Area) => {
        if (typeof newArea.width !== 'number' || newArea.width === this.contentAreaWidth) {
          return
        }
        this.contentAreaWidth = newArea.width
        const narrow: boolean = newArea.width > 0 && newArea.width < 600
        if (narrow !== this.isNarrowLayout) {
          this.isNarrowLayout = narrow
          // Entering the drawer layout never auto-covers the content — even
          // if the persisted state said "open" on a wider screen.
          if (narrow) {
            if (this.isLeftOpen) {
              this.isLeftOpen = false
            }
            if (this.isRightOpen) {
              this.isRightOpen = false
            }
          }
        }
      })
      .focusable(true)
      .keyboardShortcut('f', [ModifierKey.CTRL], () => {
        if (this.activeTabType === 'pdf') {
          this.pdfSearchFocusTrigger = Date.now()
        } else {
          this.ftsSearchController.open()
        }
      })
    }
    .width('100%')
    .height('100%')

    // Global citation export dialog overlay
    if (this.showCitationDialog) {
      Column() {
        Column() {
          CitationExportDialog({
            articles: this.citationArticles,
            onClose: (): void => {
              this.showCitationDialog = false
              this.citationArticles = []
            }
          })
        }
        .backgroundColor(this.componentBackground)
        .borderRadius(12)
        .width(440)
        .shadow({ radius: 20, color: this.shadowColor, offsetY: 4 })
      }
      .width('100%')
      .height('100%')
      .justifyContent(FlexAlign.Center)
      .alignItems(HorizontalAlign.Center)
      .backgroundColor(this.hoverOverlay)
      .onClick(() => {
        this.showCitationDialog = false
        this.citationArticles = []
      })
    }

    // Global welcome dialog overlay (first-launch storage setup)
    if (this.showInitialStorage) {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor($r('app.color.hover_overlay'))

      Column() {
        WelcomeStorageDialog({
          onConfigured: (): void => {
            this.completeInitialStorageSetup()
            this.showInitialStorage = false
          },
          onSkip: (): void => {
            // "Later" is a one-time choice too — the user can change the
            // storage mode in Settings, so don't re-prompt on every launch.
            this.completeInitialStorageSetup()
            this.showInitialStorage = false
          }
        })
      }
      .width('86%')
      .constraintSize({ minWidth: 300, maxWidth: 480, maxHeight: '72%' })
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
        .onClick(() => {
          this.showSettings = false
        })

      Column() {
        StorageSettingsDialog({
          currentColorMode: this.currentColorMode,
          onThemeModeChange: (mode: number): void => {
            this.handleThemeModeChange(mode)
          },
          onRequestClose: (): void => {
            this.showSettings = false
          },
          onOpenCloudSync: (): void => {
            this.showSettings = false
            this.showCloudSync = true
          }
        })
      }
      .width('86%')
      .constraintSize({ minWidth: 300, maxWidth: 520, maxHeight: '78%' })
      .backgroundColor($r('app.color.settings_card_bg'))
      .borderRadius(16)
      .shadow({ radius: 20, color: $r('app.color.shadow_color'), offsetY: 4 })
      .clip(true)
    }

    // Cloud sync dialog overlay
    if (this.showCloudSync) {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor($r('app.color.hover_overlay'))
        .onClick(() => {
          this.showCloudSync = false
        })

      Column() {
        CloudSyncDialog({
          onRequestClose: (): void => {
            this.showCloudSync = false
          },
          onRestored: (): void => {
            // A cloud sync changed local data — reload lists and tree.
            this.localDataVersion++
          }
        })
      }
      .width('86%')
      .constraintSize({ minWidth: 300, maxWidth: 460, maxHeight: '72%' })
      .backgroundColor($r('app.color.settings_card_bg'))
      .borderRadius(16)
      .shadow({ radius: 20, color: $r('app.color.shadow_color'), offsetY: 4 })
      .clip(true)
    }

    }
    .width('100%')
    .height('100%')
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
  /** Remove previously generated AI summary blocks (replace strategy). */
  private stripAiSections(content: string): string {
    // Cursor scan: drop every META segment that carries an "## AI 总结"
    // heading, keep other META segments (追问 / 思维导图) intact. The old
    // loop broke out at the first non-summary segment and let stale
    // summaries stack up on repeated runs.
    const marker: string = '<!--AI-META:'
    let result: string = ''
    let cursor: number = 0
    while (true) {
      const start: number = content.indexOf(marker, cursor)
      if (start < 0) {
        result += content.substring(cursor)
        break
      }
      const next: number = content.indexOf(marker, start + marker.length)
      const segEnd: number = next >= 0 ? next : content.length
      const seg: string = content.substring(start, segEnd)
      result += content.substring(cursor, start)
      if (seg.indexOf('## AI 总结') >= 0) {
        cursor = segEnd
      } else {
        result += seg
        cursor = segEnd
      }
    }
    return result.trim()
  }

  /** Summarize one article and write the result into its single note doc. */
  /** Generate and archive the summary for one article.
   * Returns a short usage string (e.g. "3.2k tokens") for the queue row. */
  private async aiSummarizeOne(articleId: number,
    onPhase: (phase: string) => void = (_phase: string) => {}): Promise<string> {
    const item: LiteratureItem | null = await DBHelper.queryLiteratureItemById(articleId)
    if (item === null) {
      throw new Error('文献不存在: ' + articleId.toString())
    }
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
        PreferencesUtil.getAiModel())
      await DBHelper.appendAiMessage(chatId, 'assistant', 'summary', answer,
        promptTokens, completionTokens)
    } catch (_historyError) {
    }
    const rows: Array<Note> = await DBHelper.queryNotesByArticleId(articleId)
    if (rows.length > 0) {
      const note: Note = rows[0]
      for (let i: number = 1; i < rows.length; i++) {
        if (rows[i].content.trim().length > 0) {
          note.content = note.content + '\n\n' + rows[i].content
        }
        await DBHelper.deleteNote(rows[i].id)
      }
      note.content = this.stripAiSections(note.content) + '\n\n' +
        LlmService.metaComment() + '\n## AI 总结\n' + LlmService.sourceLine() +
        '\n\n' + answer
      await DBHelper.updateNote(note)
    } else {
      const content: string = LlmService.metaComment() + '\n## AI 总结\n' +
        LlmService.sourceLine() + '\n\n' + answer
      await DBHelper.insertNote(articleId, content, 0, 0, 'item')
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

  private async runAiSummaryForArticle(articleId: number): Promise<void> {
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
      this.aiStreamArticleId = articleId
      this.aiStreamTitle = item.title
      this.aiStreamAbstract = item.summary
      this.aiSummaryRunning = false
      this.aiStreamController.open()
    } catch (e) {
      hilog.error(DOMAIN, TAG, `runAiSummaryForArticle failed: ${(e as Error).message}`)
      this.showToast((e as Error).message)
    }
    this.aiSummaryRunning = false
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
        await ManualPdfImportService.pickAndAttachToArticle(articleId, context)
      if (result.cancelled) return
      if (result.imported > 0) {
        this.localDataVersion++
        this.showToast(result.syncFailed ?
          $r('app.string.msg_pdf_attach_sync_failed') :
          $r('app.string.msg_pdf_attach_success'))
      } else {
        this.showToast($r('app.string.msg_pdf_upload_failed'))
      }
    } catch (e) {
      hilog.error(DOMAIN, TAG, `attachPdfToArticle failed: ${(e as Error).message}`)
      this.showToast($r('app.string.msg_pdf_upload_failed'))
    } finally {
      this.manualPdfImportRunning = false
    }
  }

  private handlePdfDrop(event: DragEvent): void {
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

  private exportArticlesCitation(articleIds: Array<number>): void {
    const articles: Array<LiteratureItem> = []
    for (let i: number = 0; i < articleIds.length; i++) {
      const article: LiteratureItem | null = this.findLocalArticleById(articleIds[i])
      if (article !== null) {
        articles.push(article)
      }
    }
    if (articles.length > 0) {
      this.citationArticles = articles
      this.showCitationDialog = true
    }
  }

  private async exportCollectionCitations(collectionId: number): Promise<void> {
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
        if (page.length === 0) break
        articles = articles.concat(page)
        const last: LiteratureItem = page[page.length - 1]
        beforeDateAdded = last.dateAdded
        beforeId = last.id
        if (page.length < pageSize) break
        await new Promise<void>((resolve: () => void): void => {
          setTimeout(resolve, 0)
        })
      }
      if (articles.length > MAX_INTERACTIVE_CITATION_EXPORT_ITEMS) {
        this.showToast($r('app.string.citation_export_selection_too_large'))
        return
      }
      if (articles.length === 0) {
        this.showToast($r('app.string.empty_no_literature_in_category'))
        return
      }
      this.citationArticles = articles
      this.showCitationDialog = true
    } catch (e) {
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
    if (this.prefsInitialized) {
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
    if (this.prefsInitialized) {
      PreferencesUtil.setIsRightOpen(this.isRightOpen)
    }
  }

  private rssRefreshStarted: boolean = false
  // Per-feed error backoff (Zotero records lastCheckError but never backs
  // off — a dead feed got hammered every interval). In-memory only: a restart
  // gives the feed the benefit of the doubt.
  private rssFailCount: Map<number, number> = new Map<number, number>()
  private rssRetryNotBefore: Map<number, number> = new Map<number, number>()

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
      this.isLeftOpen = PreferencesUtil.getIsLeftOpen()
      // First-launch state must be read here, after PreferencesUtil has
      // actually loaded — reading it in aboutToAppear races the async init
      // and made the welcome storage dialog pop on every cold start.
      this.isFirstLaunch = PreferencesUtil.isFirstLaunch()
      this.rightPaneMode = PreferencesUtil.getRightPaneMode()
      this.requestInitialStorageLocation()
    }
    this.startLibraryMaintenanceWhenReady()
    this.startRssRefreshWhenReady()
    this.scheduleAutoCloudSync(1000, true)
  }

  private onDbReady(): void {
    this.startLibraryMaintenanceWhenReady()
    this.startRssRefreshWhenReady()
    this.scheduleAutoCloudSync(1000, true)
  }

  private onCloudSyncDataVersionChanged(): void {
    this.scheduleAutoCloudSync(3500)
  }

  private onPdfStoreReadyVersionChanged(): void {
    // A background PDF pull just landed: reload the list so the green PDF
    // icons appear immediately, without waiting for any other data change.
    void this.loadLocalArticles(false)
  }

  private scheduleAutoCloudSync(delayMs: number, appOpened: boolean = false): void {    if (this.prefsReady <= 0 || this.dbReady <= 0 ||
      !PreferencesUtil.isCloudSyncConfigured()) {
      return
    }
    // An app-open probe must never override a data-change sync that is
    // already scheduled: data changes have priority over the idle probe.
    if (appOpened && this.autoCloudSyncTimerId !== -1) {
      return
    }
    this.autoCloudSyncAppOpen = appOpened
    if (this.autoCloudSyncRunning) {
      this.autoCloudSyncPending = true
      return
    }
    if (this.autoCloudSyncTimerId !== -1) clearTimeout(this.autoCloudSyncTimerId)
    this.autoCloudSyncTimerId = setTimeout((): void => {
      this.autoCloudSyncTimerId = -1
      this.runAutoCloudSync(this.autoCloudSyncAppOpen)
    }, Math.max(0, delayMs))
  }

  private async runAutoCloudSync(appOpened: boolean = false): Promise<void> {
    if (this.autoCloudSyncRunning || !PreferencesUtil.isCloudSyncConfigured()) return
    if (CloudSyncService.isSyncInProgress()) {
      this.scheduleAutoCloudSync(10000)
      return
    }
    const hasPending: boolean = await DBHelper.hasPendingCloudSyncEvents()
    // App-open syncs are a silent courtesy pull, not a full pass: when the
    // canonical archive has not moved since our last pull and nothing is
    // pending locally, one HEAD probe replaces the whole sync.
    if (appOpened && !hasPending) {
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
    if (!context) return
    this.autoCloudSyncRunning = true
    this.autoCloudSyncPending = false
    try {
      hilog.info(DOMAIN, TAG,
        `Automatic cloud sync started: localPending=${hasPending}`)
      // Light mode for the automatic sync: archive deltas/tombstones and the
      // per-item artifacts travel, but the recursive visible-tree scan and
      // per-file verification are reserved for manual syncs (Jianguoyun
      // rate-limits aggressive request bursts with HTTP 503).
      const result: CloudSyncResult = await CloudSyncService.uploadArchive(
        context, (_stage: ResourceStr): void => {}, false)
      // Deferred-pull bookkeeping runs for BOTH success and failure outcomes
      // and before any early return below: only a deferred result keeps the
      // gradient retry ladder alive; a real completion (or failure) cancels
      // whatever rungs are left.
      if (result.deferred) {
        CloudSyncService.scheduleDeferredPullRetry()
      } else {
        CloudSyncService.cancelDeferredPullRetry()
      }
      if (!result.success) {
        hilog.warn(DOMAIN, TAG, `Automatic cloud sync failed: ${result.message}`)
        // Rate-limit / quota backoff: retry after a longer cooldown. Jianguoyun
        // answers 503 for request bursts and 409 when the download bandwidth
        // quota is exhausted — both are transient, so keep backing off quietly.
        if (result.message.indexOf('503') >= 0 || result.message.indexOf('409') >= 0) {
          this.scheduleAutoCloudSync(30 * 60 * 1000)
          return
        }
      } else if (result.changed) {
        this.localDataVersion++
        hilog.info(DOMAIN, TAG, 'Automatic cloud sync completed with changes')
      } else {
        hilog.info(DOMAIN, TAG, 'Automatic cloud sync completed: already up to date')
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, `Automatic cloud sync failed: ${(e as Error).message}`)
    } finally {
      this.autoCloudSyncRunning = false
      if (this.autoCloudSyncPending) this.scheduleAutoCloudSync(3500)
    }
  }

  private onDbInitError(): void {
    if (this.dbInitError.length > 0) {
      this.loadErrorMessage = this.dbInitError
      this.showToast(this.dbInitError)
    }
  }

  private onStorageInitError(): void {
    if (this.storageInitError.length > 0) {
      this.loadErrorMessage = this.storageInitError
      this.showToast(this.storageInitError)
    }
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
        .fontSize(12)
        .fontColor(this.fontWarning)
        .layoutWeight(1)

      Button($r('app.string.storage_reauthorize'))
        .fontSize(12)
        .height(28)
        .padding({ left: 12, right: 12 })
        .fontColor(Color.White)
        .backgroundColor(this.brandPrimary)
        .borderRadius(6)
        .onClick(() => {
          AppStorage.setOrCreate('openStorageSettings', Date.now())
          this.showPermissionBanner = false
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
      if (needsMigration) {
        const migratedCount: number = await MigrationService.runMigration(context)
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
      if (synced) {
        this.localDataVersion++
      }
      const missing: Array<Attachment> = await MigrationService.integrityCheck(context)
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
    if (this.cloudSessionRecovered <= 0) return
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
      this.loadArticles(this.selectedFeedId)
    } else if (this.isAggregateFeedView()) {
      this.loadAggregateArticles()
    }
  }

  // ===== Data loading =====

  private async loadFeedData(feedId: number): Promise<void> {
    hilog.info(DOMAIN, TAG, `loadFeedData: feedId=${feedId}`)
    this.isLoadingArticles = true
    this.loadErrorMessage = ''
    try {
      const feeds: Array<RssFeed> = await DBHelper.queryAllFeeds()
      for (let i = 0; i < feeds.length; i++) {
        if (feeds[i].id === feedId) {
          this.selectedFeedTitle = feeds[i].title
          break
        }
      }
      this.selectedArticleId = 0
      this.selectedArticle = new RssArticle()
      await this.loadArticles(feedId)
      hilog.info(DOMAIN, TAG, `loadFeedData done: title="${this.selectedFeedTitle}", articles=${this.articles.length}`)

      if (this.articles.length === 0) {
        await this.refreshCurrentFeed()
      }
    } catch (e) {
      const errMsg: string = (e as Error).message
      hilog.error(DOMAIN, TAG, `loadFeedData failed: ${errMsg}`)
      this.loadErrorMessage = errMsg
    } finally {
      this.isLoadingArticles = false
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
      hilog.info(DOMAIN, TAG, `loadAggregateFeedData done: articles=${this.articles.length}`)
    } catch (e) {
      const errMsg: string = (e as Error).message
      hilog.error(DOMAIN, TAG, `loadAggregateFeedData failed: ${errMsg}`)
      this.loadErrorMessage = errMsg
    } finally {
      this.isLoadingArticles = false
    }
  }

  /** Aggregate counterpart of loadArticles: first page of the cross-feed
   *  keyset query; stale results (view switched away or a newer load
   *  started) are discarded by the token/view guard. */
  private async loadAggregateArticles(): Promise<void> {
    const token: number = ++this.rssLoadToken
    this.rssLoadingMore = false
    try {
      const loaded: Array<RssArticle> = await DBHelper.queryAllFeedsArticlesPage(
        0, 0, RSS_ARTICLE_PAGE_SIZE + 1)
      if (this.isAggregateFeedView() && this.rssLoadToken === token) {
        this.rssHasMore = loaded.length > RSS_ARTICLE_PAGE_SIZE
        this.articles = this.rssHasMore ? loaded.slice(0, RSS_ARTICLE_PAGE_SIZE) : loaded
      }
      hilog.info(DOMAIN, TAG, `loadAggregateArticles: count=${loaded.length}`)
    } catch (e) {
      hilog.error(DOMAIN, TAG, `loadAggregateArticles failed: ${(e as Error).message}`)
      if (this.isAggregateFeedView() && this.rssLoadToken === token) {
        this.articles = []
        this.rssHasMore = false
      }
    }
  }

  private async loadArticles(feedId: number): Promise<void> {
    const token: number = ++this.rssLoadToken
    this.rssLoadingMore = false
    try {
      const loaded: Array<RssArticle> = await DBHelper.queryArticlesByFeedIdPage(
        feedId, 0, 0, RSS_ARTICLE_PAGE_SIZE + 1)
      if (this.selectedFeedId === feedId && this.rssLoadToken === token) {
        this.rssHasMore = loaded.length > RSS_ARTICLE_PAGE_SIZE
        this.articles = this.rssHasMore ? loaded.slice(0, RSS_ARTICLE_PAGE_SIZE) : loaded
      }
      hilog.info(DOMAIN, TAG, `loadArticles: feedId=${feedId}, count=${loaded.length}`)
    } catch (e) {
      hilog.error(DOMAIN, TAG, `loadArticles failed: ${(e as Error).message}`)
      if (this.selectedFeedId === feedId && this.rssLoadToken === token) {
        this.articles = []
        this.rssHasMore = false
      }
    }
  }

  private async loadMoreRssArticles(): Promise<void> {
    if (this.rssLoadingMore || !this.rssHasMore || this.articles.length === 0) {
      return
    }
    const last: RssArticle = this.articles[this.articles.length - 1]
    if (this.isAggregateFeedView()) {
      const token: number = this.rssLoadToken
      this.rssLoadingMore = true
      try {
        const loaded: Array<RssArticle> = await DBHelper.queryAllFeedsArticlesPage(
          last.dateAdded, last.id, RSS_ARTICLE_PAGE_SIZE + 1)
        if (!this.isAggregateFeedView() || this.rssLoadToken !== token) {
          return
        }
        const hasMore: boolean = loaded.length > RSS_ARTICLE_PAGE_SIZE
        const page: Array<RssArticle> = hasMore ? loaded.slice(0, RSS_ARTICLE_PAGE_SIZE) : loaded
        this.articles = this.articles.concat(page)
        this.rssHasMore = hasMore
      } catch (e) {
        hilog.error(DOMAIN, TAG, `loadMoreRssArticles (aggregate) failed: ${(e as Error).message}`)
      } finally {
        if (this.isAggregateFeedView() && this.rssLoadToken === token) {
          this.rssLoadingMore = false
        }
      }
      return
    }
    if (this.selectedFeedId <= 0) {
      return
    }
    const feedId: number = this.selectedFeedId
    const token: number = this.rssLoadToken
    this.rssLoadingMore = true
    try {
      const loaded: Array<RssArticle> = await DBHelper.queryArticlesByFeedIdPage(
        feedId, last.dateAdded, last.id, RSS_ARTICLE_PAGE_SIZE + 1)
      if (this.selectedFeedId !== feedId || this.rssLoadToken !== token) {
        return
      }
      const hasMore: boolean = loaded.length > RSS_ARTICLE_PAGE_SIZE
      const page: Array<RssArticle> = hasMore ? loaded.slice(0, RSS_ARTICLE_PAGE_SIZE) : loaded
      this.articles = this.articles.concat(page)
      this.rssHasMore = hasMore
    } catch (e) {
      hilog.error(DOMAIN, TAG, `loadMoreRssArticles failed: ${(e as Error).message}`)
    } finally {
      if (this.selectedFeedId === feedId && this.rssLoadToken === token) {
        this.rssLoadingMore = false
      }
    }
  }

  // ===== Article actions =====

  // Zotero-style delayed auto-read: selecting an article is not the same as
  // reading it. A short dwell timer marks the article read only when it is
  // STILL selected when the timer fires — quick click-through scanning does
  // not mark everything read.
  private articleReadTimerId: number = -1

  private clearArticleReadTimer(): void {
    if (this.articleReadTimerId !== -1) {
      clearTimeout(this.articleReadTimerId)
      this.articleReadTimerId = -1
    }
  }

  private handleArticleClick(id: number): void {
    hilog.info(DOMAIN, TAG, `handleArticleClick: id=${id}, previous selectedArticleId=${this.selectedArticleId}`)
    this.clearArticleReadTimer()
    this.selectedArticleId = id
    if (!this.isNarrowLayout) {
      this.isRightOpen = true
      this.topDrawerSide = 'right'
    }

    for (let i = 0; i < this.articles.length; i++) {
      if (this.articles[i].id === id) {
        this.selectedArticle = this.articles[i].clone()
        if (!this.articles[i].isRead) {
          const feedId: number = this.selectedFeedId
          this.articleReadTimerId = setTimeout((): void => {
            this.articleReadTimerId = -1
            // Re-validate at fire time: the user must still be on THIS
            // article, and it must still be unread in the current list.
            if (this.selectedArticleId !== id) return
            let row: RssArticle | null = null
            for (let k = 0; k < this.articles.length; k++) {
              if (this.articles[k].id === id) {
                row = this.articles[k]
                break
              }
            }
            if (row === null || row.isRead) return
            row.isRead = true
            DBHelper.updateArticleReadStatus(id, true).catch((e: Error): void => {
              hilog.error(DOMAIN, TAG, `Persist read state failed: ${e.message}`)
              this.feedDataVersion++
              if (feedId > 0) {
                this.loadArticles(feedId)
              }
            })
            this.decrementUnreadCount(row.feedId)
          }, 1500)
        }
        hilog.info(DOMAIN, TAG, `handleArticleClick: selectedArticle id=${this.selectedArticle.id}, isRead=${this.selectedArticle.isRead}`)
        break
      }
    }
  }

  /**
   * Set a key in feedUnreadCounts and trigger @StorageLink re-render.
   * Direct `this.feedUnreadCounts[key] = val` mutates in-place without
   * replacing the Record reference, so @StorageLink does not detect the change.
   */
  private setFeedUnreadCount(key: string, val: number): void {
    const updated: Record<string, number> = {} as Record<string, number>
    const keys: string[] = Object.keys(this.feedUnreadCounts)
    for (let i = 0; i < keys.length; i++) {
      updated[keys[i]] = this.feedUnreadCounts[keys[i]]
    }
    updated[key] = val
    this.feedUnreadCounts = updated
  }

  /** Decrement a feed's unread badge. In the aggregate view (no selected
   *  feed) the caller passes the article's own feedId so the correct row's
   *  badge still decrements (spec US3 acceptance scenario 2). */
  private decrementUnreadCount(feedId: number = 0): void {
    let key: string = ''
    if (feedId > 0) {
      key = 'feed_' + feedId.toString()
    } else if (this.selectedFeedId > 0) {
      key = 'feed_' + this.selectedFeedId.toString()
    } else {
      return
    }
    const current: number = this.feedUnreadCounts[key] ?? 0
    if (current > 0) {
      this.setFeedUnreadCount(key, current - 1)
    }
  }


  private async handleArticleDoubleClick(id: number): Promise<void> {
    let targetArticle: RssArticle | null = null
    for (let i = 0; i < this.articles.length; i++) {
      if (this.articles[i].id === id) {
        targetArticle = this.articles[i]
        break
      }
    }

    if (targetArticle === null) {
      return
    }

    const url: string = targetArticle.pdfLink.length > 0 ? targetArticle.pdfLink : targetArticle.link
    if (url.length > 0) {
      this.openUrl(url, targetArticle.title)
    }

    if (!targetArticle.isRead) {
      await DBHelper.updateArticleReadStatus(id, true)
      targetArticle.isRead = true
      if (this.selectedArticleId === id) {
        this.selectedArticle = targetArticle.clone()
      }
      this.decrementUnreadCount(targetArticle.feedId)
    }
  }

  private async markAllRead(): Promise<void> {
    if (this.isAggregateFeedView()) {
      // Aggregate mark-all-read: one global statement (existing helper, no
      // new write path), then flip the visible rows, zero every feed badge
      // and let feedDataVersion reload the sidebar + the aggregate list.
      await DBHelper.markAllRssArticlesRead()
      for (let i = 0; i < this.articles.length; i++) {
        this.articles[i].isRead = true
      }
      if (this.selectedArticleId > 0) {
        const updated: RssArticle = this.selectedArticle.clone()
        updated.isRead = true
        this.selectedArticle = updated
      }
      const cleared: Record<string, number> = {} as Record<string, number>
      const keys: string[] = Object.keys(this.feedUnreadCounts)
      for (let i = 0; i < keys.length; i++) {
        cleared[keys[i]] = 0
      }
      this.feedUnreadCounts = cleared
      this.feedDataVersion++
      return
    }
    if (this.selectedFeedId === 0) {
      return
    }
    await DBHelper.markAllReadByFeedId(this.selectedFeedId)

    for (let i = 0; i < this.articles.length; i++) {
      this.articles[i].isRead = true
    }

    if (this.selectedArticleId > 0) {
      const updated: RssArticle = this.selectedArticle.clone()
      updated.isRead = true
      this.selectedArticle = updated
    }

    if (this.selectedFeedId > 0) {
      const key: string = 'feed_' + this.selectedFeedId.toString()
      this.setFeedUnreadCount(key, 0)
    }
  }

  // ===== Other actions =====

  private markSingleArticleRead(id: number): void {
    for (let i = 0; i < this.articles.length; i++) {
      if (this.articles[i].id === id) {
        const newRead: boolean = !this.articles[i].isRead
        this.articles[i].isRead = newRead
        DBHelper.updateArticleReadStatus(id, newRead).catch((e: Error): void => {
          hilog.error(DOMAIN, TAG, `markSingleArticleRead: persist failed for id=${id}: ${e.message}`)
          this.showToast($r('app.string.msg_status_update_failed'))
        })
        const badgeFeedId: number = this.selectedFeedId > 0 ? this.selectedFeedId : this.articles[i].feedId
        if (badgeFeedId > 0) {
          const key: string = 'feed_' + badgeFeedId.toString()
          const current: number = this.feedUnreadCounts[key] ?? 0
          const delta: number = newRead ? -1 : 1
          this.setFeedUnreadCount(key, Math.max(0, current + delta))
        }
        if (this.selectedArticleId === id) {
          this.selectedArticle = this.articles[i].clone()
        }
        break
      }
    }
  }

  private viewArticleOnline(id: number): void {
    for (let i = 0; i < this.articles.length; i++) {
      if (this.articles[i].id === id) {
        const url: string = this.articles[i].pdfLink.length > 0 ? this.articles[i].pdfLink : this.articles[i].link
        if (url.length > 0) {
          this.openUrl(url, this.articles[i].title)
        }
        break
      }
    }
  }

  private openUrl(url: string, title: string, sourceArticleId: number = 0): void {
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
    BrowserTabManager.activateOrOpen(url, title)
    // If opened from a library article (no PDF), pass source article id so
    // SmartImportDialog can auto-attach PDF instead of showing collection picker
    if (sourceArticleId > 0) {
      AppStorage.setOrCreate<number>('smartImportSourceArticleId', sourceArticleId)
    }
  }

  private handleThemeModeChange(mode: number): void {
    // mode: 0=dark, 1=light, 2=auto
    this.currentColorMode = mode
    const prefNames: string[] = ['dark', 'light', 'auto']
    const prefName: string = prefNames[mode]
    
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
      } catch (e) {
        hilog.error(DOMAIN, TAG, 'handleThemeModeChange failed: %{public}s', (e as Error).message)
      }
    }
    PreferencesUtil.setColorMode(prefName)
    
    // Update theme palette for runtime colors
    const isDark: boolean = resolveIsDark(mode)
    const schemeId: string = AppStorage.get<string>('currentColorScheme') ?? DEFAULT_SCHEME_ID
    applyThemeToAppStorage(schemeId, isDark)
    
    // Show confirmation message
    const modeLabels: Resource[] = [
      $r('app.string.theme_dark'),
      $r('app.string.theme_light'),
      $r('app.string.theme_follow_system')
    ]
    const modeLabel: string = I18nUtil.getString(this.getUIContext().getHostContext() as Context, modeLabels[mode].id)
    this.showToast(I18nUtil.format(this.getUIContext().getHostContext() as Context, $r('app.string.msg_theme_changed').id, modeLabel))
  }

  private async refreshCurrentFeed(): Promise<void> {
    if (this.isRefreshing) {
      return
    }
    if (this.isAggregateFeedView()) {
      // Aggregate refresh: sync every feed, then reload the mixed list.
      // The feedDataVersion bump also refreshes the sidebar unread badges.
      this.isRefreshing = true
      this.loadErrorMessage = ''
      try {
        const parser: RssParser = new RssParser()
        await parser.syncAllFeeds()
        this.feedDataVersion++
        await this.loadAggregateArticles()
      } catch (e) {
        const errMsg: string = (e as Error).message
        hilog.error(DOMAIN, TAG, `Aggregate refresh failed: ${errMsg}`)
        this.loadErrorMessage = errMsg
      } finally {
        this.isRefreshing = false
      }
      return
    }
    if (this.selectedFeedId === 0) {
      return
    }
    this.isRefreshing = true
    this.loadErrorMessage = ''
    try {
      const feeds: Array<RssFeed> = await DBHelper.queryAllFeeds()
      let targetFeed: RssFeed = new RssFeed()
      for (let i = 0; i < feeds.length; i++) {
        if (feeds[i].id === this.selectedFeedId) {
          targetFeed = feeds[i]
          break
        }
      }
      if (targetFeed.id === 0) { this.showToast($r('app.string.msg_subscription_not_found')); return }
      const parser: RssParser = new RssParser()
      // Manual refresh always downloads the full feed: conditional-request
      // validators can be answered 304 by a stale CDN edge even when the
      // origin has newer items, which would leave the list empty.
      const newCount: number = await parser.syncFeed(targetFeed, true)
      await DBHelper.cleanupExpiredArticles(targetFeed.id, targetFeed.unreadRetentionDays, targetFeed.readRetentionDays)
      if (newCount > 0) {
        // New items arrived: refresh the sidebar unread badge immediately.
        this.feedDataVersion++
      }
      await this.loadArticles(this.selectedFeedId)
    } catch (e) {
      const errMsg: string = (e as Error).message
      hilog.error(DOMAIN, TAG, `Refresh failed: ${errMsg}`)
      this.loadErrorMessage = errMsg
    } finally {
      this.isRefreshing = false
    }
  }

  private async autoRefresh(onOpen: boolean = false): Promise<void> {
    if (this.autoRefreshRunning) {
      return
    }
    this.autoRefreshRunning = true
    let syncedAny: boolean = false
    try {
      const feeds: Array<RssFeed> = await DBHelper.queryAllFeeds()
      const now: number = Date.now()
      const parser: RssParser = new RssParser()
      // Due feeds synced by a small worker pool: one slow feed (server
      // timing out) must not delay the rest or hold the pass past the next
      // timer tick.
      const due: Array<RssFeed> = []
      for (let i = 0; i < feeds.length; i++) {
        const feed: RssFeed = feeds[i]
        // On-open passes use a short 10-minute minimum gap so a cold start
        // always fetches fresh content; the periodic timer honours each
        // feed's configured interval (default 60 min).
        const intervalMs: number = onOpen ?
          Math.min(10 * 60000, feed.refreshIntervalMinutes * 60000) :
          feed.refreshIntervalMinutes * 60000
        const retryNotBefore: number = this.rssRetryNotBefore.get(feed.id) ?? 0
        if (intervalMs > 0 && now - feed.lastSyncTime >= intervalMs && now >= retryNotBefore) {
          due.push(feed)
        }
      }
      let cursor: number = 0
      const worker = async (): Promise<void> => {
        while (cursor < due.length) {
          const feed: RssFeed = due[cursor]
          cursor++
          try {
            await parser.syncFeed(feed)
            await DBHelper.cleanupExpiredArticles(feed.id, feed.unreadRetentionDays, feed.readRetentionDays)
            syncedAny = true
            this.rssFailCount.delete(feed.id)
            this.rssRetryNotBefore.delete(feed.id)
          } catch (e) {
            // Exponential backoff: 2→4→…→60 min, so a dead or rate-limiting
            // server is probed gently instead of every timer tick.
            const failures: number = (this.rssFailCount.get(feed.id) ?? 0) + 1
            this.rssFailCount.set(feed.id, failures)
            const delayMs: number = Math.min(60 * 60000, 2 * 60000 * Math.pow(2, failures - 1))
            this.rssRetryNotBefore.set(feed.id, Date.now() + delayMs)
            hilog.error(DOMAIN, TAG, `Auto refresh feed ${feed.id} failed (${failures.toString()}x, ` +
              `retry in ${Math.round(delayMs / 60000).toString()}min): ${(e as Error).message}`)
          }
        }
      }
      const workers: Array<Promise<void>> = []
      for (let k = 0; k < Math.min(3, due.length); k++) {
        workers.push(worker())
      }
      await Promise.all(workers)
      if (syncedAny) {
        // Refresh sidebar unread badges and any feed-context UI listening
        // on the version key — without this the list updates but the badge
        // stays stale until the user taps around.
        this.feedDataVersion++
      }
      if (this.selectedFeedId > 0) {
        await this.loadArticles(this.selectedFeedId)
      }
      // RSS refresh must NOT drag the library cloud sync along: per the sync
      // model, only literature add/remove and manual syncs touch the cloud.
    } catch (e) {
      hilog.error(DOMAIN, TAG, `Auto refresh failed: ${(e as Error).message}`)
    } finally {
      this.autoRefreshRunning = false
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

  private onLocalDataVersionChanged(): void {
    if (this.tabRestored) {
      this.loadLocalArticles()
    }
  }

  private onPendingSmartImport(): void {
    if (this.pendingSmartImport.length === 0) {
      return
    }
    const data: string = this.pendingSmartImport
    this.pendingSmartImport = ''
    this.smartImportDoi = data
    AppStorage.setOrCreate<number>('smartImportCollectionId', this.getCurrentCollectionId())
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
      this.showSettings = true
    }
  }

  private handleSmartImported(articleId: number): void {
    this.localDataVersion++
    this.pendingArticleId = articleId
    hilog.info(DOMAIN, TAG, `handleSmartImported: articleId=${articleId}, activeTabType=${this.activeTabType}`)
    if (articleId > 0) {
      // Only open the article detail in the right sidebar when the user is
      // in a library/collection view. When importing from a website tab,
      // the user's focus is on the browser — forcing the sidebar open is
      // disruptive and shifts the layout unexpectedly.
      if (this.activeTabType === 'library' || this.activeTabType === 'collection') {
        this.handleLocalArticleClick(articleId)
      }
      // Check if WebView fallback is needed
      this.checkWebViewFallback(articleId)
    }
  }

  private async checkWebViewFallback(articleId: number): Promise<void> {
    hilog.info(DOMAIN, TAG, `checkWebViewFallback: enter, articleId=${articleId}, activeTabType=${this.activeTabType}`)
    // WebView fallback is needed regardless of which tab is active — the
    // WebView component lives inside this page and can fetch PDF even when
    // the user has switched to a library/collection tab after triggering
    // the import from a website page.
    // Check if the article needs WebView fallback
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
            fileExists = fs.accessSync(resolvedPath) && fs.statSync(resolvedPath).size > 100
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
    // NCPSSD: the page has its own 全文下载 button whose click runs the
    // site's attachmentDownload → MinIO → blob download flow. Triggering that
    // click fires a WebDownloadItem which our delegate intercepts and
    // completes into the just-imported article (pendingArticleId is set).
    const url: string = this.browserCurrentUrl
    if (url.toLowerCase().indexOf('ncpssd') >= 0) {
      hilog.info(DOMAIN, TAG, 'checkWebViewFallback: NCPSSD page, triggering in-page download button')
      AppStorage.setOrCreate<number>('ncpssdDownloadTrigger', Date.now())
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
    // For non-IEEE sites: try WebView-captured pdfUrl from smartImportBrowserMetadata
    // This is critical for CF-protected sites (Nature, Science, Cell) where:
    // 1. Native HTTP downloadPdf() hits CF 403 → fails
    // 2. The current page URL is an HTML article, not a PDF
    // 3. But the WebView JS captured citation_pdf_url or constructed a PDF URL
    if (pdfUrl.length === 0) {
      const savedWebViewPdfUrl: string = AppStorage.get<string>('smartImportWebViewPdfUrl') ?? ''
      if (savedWebViewPdfUrl.length > 0) {
        pdfUrl = savedWebViewPdfUrl
        hilog.info(DOMAIN, TAG, `checkWebViewFallback: using saved WebView pdfUrl=${pdfUrl}`)
        AppStorage.setOrCreate<string>('smartImportWebViewPdfUrl', '')
      }
    }
    // Check fetchPdfUrl set by smartImport/smartImportByDoi when CF 403 triggers WebView fallback
    if (pdfUrl.length === 0) {
      const savedFetchPdfUrl: string = AppStorage.get<string>('fetchPdfUrl') ?? ''
      if (savedFetchPdfUrl.length > 0) {
        pdfUrl = savedFetchPdfUrl
        hilog.info(DOMAIN, TAG, `checkWebViewFallback: using fetchPdfUrl from CF fallback=${pdfUrl}`)
        // Don't clear fetchPdfUrl here — it will be consumed by WebViewBrowser when fetch completes
      }
    }
    // Also check the raw browser metadata (may not have been consumed yet in some paths)
    if (pdfUrl.length === 0) {
      const browserMetadataRaw: string = AppStorage.get<string>('smartImportBrowserMetadata') ?? ''
      if (browserMetadataRaw.length > 0) {
        try {
          const metadata: Record<string, string> = SmartImportService.parseSimpleJson(browserMetadataRaw)
          const capturedPdfUrl: string = metadata['pdfUrl'] ?? ''
          if (capturedPdfUrl.length > 0) {
            pdfUrl = capturedPdfUrl
            hilog.info(DOMAIN, TAG, `checkWebViewFallback: using WebView-captured pdfUrl=${pdfUrl}`)
          }
        } catch (e) {
          hilog.warn(DOMAIN, TAG, `checkWebViewFallback: failed to parse browser metadata: ${(e as Error).message}`)
        }
      }
    }
    // If still no pdfUrl, skip PDF download — the current page URL is an HTML page, not a PDF.
    // Using it would download an HTML file instead of a PDF.
    if (pdfUrl.length === 0) {
      hilog.info(DOMAIN, TAG, 'checkWebViewFallback: no PDF URL available, skipping WebView fetch')
      return
    }
    // Trigger PDF fetch via WebView — use AppStorage for fetchPdfUrl to avoid
    // @Prop sync timing issue (Watch fires before @Prop value is propagated)
    const hexId: string = await StorageService.generateHexId()
    AppStorage.setOrCreate<string>('fetchPdfUrl', pdfUrl)
    AppStorage.setOrCreate<string>('fetchPdfHexId', hexId)
    this.fetchPdfTrigger++
    hilog.info(DOMAIN, TAG,
      `checkWebViewFallback: triggering PDF fetch, trigger=${this.fetchPdfTrigger}, hexId=${hexId}`)
  }

  private handleWebsiteImport(): void {
    const url: string = this.browserCurrentUrl
    if (url.length === 0) {
      return
    }
    hilog.info(DOMAIN, TAG, `handleWebsiteImport: ${url}`)
    this.pendingImportUrl = url

    // Pass the URL to SmartImportDialog via AppStorage (CustomDialogController builder
    // captures values at creation time, not at open time, so @State/@Link won't work)
    this.smartImportDoi = url
    AppStorage.setOrCreate<string>('smartImportDoi', url)
    AppStorage.setOrCreate<string>('smartImportFromWebsite', 'true')
    AppStorage.setOrCreate<number>('smartImportCollectionId', this.getCurrentCollectionId())
    hilog.info(DOMAIN, TAG, `handleWebsiteImport: smartImportDoi set to: ${url}`)

    // Open SmartImportDialog for metadata import
    // WebView fallback for PDF will be handled in handleSmartImported
    CookieManager.captureCookiesFromUrl(url).then((): void => {
      hilog.info(DOMAIN, TAG, 'handleWebsiteImport: cookies captured, opening dialog')
      this.smartImportController.open()
    }).catch((_e: Error): void => {
      hilog.warn(DOMAIN, TAG, 'handleWebsiteImport: cookie capture failed, opening dialog anyway')
      this.smartImportController.open()
    })
  }

  private async handlePdfFetchComplete(filePath: string, hexId: string): Promise<void> {
    let articleId: number = this.pendingArticleId
    this.pendingArticleId = 0

    if (articleId <= 0) {
      const sourceArticleId: number = AppStorage.get<number>('smartImportSourceArticleId') ?? 0
      if (sourceArticleId > 0) {
        articleId = sourceArticleId
        AppStorage.setOrCreate<number>('smartImportSourceArticleId', 0)
      }
    }
    hilog.info(DOMAIN, TAG, `handlePdfFetchComplete: filePath=${filePath}, hexId=${hexId}`)
    if (filePath.length > 0 && articleId <= 0) {
      // Auto-import: a PDF downloaded from a web page IS an import intent.
      // The WebView captured the article page metadata when the download
      // started — build the item from it and attach this PDF.
      const autoMeta: string = AppStorage.get<string>('smartImportBrowserMetadata') ?? ''
      const autoUrl: string = AppStorage.get<string>('smartImportDoi') ?? ''
      const context0: common.UIAbilityContext | undefined =
        AppStorage.get<common.UIAbilityContext>('abilityContext')
      if (context0 === undefined) {
        return
      }
      const metaObj: Record<string, string> = autoMeta.length > 0 ?
        SmartImportService.parseSimpleJson(autoMeta) : {}
      const title: string = metaObj['title'] ?? ''
      if (title.trim().length === 0) {
        // No usable metadata (page had no article info): keep the old hint.
        StorageService.discardIncomingFile(filePath, context0)
        this.showToast($r('app.string.msg_pdf_download_needs_import'))
        return
      }
      const item: LiteratureItem = new LiteratureItem()
      item.title = title.trim()
      item.author = metaObj['authors'] ?? ''
      item.publication = metaObj['journal'] ?? ''
      item.year = parseInt(metaObj['publicationDate'] ?? '') || parseInt(metaObj['publicationDate']?.substring(0, 4) ?? '') || 0
      item.summary = metaObj['abstractText'] ?? ''
      item.keywords = metaObj['keywords'] ?? ''
      item.doi = metaObj['doi'] ?? ''
      item.link = autoUrl.length > 0 ? autoUrl : (metaObj['sourceUrl'] ?? '')
      item.publisher = metaObj['publisher'] ?? ''
      item.dateAdded = Date.now()
      item.dateModified = Date.now()
      const createdId: number = await DBHelper.insertLocalArticle(item)
      if (createdId <= 0) {
        StorageService.discardIncomingFile(filePath, context0)
        this.showToast($r('app.string.msg_pdf_download_needs_import'))
        return
      }
      hilog.info(DOMAIN, TAG, `auto-import: created article ${createdId} from web PDF download`)
      articleId = createdId
      this.localDataVersion++
      this.showToast($r('app.string.msg_pdf_download_needs_import'))
    }
    if (filePath.length > 0 && articleId > 0) {
      const existingAttach: Attachment | null = await DBHelper.queryPrimaryAttachment(articleId)
      const context: common.UIAbilityContext | undefined = AppStorage.get<common.UIAbilityContext>('abilityContext')
      if (!context) { return }
      const validHexId: boolean = new RegExp('^[0-9a-fA-F]{8}$').test(hexId)
      const normalizedIncomingPath: string = filePath.replace(new RegExp('\\\\', 'g'), '/')
      if (!validHexId || normalizedIncomingPath.indexOf('Storage/' + hexId + '/') !== 0) {
        StorageService.discardIncomingFile(filePath, context)
        hilog.error(DOMAIN, TAG, 'handlePdfFetchComplete: attachment id/path mismatch')
        return
      }
      const attachmentHexId: string = hexId

      // If an existing attachment row exists but its file is missing on disk,
      // remove the stale row so we can create a fresh one with the new file.
      if (existingAttach !== null) {
        const resolvedPath: string = StorageService.resolveAttachmentPath(existingAttach, context)
        let fileExists: boolean = false
        if (resolvedPath.length > 0) {
          try {
            fileExists = fs.accessSync(resolvedPath) && fs.statSync(resolvedPath).size > 100
          } catch (_e) {
            // File not accessible
          }
        }
        if (fileExists) {
          // Existing attachment has a valid file — nothing to do
          StorageService.discardIncomingFile(filePath, context)
          hilog.info(DOMAIN, TAG, `handlePdfFetchComplete: article ${articleId} already has a valid PDF, skipping`)
          return
        }
        // Stale attachment — clean up before creating a new one
        hilog.info(DOMAIN, TAG, `handlePdfFetchComplete: removing stale attachment ${existingAttach.id} for article ${articleId}`)
        await StorageService.deleteAttachmentFiles(existingAttach, context)
        await DBHelper.deleteAttachment(existingAttach.id)
      }

      const article: LiteratureItem | null = await DBHelper.queryLiteratureItemById(articleId)
      const readableFileName: string = StorageService.buildPdfFileName(
        article !== null ? article.title : (I18nUtil.getString(this.getUIContext().getHostContext() as Context, $r('app.string.literature_prefix').id) + articleId.toString()))
      let readableRelativePath: string = filePath
      const separatorIndex: number = filePath.lastIndexOf('/')
      if (separatorIndex >= 0) {
        const candidateRelativePath: string = filePath.substring(0, separatorIndex + 1) + readableFileName
        if (candidateRelativePath !== filePath) {
          const sourcePath: string = StorageService.resolveIncomingFilePath(filePath, context)
          const parentEnd: number = sourcePath.lastIndexOf('/')
          const candidatePath: string = parentEnd > 0 ?
            sourcePath.substring(0, parentEnd + 1) + readableFileName : ''
          try {
            if (sourcePath.length === 0 || candidatePath.length === 0) throw new Error('Incoming PDF is missing')
            fs.copyFileSync(sourcePath, candidatePath)
            fs.unlinkSync(sourcePath)
            readableRelativePath = candidateRelativePath
          } catch (e) {
            hilog.warn(DOMAIN, TAG, `Could not rename extracted PDF: ${(e as Error).message}`)
          }
        }
      }
      const attachment: Attachment = new Attachment()
      attachment.id = attachmentHexId
      attachment.itemId = articleId
      attachment.fileName = readableRelativePath === filePath ?
        filePath.substring(filePath.lastIndexOf('/') + 1) : readableFileName
      attachment.relativePath = readableRelativePath
      const resolvedPath: string = StorageService.resolveAttachmentPath(attachment, context)
      try {
        fs.accessSync(resolvedPath)
        attachment.fileSize = fs.statSync(resolvedPath).size
      } catch (_e) {
        // The integrity check will report a missing file if it cannot be read.
      }
      attachment.mimeType = 'application/pdf'
      attachment.isPrimary = true
      attachment.createdTime = Date.now()
      try {
        await DBHelper.insertAttachment(attachment)
      } catch (e) {
        StorageService.discardIncomingFile(attachment.relativePath, context)
        hilog.error(DOMAIN, TAG, `handlePdfFetchComplete: DB insert failed: ${(e as Error).message}`)
        return
      }
      // Update the article's filePath and hasPrimaryAttachment flag to point to the new PDF
      if (article !== null) {
        article.filePath = attachment.relativePath
        article.hasPrimaryAttachment = true
        await DBHelper.updateLiteratureItem(article)
      }
      const synced: boolean = await StorageService.syncLibraryStructure(context)
      if (!synced) this.showToast($r('app.string.transfer_import_incomplete'))
      this.localDataVersion++
      hilog.info(DOMAIN, TAG,
        `PDF Attachment created: itemId=${articleId}, hexId=${attachment.id}, relativePath=${filePath}`)
    }
  }

  private handlePdfFetchError(message: string): void {
    hilog.error(DOMAIN, TAG, `handlePdfFetchError: ${message}`)
    try {
       this.showToast($r('app.string.msg_pdf_download_failed_metadata_saved'))
    } catch (_e) {
    }
    this.pendingArticleId = 0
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
        StorageService.openFileWithSystem(article.filePath, context)
        return
      }

      hilog.warn(DOMAIN, TAG, 'openContainingFolder: no attachment or file found')
      this.showToast($r('app.string.msg_no_local_attachment'))
    } catch (e) {
      hilog.error(DOMAIN, TAG, `openContainingFolder failed: ${(e as Error).message}`)
    }
  }

  private async loadLocalArticles(reset: boolean = true): Promise<void> {
    if (!reset && (this.localLoadingMore || !this.localHasMore)) {
      return
    }
    if (reset) {
      this.resetSearchTrigger = Date.now()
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
    const lastLoaded: LocalArticle | null = !reset && this.localArticles.length > 0 ?
      this.localArticles[this.localArticles.length - 1] : null
    const beforeDateAdded: number = lastLoaded === null ? 0 : lastLoaded.dateAdded
    const beforeId: number = lastLoaded === null ? 0 : lastLoaded.id
    const queryLimit: number = LOCAL_ARTICLE_PAGE_SIZE + 1
    try {
      if (nodeId === 'root_library' || nodeId === 'library') {
        loaded = await DBHelper.queryLiteratureItemsKeysetPage(beforeDateAdded, beforeId, queryLimit)
        title = $r('app.string.nav_my_library')
      } else if (nodeId === 'col_unfiled') {
        loaded = await DBHelper.queryUnfiledLiteratureItemsKeysetPage(beforeDateAdded, beforeId, queryLimit)
        title = $r('app.string.nav_unfiled')
      } else if (nodeId === 'col_reading') {
        loaded = await DBHelper.queryRecentlyReadArticles(50)
        title = $r('app.string.nav_recently_read')
      } else if (nodeId === 'col_recent') {
        loaded = await DBHelper.queryRecentLocalArticles(50)
        title = $r('app.string.nav_recently_added')
      } else if (nodeId === 'col_trash') {
        // Trash mutations delete rows while iterating; offset 0 stays stable and
        // the UI never keeps enough trash items resident to cause a deep scan.
        loaded = await DBHelper.queryTrashedLiteratureItemsPage(reset ? 0 : this.localArticles.length, queryLimit)
        title = $r('app.string.nav_trash')
      } else if (nodeId.startsWith('col_')) {
        const colId: number = parseInt(nodeId.substring(4))
        loaded = await DBHelper.queryLiteratureItemsByCollectionIdKeysetPage(
          colId, beforeDateAdded, beforeId, queryLimit)
        const col: Collection | null = await DBHelper.queryCollectionById(colId)
        title = col !== null ? col.name : $r('app.string.nav_categories')
      }
      if (token !== this.localLoadToken) {
        return
      }
      const hasMore: boolean = nodeId !== 'col_reading' && nodeId !== 'col_recent' &&
        loaded.length > LOCAL_ARTICLE_PAGE_SIZE
      if (hasMore) loaded.pop()
      if (reset) {
        this.localArticles = loaded
      } else {
        this.localArticles = this.localArticles.concat(loaded)
      }
      this.localHasMore = hasMore
      this.localFeedTitle = title
      if (nodeId === 'col_trash') {
        this.selectedLocalArticleId = 0
        this.selectedLocalArticle = new LocalArticle()
        this.isRightOpen = false
      }
    } catch (e) {
      hilog.error(DOMAIN, TAG, `loadLocalArticles failed: ${(e as Error).message}`)
      if (reset) this.localArticles = []
    } finally {
      if (token === this.localLoadToken) {
        this.localLoadingMore = false
      }
    }
  }

  private loadMoreLocalArticles(): void {
    this.loadLocalArticles(false)
  }

  private async handleLocalArticleClick(id: number): Promise<void> {
    this.selectedLocalArticleId = id
    PreferencesUtil.setSelectedLocalArticleId(id)
    for (let i: number = 0; i < this.localArticles.length; i++) {
      if (this.localArticles[i].id === id) {
        if (this.localArticles[i].readStatus === ReadStatus.Unread) {
          this.localArticles[i].readStatus = ReadStatus.Reading
          await DBHelper.updateLocalArticle(this.localArticles[i])
          this.localDataVersion++
        }
        this.selectedLocalArticle = this.localArticles[i].clone()
        break
      }
    }
  }

  private async handleLocalArticleDoubleClick(id: number): Promise<void> {
    const article: LiteratureItem | null = await DBHelper.queryLocalArticleById(id)
    if (article === null) {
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
    if (pdfPath.length === 0 && context !== undefined) {
      hilog.info(DOMAIN, TAG, `handleLocalArticleDoubleClick: no local pdf for item=${id}, ` +
        `cloudConfigured=${PreferencesUtil.isCloudSyncConfigured()}`)
    }
    if (pdfPath.length === 0 && context !== undefined &&
      PreferencesUtil.isCloudSyncConfigured()) {
      this.showToast($r('app.string.msg_cloud_pdf_fetching'))
      try {
        pdfPath = await CloudSyncService.ensureItemPdfReady(article, context)
      } catch (e) {
        hilog.warn(DOMAIN, TAG, `cloud pdf pull failed: ${(e as Error).message}`)
      }
      hilog.info(DOMAIN, TAG, `handleLocalArticleDoubleClick: cloud pull ` +
        `result=${pdfPath.length > 0 ? 'ok' : 'empty'}`)
      if (pdfPath.length > 0) {
        this.showToast($r('app.string.msg_cloud_pdf_pulled'))
        // Refresh the list so the row's PDF indicator appears immediately.
        this.localDataVersion++
      }
    }
    if (pdfPath.length > 0) {
      TabManager.openTab(WorkspaceTab.pdf(article.id, article.title))
    } else {
      const url: string = article.link.length > 0 ? article.link :
        (article.doi.length > 0 ? 'https://doi.org/' + article.doi : '')
      if (url.length > 0) {
        this.openUrl(url, article.title, article.id)
      } else {
        this.showToast($r('app.string.msg_no_local_attachment'))
      }
    }
    if (article.readStatus === ReadStatus.Unread) {
      article.readStatus = ReadStatus.Reading
      await DBHelper.updateLocalArticle(article)
      for (let i: number = 0; i < this.localArticles.length; i++) {
        if (this.localArticles[i].id === id) {
          this.localArticles[i].readStatus = ReadStatus.Reading
          break
        }
      }
      this.localDataVersion++
      if (this.selectedLocalArticleId === id) {
        this.selectedLocalArticle = article.clone()
      }
    }
  }

  private async markLocalArticleReadStatus(id: number, status: ReadStatus): Promise<void> {
    for (let i: number = 0; i < this.localArticles.length; i++) {
      if (this.localArticles[i].id === id) {
        this.localArticles[i].readStatus = status
        await DBHelper.updateLocalArticle(this.localArticles[i])
        this.localDataVersion++
        if (this.selectedLocalArticleId === id) {
          this.selectedLocalArticle = this.localArticles[i].clone()
        }
        break
      }
    }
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
      const synced: boolean = await TrashService.moveToTrash(id, context)
      TabManager.closeTab('pdf_' + id.toString())
      if (this.selectedLocalArticleId === id) {
        this.selectedLocalArticleId = 0
        this.selectedLocalArticle = new LocalArticle()
      }
      this.localDataVersion++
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
      const deleted: boolean = await TrashService.permanentlyDelete(id, context)
      if (!deleted) {
        this.showToast($r('app.string.msg_file_delete_later'))
        return
      }
      TabManager.closeTab('pdf_' + id.toString())
      this.selectedLocalArticleId = 0
      this.selectedLocalArticle = new LocalArticle()
      this.localDataVersion++
        this.showToast($r('app.string.msg_permanent_deleted'))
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
      if (result.failed > 0) message += I18nUtil.format(this.getUIContext().getHostContext() as Context, $r('app.string.deleted_retained_count').id, result.failed.toString())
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
          this.openUrl(url, article.title, article.id)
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

  private async handleLocalArticleUpdated(): Promise<void> {
    if (this.selectedLocalArticleId === 0) {
      return
    }
    const updated: LocalArticle | null = await DBHelper.queryLocalArticleById(this.selectedLocalArticleId)
    if (updated !== null) {
      this.selectedLocalArticle = updated
      for (let i: number = 0; i < this.localArticles.length; i++) {
        if (this.localArticles[i].id === this.selectedLocalArticleId) {
          this.localArticles[i] = updated
          break
        }
      }
      const context: common.UIAbilityContext | undefined = AppStorage.get<common.UIAbilityContext>('abilityContext')
      if (!context) { return }
      await StorageService.syncLibraryStructure(context)
      TabManager.updateTabLabel('pdf_' + updated.id.toString(), updated.title)
    }
    this.localDataVersion++
  }

  private editLocalArticle(id: number): void {
    this.selectedLocalArticleId = id
    for (let i: number = 0; i < this.localArticles.length; i++) {
      if (this.localArticles[i].id === id) {
        this.selectedLocalArticle = this.localArticles[i].clone()
        break
      }
    }
    if (!this.isNarrowLayout) {
      this.isRightOpen = true
      this.topDrawerSide = 'right'
    }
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
            await DBHelper.updateLiteratureItem(item)
            filled++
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

  private async moveArticleToCollection(articleId: number, collectionId: number): Promise<void> {
    try {
      await DBHelper.addArticleToCollection(articleId, collectionId)
      const context: common.UIAbilityContext | undefined = AppStorage.get<common.UIAbilityContext>('abilityContext')
      if (!context) { return }
      await StorageService.syncLibraryStructure(context)
      this.localDataVersion++
      this.showToast($r('app.string.msg_added_to_category'))
    } catch (e) {
      hilog.error(DOMAIN, TAG, `moveArticleToCollection failed: ${(e as Error).message}`)
    }
  }
}
