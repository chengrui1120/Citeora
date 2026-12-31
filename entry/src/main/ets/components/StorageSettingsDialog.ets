import { HelpGuideDialog } from './HelpGuideDialog'
import { BackupCenter } from './BackupCenter'
import { FoldInsets, LayoutMetrics } from '../utils/LayoutMetrics'
import { PreferencesUtil } from '../utils/PreferencesUtil'
import { StorageMigrationResult, StorageService } from '../services/StorageService'
import { CloudSyncDialog } from './CloudSyncDialog'
import { SidebarOrderSettings } from './SidebarOrderSettings'
import { SettingsChoiceRow } from './SettingsChoiceRow'
import { AiConfigDialog } from './AiConfigDialog'
import { TranslateConfigDialog } from './TranslateConfigDialog'
import { AppearanceOptions } from './AppearanceOptions'
import { DisplaySettings } from './DisplaySettings'
import { UIContext } from '@kit.ArkUI'
import { LibraryTransferTask, TransferSnapshot } from '../services/LibraryTransferTask'
import { LibraryTransferProgress, LibraryTransferResult, LibraryTransferService } from '../services/LibraryTransferService'
import { common, ConfigurationConstant, Want, bundleManager } from '@kit.AbilityKit'
import { deviceInfo, pasteboard } from '@kit.BasicServicesKit'
import { Environment, fileIo as fs, picker } from '@kit.CoreFileKit'
import { hilog } from '@kit.PerformanceAnalysisKit'
import { I18nUtil } from '../utils/I18nUtil'
import { ServiceMsg } from '../utils/ServiceMsg'
import { FolderPickerHelper } from '../utils/FolderPickerHelper'
import { i18n } from '@kit.LocalizationKit'
import { applyThemeToAppStorage, SCHEME_IDS, SCHEME_LABELS, SCHEME_BRAND_COLORS, SCHEME_BRAND_COLORS_DARK, DEFAULT_SCHEME_ID, resolveIsDark } from '../utils/ThemePalette'

async function decideLegacyType(ui: UIContext, title: string, local: string, incoming: string): Promise<boolean> {
  try {
    const choice = await ui.getPromptAction().showDialog({
      title: ServiceMsg.format('lt_type_title'),
      message: ServiceMsg.format('lt_type_detail', [title.substring(0, 100), local, incoming]),
      buttons: [
        { text: ServiceMsg.format('lt_type_separate'), color: '#4279C1' },
        { text: ServiceMsg.format('lt_type_merge'), color: '#4279C1' }
      ]
    })
    return choice.index === 1
  } catch (_dismissed) {
    return false
  }
}

async function decideLegacyOwner(ui: UIContext, citation: string, candidates: string[]): Promise<boolean> {
  try {
    const choice = await ui.getPromptAction().showDialog({
      title: ServiceMsg.format('lt_owner_title'),
      message: ServiceMsg.format('lt_owner_detail',
        [citation, String(candidates.length), candidates.slice(0, 3).join('\n')]),
      buttons: [
        { text: ServiceMsg.format('lt_owner_skip'), color: '#4279C1' },
        { text: ServiceMsg.format('lt_owner_confirm'), color: '#4279C1' }
      ]
    })
    return choice.index === 1
  } catch (_dismissed) {
    return false
  }
}

type SectionLeave = (back: boolean, proceed: () => void) => void
type SettingsNavigation = (destination: number | null) => void

// Windows releases are versioned independently from the installed HarmonyOS app.
const WINDOWS_VERSION: string = '2.5.1'
const WINDOWS_RELEASE_URL: string = 'https://github.com/chengrui1120/Citeora-Windows/releases/tag/' + WINDOWS_VERSION
const WINDOWS_INSTALLER: string = 'Citeora-Setup-' + WINDOWS_VERSION + '-x64.exe'

@Component
export struct StorageSettingsDialog {
  @StorageProp('layoutMetrics') ui: LayoutMetrics = new LayoutMetrics()
  @Prop requireSelection: boolean = false
  @Prop currentColorMode: number = 1
  @State storageFolderName: string = ''
  @State storageExternalMode: boolean = StorageService.isExternalStorage()
  private leaveSection: SectionLeave | null = null
  @StorageProp('storageMigrating') migrating: boolean = false
  @State migrateResult: string = ''
  @State migrateSucceeded: boolean = true
  @StorageProp('transferBusy') transferBusy: boolean = false
  @StorageProp('transferSnapshot') transfer: TransferSnapshot = new TransferSnapshot()
  @State pickerError: string = ''
  @State backupOpen: boolean = false
  @State backupBack: number = 0
  private pickBackup: boolean = false
  @StorageProp('transferMissingPdf') missingZoteroAttachments: number = 0
  @StorageProp('transferPdfRefs') missingZoteroReferences: number = 0
  @StorageProp('transferLinked') missingLinkedAttachments: number = 0
  @StorageProp('transferStored') missingStoredAttachments: number = 0
  @StorageProp('transferExternal') missingExternalAttachments: number = 0
  @State showAttachmentHelp: boolean = false
  @State selectedThemeMode: number = 1
  @State selectedSchemeId: string = 'A'
  @State selectedLanguage: string = 'auto'
  @State isDarkMode: boolean = false
  @State appVersionName: string = ''
  @State openingRelease: boolean = false
  @State copyingRelease: boolean = false
  @StorageLink('themeFontPrimary') fontPrimary: string = ''
  @StorageLink('themeFontSecondary') fontSecondary: string = ''
  @StorageLink('themeFontTertiary') fontTertiary: string = ''
  @StorageLink('themeFontAccent') fontAccent: string = ''
  @StorageLink('themeFontWarning') fontWarning: string = ''
  @StorageLink('themeFontSuccess') fontSuccess: string = ''
  @StorageLink('themeComponentBackground') componentBackground: string = ''
  @StorageLink('themeDialogBackground') dialogBackground: string = ''
  @StorageLink('themeInputBackground') inputBackground: string = ''
  @StorageLink('themeButtonSecondaryBg') buttonSecondaryBg: string = ''
  @StorageLink('themeAccentBackground') accentBackground: string = ''
  @StorageLink('themeWarningBackground') warningBackground: string = ''
  @StorageLink('themeDividerColor') dividerColor: string = ''
  @StorageLink('themeBrandPrimary') brandPrimary: string = ''
  @StorageLink('themeTransparent') transparent: string = ''
  @StorageLink('themeHoverOverlay') hoverOverlay: string = ''
  @StorageLink('themeRowSelected') rowSelected: string = ''
  @StorageLink('themeCardBackground') cardBackground: string = ''
  @StorageLink('themeShadowColor') shadowColor: string = ''
  @StorageLink('themeFontOnBrand') fontOnBrand: string = ''
  @StorageLink('themeBrandFill') brandFill: string = ''
  @StorageLink('themeBrandPrimaryDisabled') brandPrimaryDisabled: string = ''
  @StorageLink('themeIconSecondary') iconSecondary: string = ''
  @StorageLink('themeSidebarBackground') sidebarBackground: string = ''
  @StorageLink('themeRowHover') rowHover: string = ''
  @StorageLink('themeShadowLight') shadowLight: string = ''
  @StorageLink('themeShadowMedium') shadowMedium: string = ''
  @StorageLink('themeBrandShadow') brandShadow: string = ''
  @StorageLink('themeAccentBackgroundLight') accentBackgroundLight: string = ''
  @StorageLink('themeErrorBackground') errorBackground: string = ''
  @StorageLink('themeFontError') fontError: string = ''
  @StorageLink('themeFontDisabled') fontDisabled: string = ''
  @StorageLink('themePageBackground') pageBackground: string = ''
  @StorageLink('themeStartWindowBackground') startWindowBackground: string = ''
  @StorageLink('externalPermissionLost') externalPermissionLost: boolean = false
  private isPcDevice: boolean = deviceInfo.deviceType === '2in1' || deviceInfo.deviceType === 'pc'
  onConfigured: () => void = () => {}
  onThemeModeChange: (mode: number) => void = (_mode: number) => {}
  onRequestClose: () => void = () => {}
  onSectionChange: (section: number) => void = () => {}
  registerNavigation: (action: SettingsNavigation | null) => void = () => {}
  onRestored: () => void = () => {}
  onBibRules: () => void = () => {}

  aboutToAppear(): void {
    if (this.requireSelection || this.openStorage) this.sectionIndex = 1
    else if (this.openCloud) this.sectionIndex = 5
    this.retainSection()
    this.registerNavigation((destination: number | null): void => {
      if (destination === null) this.requestExit()
      else this.navigate(destination)
    })
    this.updateStorageFolderName()
    this.selectedThemeMode = this.currentColorMode
    this.selectedSchemeId = AppStorage.get<string>('currentColorScheme') ?? DEFAULT_SCHEME_ID
    this.selectedLanguage = PreferencesUtil.getAppLanguage()
    this.isDarkMode = resolveIsDark(this.selectedThemeMode)
    try {
      bundleManager.getBundleInfoForSelf(bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT)
        .then((info: bundleManager.BundleInfo): void => {
          this.appVersionName = info.versionName
        })
    } catch (_e) {
    }
  }

  aboutToDisappear(): void {
    this.leaveSection = null
    this.registerNavigation(null)
  }

  private updateStorageFolderName(): void {
    this.storageExternalMode = StorageService.isExternalStorage()
    const uri: string = PreferencesUtil.getStorageUri()
    if (uri.length > 0) {
      const lastSlash: number = uri.lastIndexOf('/')
      const encodedName: string = lastSlash >= 0 ? uri.substring(lastSlash + 1) : uri
      try {
        this.storageFolderName = decodeURIComponent(encodedName)
      } catch (_e) {
        this.storageFolderName = encodedName
      }
    } else {
      this.storageFolderName = ''
    }
  }

  @Prop @Watch('retainSection') windowWidth: number = 0
  @StorageProp('deviceLayout') @Watch('retainSection') deviceLayout: number = 0
  @Prop windowHeight: number = 0
  @StorageProp('foldInsets') fold: FoldInsets = new FoldInsets()
  @StorageProp('settingsBackRequest') @Watch('handleSettingsBack') backRequest: number = 0
  @Prop openStorage: boolean = false
  @Prop openCloud: boolean = false
  @State sectionIndex: number = -1
  @State readerStyle: string = PreferencesUtil.getReaderThemeId()
  @State readerFit: string = PreferencesUtil.getReaderFitMode()
  @State readerView: string = PreferencesUtil.getReaderViewMode()
  private sectionScroll: Scroller = new Scroller()
  private lastBack: number = 0

  private t(zh: string, en: string): string {
    return PreferencesUtil.isAppLanguageZh() ? zh : en
  }

  private retainSection(): void {
    // Once the default detail becomes visible it is a real selection, even
    // if the user never tapped Appearance before rotating or resizing.
    if (this.dualPane() && this.sectionIndex < 0) this.sectionIndex = 0
  }

  private dualPane(): boolean {
    return this.deviceLayout !== 1 && this.windowWidth >= 680
  }

  private currentSection(): number {
    return this.dualPane() && this.sectionIndex < 0 ? 0 : this.sectionIndex
  }

  private handleSettingsBack(): void {
    if (this.lastBack === this.backRequest) return
    this.lastBack = this.backRequest
    this.back()
  }

  private back(): void {
    if (this.backupOpen) {
      this.backupBack++
      return
    }
    const finish = (): void => {
      if (!this.dualPane() && this.sectionIndex >= 0) this.selectSection(-1)
      else this.onRequestClose()
    }
    if (this.leaveSection) this.checkLeave(true, finish)
    else finish()
  }

  private selectSection(index: number): void {
    if (this.sectionIndex < 3 || this.sectionIndex > 5) this.sectionScroll.scrollEdge(Edge.Top)
    this.leaveSection = null
    this.sectionIndex = index
    this.onSectionChange?.(index)
  }

  // A delayed discard confirmation belongs to exactly one mounted editor.
  private checkLeave(back: boolean, proceed: () => void): void {
    const editor = this.leaveSection
    if (!editor) {
      proceed()
      return
    }
    editor(back, (): void => {
      if (editor === this.leaveSection) proceed()
    })
  }

  private bindEditor(section: number, editor: SectionLeave | null): void {
    if (this.sectionIndex === section) this.leaveSection = editor
  }

  private navigate(index: number): void {
    if (index === this.currentSection()) return
    this.checkLeave(false, (): void => {
      this.backupOpen = false
      this.selectSection(index)
    })
  }

  private requestExit(): void {
    this.checkLeave(false, (): void => this.onRequestClose())
  }

  private serviceFinished(section: number): void {
    if (this.sectionIndex !== section) return
    if (!this.dualPane()) this.selectSection(-1)
    else if (section === 5) this.onRequestClose()
  }

  private directoryWidth(): number {
    return this.windowWidth >= 900 ? 220 : 192
  }

  private sectionTitle(index: number): string {
    return [this.t('外观与显示', 'Appearance'), this.t('文献与存储', 'Library & storage'),
      this.t('阅读与批注', 'Reading & annotations'), this.t('翻译服务', 'Translation'),
      this.t('AI 助手', 'AI assistant'), this.t('云同步', 'Cloud sync'),
      this.t('导入与导出', 'Import & export'), this.t('帮助与关于', 'Help & about'),
      this.t('下载链接', 'Download links')][index]
  }

  private sectionIcon(index: number): Resource {
    const icons: Resource[] = [$r('sys.symbol.sun_max'), $r('sys.symbol.folder'), $r('sys.symbol.book'),
      $r('sys.symbol.translate'), $r('sys.symbol.doc_text'), $r('sys.symbol.icloud'),
      $r('sys.symbol.share'), $r('sys.symbol.info_circle'), $r('sys.symbol.square_and_arrow_down')]
    return icons[index]
  }

  @Builder
  private SectionGroup(label: string, indexes: number[]) {
    Text(label).fontSize(this.ui.caption).fontColor(this.fontSecondary)
      .margin({ top: 14, left: 9, bottom: 8 })
    Column({ space: 3 }) {
      ForEach(indexes, (index: number) => {
        Row({ space: 10 }) {
          SymbolGlyph(this.sectionIcon(index)).fontSize(19)
            .fontColor([this.currentSection() === index || !this.dualPane() ? this.fontAccent : this.fontSecondary])
          Text(this.sectionTitle(index)).fontSize(this.ui.body).layoutWeight(1)
            .fontColor(this.currentSection() === index ? this.fontAccent : this.fontPrimary)
            .fontWeight(this.currentSection() === index ? FontWeight.Medium : FontWeight.Regular)
          if (!this.dualPane()) {
            if (index === 1) {
              Text(this.storageExternalMode ? this.t('外部', 'External') : this.t('本地', 'Local'))
                .fontSize(this.ui.caption).fontColor(this.fontSecondary)
            }
            if (index === 6 && this.transferBusy) {
              LoadingProgress().width(18).height(18).color(this.brandPrimary)
            }
            SymbolGlyph($r('sys.symbol.chevron_right')).fontSize(14).fontColor([this.fontSecondary])
          }
        }.width('100%').constraintSize({ minHeight: this.dualPane() ? this.ui.control : 50 })
        .padding({ top: 8, bottom: 8, left: 12, right: 12 }).borderRadius(10)
        .backgroundColor(this.currentSection() === index ? this.rowSelected : this.transparent)
        .accessibilityGroup(true).accessibilitySelected(this.currentSection() === index)
        .focusable(true).onClick(() => this.navigate(index))
      }, (index: number) => index.toString())
    }.width('100%').backgroundColor(this.componentBackground).borderRadius(13)
  }

  @Builder
  private Sections() {
    Column() {
      this.SectionGroup(this.t('常用设置', 'General'), [0, 1, 2])
      this.SectionGroup(this.t('服务与数据', 'Services & data'), [3, 4, 5, 6])
      this.SectionGroup(this.t('支持', 'Support'), [8, 7])
    }.alignItems(HorizontalAlign.Start).width('100%')
    .padding({ left: 12, right: 12, bottom: 16, top: 2 })
  }

  private readerThemes(): string[] {
    const names = [this.t('原始', 'Original'), this.t('雪白', 'Snow'), this.t('护眼', 'Sepia')]
    if (PreferencesUtil.hasReaderCustomTheme() || this.readerStyle === 'custom') {
      names.push(PreferencesUtil.getReaderThemeName() || this.t('自定义', 'Custom'))
    }
    return names
  }

  private applyReaderChoice(kind: number, index: number): void {
    if (kind === 0) {
      this.readerStyle = ['original', 'snow', 'sepia', 'custom'][index]
      PreferencesUtil.setReaderTheme(this.readerStyle, PreferencesUtil.getReaderThemeName(),
        PreferencesUtil.getReaderThemeBackground(), PreferencesUtil.getReaderThemeForeground())
    } else if (kind === 1) {
      this.readerFit = index === 0 ? 'width' : 'custom'
      PreferencesUtil.setReaderFitMode(this.readerFit)
    } else {
      this.readerView = index === 0 ? 'continuous' : 'spread'
      PreferencesUtil.setReaderViewMode(this.readerView)
    }
  }

  private readerIndex(kind: number): number {
    if (kind === 0) return Math.max(0, ['original', 'snow', 'sepia', 'custom'].indexOf(this.readerStyle))
    if (kind === 1) return this.readerFit === 'custom' ? 1 : 0
    return this.readerView === 'spread' ? 1 : 0
  }

  @Builder
  private ReaderChoice(kind: number, label: string, labels: string[]) {
    SettingsChoiceRow({
      label: label, choices: labels, current: this.readerIndex(kind),
      onChoose: (index: number) => this.applyReaderChoice(kind, index)
    })
  }

  @Builder
  private ReadingSection() {
    Column() {
      this.ReaderChoice(0, this.t('阅读背景', 'Page theme'), this.readerThemes())
      this.ReaderChoice(1, this.t('页面缩放', 'Page zoom'),
        [this.t('适合宽度', 'Fit width'), this.t('上次缩放比例', 'Last scale')])
      this.ReaderChoice(2, this.t('页面布局', 'Page layout'),
        [this.t('连续滚动', 'Continuous'), this.t('双页', 'Spread')])
    }.width('100%').padding(12).backgroundColor(this.cardBackground).borderRadius(14)
    Text(this.t('下次打开 PDF 时生效。阅读位置与批注会自动保存。', 'Applies when opening a PDF. Progress and annotations are saved automatically.'))
      .fontSize(this.ui.caption).fontColor(this.fontSecondary).margin({ top: 10, bottom: 18 })
    Column() {
      this.IconRow($r('sys.symbol.book'), $r('app.color.icon_bg_teal'),
        $r('app.string.help_pdf_reading'), $r('app.string.settings_user_guide'), true, () => {
          this.readerHelp.open()
        })
    }.width('100%').borderRadius(14).backgroundColor(this.cardBackground)
  }

  private readerHelp: CustomDialogController = new CustomDialogController({
    builder: HelpGuideDialog({ initialPage: 4 }),
    customStyle: true,
    alignment: DialogAlignment.Center
  })

  @Builder
  private Details() {
    Column() {
      if (this.currentSection() === 0) {
        Row({ space: 14 }) {
          Image($r('app.media.startIcon'))
            .width(48).height(48).objectFit(ImageFit.Contain).borderRadius(12).clip(true)
            .draggable(false).accessibilityLevel('no')
          Column({ space: 4 }) {
            Text(this.t('阅读让知识彼此关联', 'Connecting ideas through reading')).fontSize(this.ui.body)
              .fontWeight(FontWeight.Medium).fontColor(this.fontPrimary)
            Text('Citeora').fontSize(this.ui.caption)
              .fontColor(this.fontSecondary)
          }.alignItems(HorizontalAlign.Start).layoutWeight(1)
        }.width('100%').padding({ left: 16, right: 16, top: this.ui.rowPadding + 7, bottom: this.ui.rowPadding + 7 })
        .backgroundColor(this.componentBackground).borderRadius(14).margin({ bottom: 14 })
        DisplaySettings()
        this.AppearanceSection()
        AppearanceOptions()
        SidebarOrderSettings()
        this.ColorSchemeSection()
        this.LanguageSection()
      } else if (this.currentSection() === 1) {
        this.StorageSection()
      } else if (this.currentSection() === 2) {
        this.ReadingSection()
      } else if (this.currentSection() === 6) {
        this.TransferSection()
        Column() {
          this.IconRow($r('sys.symbol.doc_text'), $r('app.color.icon_bg_blue'),
            $r('app.string.bibkey_rule_title'), $r('app.string.bibkey_settings_desc'),
            !this.migrating && !this.transferBusy, () => this.onBibRules())
        }.width('100%').backgroundColor(this.cardBackground).borderRadius(14)
      } else if (this.currentSection() === 8) {
        this.DownloadSection()
      } else {
        this.HelpSection()
        this.FooterSection()
      }
    }.width('100%').padding(this.ui.gutter).alignItems(HorizontalAlign.Start)
  }

  build() {
    if (this.backupOpen) {
      BackupCenter({
        openPicker: this.pickBackup, backSignal: this.backupBack,
        onReturn: () => { this.backupOpen = false },
        onRestore: (uri: string, digest: string, policy: string): Promise<void> =>
          this.restoreBackup(uri, digest, policy)
      })
    } else {
      this.settingsBody()
    }
  }

  @Builder
  private SettingsContent() {
    // Editors own their scroll areas and fixed actions. Keep each at the
    // same position in the component tree when the directory appears.
    if (this.currentSection() === 3) {
      TranslateConfigDialog({
        parentBack: !this.dualPane(),
        registerLeave: (handler: SectionLeave | null): void => this.bindEditor(3, handler),
        onRequestClose: (): void => this.serviceFinished(3)
      })
    } else if (this.currentSection() === 4) {
      AiConfigDialog({
        parentBack: !this.dualPane(),
        registerLeave: (handler: SectionLeave | null): void => this.bindEditor(4, handler),
        onRequestClose: (): void => this.serviceFinished(4)
      })
    } else if (this.currentSection() === 5) {
      CloudSyncDialog({
        embedded: true, parentBack: !this.dualPane(),
        registerLeave: (handler: SectionLeave | null): void => this.bindEditor(5, handler),
        onRequestClose: (): void => this.serviceFinished(5),
        onRestored: (): void => this.onRestored()
      })
    } else {
      Scroll(this.sectionScroll) {
        if (this.currentSection() < 0) {
          this.Sections()
        } else {
          this.Details()
        }
      }.width('100%').height('100%').align(Alignment.Top).scrollBar(BarState.Auto)
    }
  }

  @Builder
  private settingsBody() {
    Column() {
      Row() {
        if (this.dualPane()) {
          Text(this.t('设置', 'Settings')).fontSize(this.ui.heading).fontColor(this.fontPrimary)
            .fontWeight(FontWeight.Medium).width(this.fold.expanded ? '50%' : this.directoryWidth())
            .padding({ left: this.ui.gutter })
          Divider().vertical(true).color(this.dividerColor).height(this.ui.toolbar)
        } else if (this.sectionIndex >= 0) {
          Button('‹').fontSize(this.ui.heading + 2).width(this.ui.control).height(this.ui.control)
            .padding(0).fontColor(this.fontPrimary).backgroundColor(this.transparent)
            .accessibilityText(this.t('返回', 'Back')).onClick(() => this.back())
        }
        Text(this.currentSection() >= 0 ? this.sectionTitle(this.currentSection()) :
          this.t('设置', 'Settings')).fontSize(this.ui.heading).fontWeight(FontWeight.Medium)
          .fontColor(this.fontPrimary).layoutWeight(1).padding({ left: this.dualPane() || this.sectionIndex < 0 ?
            this.ui.gutter : 4 })
        Button('×').width(this.ui.control).height(this.ui.control).fontSize(this.ui.heading)
          .margin({ right: 6 })
          .backgroundColor(this.transparent).padding(0).fontColor(this.fontSecondary)
          .accessibilityText($r('app.string.btn_close')).onClick(() => this.requestExit())
      }.width('100%').constraintSize({ minHeight: this.ui.toolbar })
      .backgroundColor(this.componentBackground)
      Divider().color(this.dividerColor)
      Row() {
        if (this.dualPane()) {
          Scroll() {
            this.Sections()
          }.width(this.fold.expanded ? '50%' : this.directoryWidth())
          .height('100%').align(Alignment.Top)
          .backgroundColor(this.componentBackground).scrollBar(BarState.Auto)
          Divider().vertical(true).height('100%').color(this.dividerColor)
        }
        Column() {
          this.SettingsContent()
        }.layoutWeight(1).height('100%').clip(true)
      }.width('100%').layoutWeight(1)
    }.width('100%').height('100%').backgroundColor($r('app.color.settings_bg'))
  }

  private confirmSwitchToInternal(): void {
    this.getUIContext().showAlertDialog({
      title: $r('app.string.msg_switch_internal_title'),
      message: I18nUtil.getString(this.getUIContext().getHostContext() as Context,
        $r('app.string.msg_switch_internal_msg').id),
      primaryButton: { value: $r('app.string.btn_cancel'), action: () => {} },
      secondaryButton: {
        value: $r('app.string.btn_continue'),
        action: () => {
          this.switchToInternal()
        }
      }
    })
  }

  private async switchToInternal(): Promise<void> {
    if (this.transferBusy || this.migrating) return
    const context: common.UIAbilityContext =
      AppStorage.get<common.UIAbilityContext>('abilityContext') as common.UIAbilityContext
    this.migrateResult = ''
    AppStorage.setOrCreate<boolean>('storageMigrating', true)
    try {
      const result: StorageMigrationResult = await StorageService.migrateToSandbox(context)
      this.migrateSucceeded = result.success
      this.migrateResult = result.message
      if (result.success) {
        this.updateStorageFolderName()
        this.onConfigured()
        AppStorage.setOrCreate('externalPermissionLost', false)
      }
    } catch (e) {
      this.migrateSucceeded = false
      this.migrateResult = (e as Error).message
      hilog.error(0xA000, 'StorageSettings', `switchToInternal failed: ${(e as Error).message}`)
    } finally {
      AppStorage.setOrCreate<boolean>('storageMigrating', false)
    }
  }

  private async pickStorageFolder(): Promise<void> {
    if (this.transferBusy || this.migrating) return
    const context: common.UIAbilityContext = AppStorage.get<common.UIAbilityContext>('abilityContext') as common.UIAbilityContext
    try {
      const uri: string = await StorageService.pickStorageFolder(context)
      if (uri.length > 0 && !AppStorage.get<boolean>('transferBusy') && !AppStorage.get<boolean>('storageMigrating')) {
        this.migrateResult = ''
        AppStorage.setOrCreate<boolean>('storageMigrating', true)
        try {
          const result: StorageMigrationResult = await StorageService.migrateStorageLocation(uri, context)
          this.migrateSucceeded = result.success && result.oldDataRemoved
          this.migrateResult = result.message
          if (result.success) {
            this.updateStorageFolderName()
            this.onConfigured()
            // Reset permission lost flag after successful re-authorization
            AppStorage.setOrCreate('externalPermissionLost', false)
            if (StorageService.isNoPersistMode()) {
              try {
                this.getUIContext().getPromptAction().showToast({
                  message: $r('app.string.msg_storage_nopersist_hint')
                })
              } catch (_e) {
              }
            }
            if (this.requireSelection) {
              this.onRequestClose()
            }
          }
        } catch (e) {
          this.migrateSucceeded = false
          this.migrateResult = I18nUtil.format(this.getUIContext().getHostContext() as Context, $r('app.string.err_switch_failed').id, (e as Error).message)
        } finally {
          AppStorage.setOrCreate<boolean>('storageMigrating', false)
        }
      }
    } catch (e) {
      this.migrateSucceeded = false
      this.migrateResult = (e as Error).message
    }
  }

  private getReadableStorageUri(): string {
    try {
      let uri: string = decodeURIComponent(PreferencesUtil.getStorageUri())
      if (uri.startsWith('file://')) {
        uri = uri.substring(7)
      }
      return uri
    } catch (_e) {
      let uri: string = PreferencesUtil.getStorageUri()
      if (uri.startsWith('file://')) {
        uri = uri.substring(7)
      }
      return uri
    }
  }

  private async restoreBackup(selectedUri: string, digest: string, policy: string): Promise<void> {
    if (this.transferBusy || this.migrating || !digest || !selectedUri) return
    const ui = this.getUIContext()
    const context = ui.getHostContext() as common.UIAbilityContext
    await LibraryTransferTask.run('citeora', selectedUri, context,
      (progress: LibraryTransferProgress): Promise<LibraryTransferResult> =>
        LibraryTransferService.importLibraryFile(
          selectedUri, context, false, '', undefined, true,
          (title: string, local: string, incoming: string): Promise<boolean> => decideLegacyType(ui, title, local, incoming),
          (citation: string, candidates: string[]): Promise<boolean> => decideLegacyOwner(ui, citation, candidates),
          progress, undefined, digest, '', policy))
  }

  private async importZoteroLibrary(): Promise<void> {
    if (this.transferBusy || this.migrating) return
    this.pickerError = ''
    this.showAttachmentHelp = false
    const pcLike: boolean = this.isPcDevice
    const context: common.UIAbilityContext = AppStorage.get<common.UIAbilityContext>('abilityContext') as common.UIAbilityContext
    let selectedUri: string = ''
    try {
      // A Zotero export is a folder (the .rdf plus its files/ directory).
      // Folder selection authorizes the whole tree on PC/2-in-1; phones keep
      // the simpler file-level tap, where a docs-URI fallback still reaches
      // the sibling files/ directory of the picked .rdf.
      if (pcLike) {
        selectedUri = await this.pickZoteroExportFolder(context)
      } else {
        selectedUri = await this.pickSingleDocument(context, 'Zotero RDF (*.rdf)|.rdf')
      }
    } catch (e) {
      this.pickerError = (e as Error).message
      return
    }
    if (selectedUri.length === 0) return
    await LibraryTransferTask.run('zotero', selectedUri, context,
      (progress: LibraryTransferProgress): Promise<LibraryTransferResult> =>
        LibraryTransferService.importZoteroRdfFolder(
          selectedUri, context, !pcLike, progress))
  }

  private async importEndnoteLibrary(): Promise<void> {
    if (this.transferBusy || this.migrating) return
    this.pickerError = ''
    const context: common.UIAbilityContext = AppStorage.get<common.UIAbilityContext>('abilityContext') as common.UIAbilityContext
    let selectedUri: string = ''
    // An EndNote export travels with its attachment files (internal-pdf://
    // links resolve next to the XML). A single-file grant can read the XML
    // but NOT its siblings, so — like the Zotero flow — PC picks the whole
    // export FOLDER (tree authorization), phones keep the file tap where
    // the docs-URI fallback still reaches sibling directories.
    let endnotePickedFolder: boolean = false
    try {
      if (this.isPcDevice) {
        endnotePickedFolder = true
        selectedUri = await this.pickZoteroExportFolder(context)
      } else {
        // .xml export, .enl library and .enlx compressed library are all
        // accepted.
        const options: picker.DocumentSelectOptions = new picker.DocumentSelectOptions()
        options.maxSelectNumber = 1
        options.fileSuffixFilters = ['EndNote XML (.xml)|.xml', 'EndNote Library (.enl)|.enl', 'EndNote Library (.enlx)|.enlx']
        const documentPicker: picker.DocumentViewPicker = new picker.DocumentViewPicker(context)
        const uris: Array<string> = await documentPicker.select(options)
        selectedUri = uris.length > 0 ? uris[0] : ''
      }
    } catch (e) {
      this.pickerError = (e as Error).message
      return
    }
    if (selectedUri.length === 0) return
    await LibraryTransferTask.run('endnote', selectedUri, context,
      (progress: LibraryTransferProgress): Promise<LibraryTransferResult> =>
        LibraryTransferService.importEndnoteXmlFolder(
          selectedUri, context, !endnotePickedFolder, progress))
  }

  private async pickSingleDocument(
    context: common.UIAbilityContext,
    suffixFilter: string
  ): Promise<string> {
    const options: picker.DocumentSelectOptions = new picker.DocumentSelectOptions()
    options.maxSelectNumber = 1
    options.fileSuffixFilters = [suffixFilter]
    const documentPicker: picker.DocumentViewPicker = new picker.DocumentViewPicker(context)
    const uris: Array<string> = await documentPicker.select(options)
    return uris.length > 0 ? uris[0] : ''
  }

  /** Zotero exports are folders (.rdf + files/). Folder selection authorizes
   * the whole tree so attachment PDFs can actually be read and copied. */
  private async pickZoteroExportFolder(
    context: common.UIAbilityContext
  ): Promise<string> {
    const options: picker.DocumentSelectOptions = new picker.DocumentSelectOptions()
    FolderPickerHelper.applyFolderSelectMode(options)
    options.maxSelectNumber = 1
    const documentPicker: picker.DocumentViewPicker = new picker.DocumentViewPicker(context)
    const uris: Array<string> = await documentPicker.select(options)
    return uris.length > 0 ? uris[0] : ''
  }

  private applyThemeMode(mode: number): void {
    // mode: 0=dark, 1=light, 2=auto
    if (this.selectedThemeMode === mode) return
    this.selectedThemeMode = mode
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
        hilog.error(0xA000, 'StorageSettings', `applyThemeMode failed: ${(e as Error).message}`)
      }
    }
    PreferencesUtil.setColorMode(prefName)
    const isDark: boolean = resolveIsDark(mode)
    this.isDarkMode = isDark
    const schemeId: string = AppStorage.get<string>('currentColorScheme') ?? DEFAULT_SCHEME_ID
    applyThemeToAppStorage(schemeId, isDark)
    this.onThemeModeChange(mode)
  }

  @Builder
  private modeSample(dark: boolean) {
    Column({ space: 5 }) {
      Row().width('42%').height(4).borderRadius(2).backgroundColor(this.brandFill)
      Column({ space: 5 }) {
        Row().width('82%').height(4).borderRadius(2).backgroundColor(dark ? '#65718A' : '#CED7E6')
        Row().width('55%').height(4).borderRadius(2).backgroundColor(dark ? '#65718A' : '#CED7E6')
      }.width('100%').layoutWeight(1).alignItems(HorizontalAlign.Start).padding(5)
      .borderRadius({ topLeft: 5, topRight: 5 }).backgroundColor(dark ? '#343E4F' : '#FFFFFF')
    }.layoutWeight(1).height('100%').alignItems(HorizontalAlign.Start)
    .padding({ top: 9, left: 6, right: 6 }).backgroundColor(dark ? '#1B2230' : '#E8EDF5')
  }

  @Builder
  private modeChoice(mode: number, label: Resource) {
    Column({ space: 6 }) {
      Stack({ alignContent: Alignment.BottomEnd }) {
        Row() {
          if (mode !== 0) {
            this.modeSample(false)
          }
          if (mode !== 1) {
            this.modeSample(true)
          }
        }.width('100%').height('100%').borderRadius(8).clip(true)
        if (this.selectedThemeMode === mode) {
          SymbolGlyph($r('sys.symbol.checkmark')).fontSize(13).fontColor([this.fontOnBrand])
            .padding(3).borderRadius(10).backgroundColor(this.brandFill).margin(4)
        }
      }.width('100%').height(58).borderRadius(10).padding(2)
      .border({ width: 2, color: this.selectedThemeMode === mode ? this.fontAccent : this.transparent })
      Text(label).fontSize(this.ui.secondary).fontWeight(this.selectedThemeMode === mode ?
        FontWeight.Medium : FontWeight.Regular).fontColor(this.selectedThemeMode === mode ?
        this.fontAccent : this.fontPrimary).textAlign(TextAlign.Center).width('100%')
    }.layoutWeight(1).focusable(true).accessibilityGroup(true).accessibilityText(label)
    .accessibilitySelected(this.selectedThemeMode === mode).onClick(() => this.applyThemeMode(mode))
  }

  @Builder
  AppearanceSection() {
    Column({ space: 10 }) {
      Text(this.t('主题模式', 'Theme mode')).fontSize(this.ui.body).fontWeight(FontWeight.Medium)
        .fontColor(this.fontPrimary)
      Row({ space: 7 }) {
        this.modeChoice(2, $r('app.string.theme_follow_system'))
        this.modeChoice(1, $r('app.string.theme_light'))
        this.modeChoice(0, $r('app.string.theme_dark'))
      }.width('100%').alignItems(VerticalAlign.Top)
    }.width('100%').alignItems(HorizontalAlign.Start).padding(13)
    .backgroundColor(this.componentBackground).borderRadius({ topLeft: 16, topRight: 16 })
  }

  @Builder
  ColorSchemeSection() {
    Column({ space: 6 }) {
      Row({ space: 8 }) {
        Text(this.t('主题色', 'Accent color')).fontSize(this.ui.body).fontColor(this.fontPrimary)
          .fontWeight(FontWeight.Medium).layoutWeight(1)
        Text(this.schemeName(this.selectedSchemeId)).fontSize(this.ui.caption).fontColor(this.fontSecondary)
      }.width('100%').padding({ left: 6, right: 6 })
      Row() {
        ForEach(SCHEME_IDS, (id: string) => {
          this.SchemeItem(id)
        }, (id: string) => id)
      }.width('100%')
    }.width('100%').padding({ left: 8, right: 8, top: 12, bottom: 8 })
    .backgroundColor(this.componentBackground).borderRadius(16).margin({ bottom: 16 })
  }

  private languageIndex(): number {
    if (this.selectedLanguage === 'zh-Hans') return 0
    if (this.selectedLanguage === 'en-Latn-US') return 1
    return 2
  }

  @Builder
  LanguageSection() {
    Row() {
      SettingsChoiceRow({
        leadingIcon: $r('sys.symbol.translate'), label: $r('app.string.settings_section_language'),
        choices: [$r('app.string.settings_lang_chinese'), $r('app.string.settings_lang_english'),
          $r('app.string.settings_lang_follow_system')], current: this.languageIndex(),
        onChoose: (index: number) => this.applyLanguage(['zh-Hans', 'en-Latn-US', 'auto'][index])
      })
    }.width('100%').padding({ left: 14, right: 8, top: 4, bottom: 4 })
    .backgroundColor(this.componentBackground).borderRadius(16).margin({ bottom: 16 })
  }

  @Builder
  StorageSection() {
    Column() {
      Row({ space: 8 }) {
        Text($r('app.string.settings_section_storage'))
          .fontSize(this.ui.secondary)
          .fontColor($r('app.color.settings_group_title'))
        if (!this.isPcDevice) {
          Row({ space: 4 }) {
            SymbolGlyph($r('sys.symbol.info_circle'))
              .fontSize(12)
              .fontColor([this.fontTertiary])
            Text($r('app.string.storage_non_pc_notice'))
              .fontSize(this.ui.caption)
              .fontColor(this.fontTertiary)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
          .layoutWeight(1)
          .justifyContent(FlexAlign.End)
          .alignItems(VerticalAlign.Center)
        }
      }
      .width('100%')
      .margin({ bottom: 8 })
      .alignItems(VerticalAlign.Center)

      Column() {
        // Storage mode selector with a sliding highlight: sandbox vs external folder
        Stack({ alignContent: Alignment.TopStart }) {
          Row()
            .width('50%')
            .height('100%')
            .borderRadius(8)
            .backgroundColor(this.rowSelected)
            .translate({ x: this.storageExternalMode ? '100%' : '0' })
            .animation({ duration: 250, curve: Curve.EaseInOut })

          Row() {
            Column() {
              Text($r('app.string.settings_storage_internal'))
                .fontSize(this.ui.secondary)
                .fontColor(!this.storageExternalMode ?
                  $r('app.color.settings_title_text') : $r('app.color.settings_desc_text'))
            }
            .layoutWeight(1)
            .alignItems(HorizontalAlign.Center)
            .onClick(() => {
              if (!this.storageExternalMode || this.migrating || this.transferBusy) return
              this.confirmSwitchToInternal()
            })

            Column() {
              Text($r('app.string.settings_storage_external'))
                .fontSize(this.ui.secondary)
                .fontColor(!this.isPcDevice ? this.fontDisabled : this.storageExternalMode ?
                  $r('app.color.settings_title_text') : $r('app.color.settings_desc_text'))
            }
            .layoutWeight(1)
            .alignItems(HorizontalAlign.Center)
            .onClick(() => {
              if (!this.isPcDevice) {
                try {
                  this.getUIContext().getPromptAction().showToast({
                    message: $r('app.string.storage_non_pc_notice')
                  })
                } catch (_e) {
                }
                return
              }
              if (this.migrating || this.transferBusy) return
              if (!this.storageExternalMode) {
                this.pickStorageFolder()
              }
            })
          }
          .width('100%')
          .height('100%')
        }
        .width('100%')
        .height(this.ui.toolbar)
        .padding(4)
        .margin({ bottom: 8 })
        .backgroundColor($r('app.color.settings_seg_bg'))
        .borderRadius(10)

        if (this.storageExternalMode) {
          Text($r('app.string.welcome_mode_external_desc'))
            .fontSize(this.ui.caption)
            .fontColor($r('app.color.settings_desc_text'))
            .width('100%')
            .padding({ left: 16, right: 16, bottom: 6 })
            .transition(TransitionEffect.OPACITY.animation({ duration: 200 }))
        } else {
          Text($r('app.string.settings_storage_internal_desc'))
            .fontSize(this.ui.caption)
            .fontColor($r('app.color.settings_desc_text'))
            .width('100%')
            .padding({ left: 16, right: 16, bottom: 6 })
            .transition(TransitionEffect.OPACITY.animation({ duration: 200 }))
        }

        if (this.storageExternalMode) {
          this.IconRow($r('sys.symbol.folder'), $r('app.color.icon_bg_green'),
            $r('app.string.settings_storage_location'),
            this.storageFolderName.length > 0 ? this.getReadableStorageUri() : $r('app.string.settings_storage_subtitle'),
            true, () => {
              this.pickStorageFolder()
            })
        } else {
          this.IconRow($r('sys.symbol.doc_text'), $r('app.color.icon_bg_green'),
            $r('app.string.settings_storage_internal'),
            $r('app.string.settings_storage_internal_desc'),
            false, () => {
            })
        }

        if (StorageService.isNoPersistMode() && this.storageFolderName.length > 0) {
          Row() {
            SymbolGlyph($r('sys.symbol.info_circle'))
              .fontSize(14)
              .fontColor([this.fontTertiary])
              .margin({ right: 6 })
            Text($r('app.string.storage_no_persist_notice'))
              .fontSize(this.ui.caption)
              .fontColor(this.fontTertiary)
              .layoutWeight(1)
          }
          .width('100%')
          .padding({ left: 60, right: 16, top: 2, bottom: 4 })
          .alignItems(VerticalAlign.Center)
        }

        if (this.externalPermissionLost && this.storageFolderName.length > 0) {
          Row() {
            SymbolGlyph($r('sys.symbol.exclamationmark_triangle'))
              .fontSize(14)
              .fontColor([this.fontWarning])
              .margin({ right: 6 })
            Text($r('app.string.storage_permission_lost'))
              .fontSize(this.ui.caption)
              .fontColor(this.fontWarning)
              .layoutWeight(1)
            Button($r('app.string.storage_reauthorize'))
              .fontSize(this.ui.caption)
              .height(this.ui.control)
              .padding({ left: 10, right: 10 })
              .fontColor(Color.White)
              .backgroundColor(this.brandPrimary)
              .borderRadius(4)
              .onClick(() => {
                this.pickStorageFolder()
              })
          }
          .width('100%')
          .padding({ left: 60, right: 16, top: 2, bottom: 4 })
          .backgroundColor(this.warningBackground)
          .borderRadius(6)
          .margin({ left: 52, right: 16 })
          .alignItems(VerticalAlign.Center)
        }

        if (this.migrating) {
          Row() {
            LoadingProgress()
              .width(14)
              .height(14)
              .color($r('app.color.settings_group_title'))
            Text($r('app.string.msg_migrating'))
              .fontSize(this.ui.caption)
              .fontColor($r('app.color.settings_desc_text'))
              .margin({ left: 6 })
          }
          .width('100%')
          .padding({ left: 60, right: 16, bottom: 6 })
        }

        if (this.migrateResult.length > 0) {
          Text(this.migrateResult)
            .fontSize(this.ui.caption)
            .fontColor(this.migrateSucceeded ? $r('app.color.settings_desc_text') : $r('app.color.settings_desc_text'))
            .width('100%')
            .padding({ left: 60, right: 16, bottom: 6 })
        }

      }
      .width('100%')
      .backgroundColor($r('app.color.settings_card_bg'))
      .borderRadius(16)

      if (this.requireSelection && this.storageFolderName.length === 0) {
        Text($r('app.string.msg_first_select_storage'))
          .fontSize(this.ui.caption)
          .fontColor($r('app.color.settings_desc_text'))
          .width('100%')
          .textAlign(TextAlign.Center)
          .margin({ top: 8 })
      }
    }
    .width('100%')
    .margin({ bottom: 20 })
  }

  @Builder
  private TransferSection() {
    Column() {
        this.IconRow($r('sys.symbol.share'), $r('app.color.icon_bg_teal'),
          this.t('备份与恢复中心', 'Backup & restore'), this.t('创建完整备份、校验文件、预览恢复', 'Create, verify or preview a backup'),
          !this.transferBusy, () => {
            this.pickBackup = false
            this.backupOpen = true
          })
        Divider().color($r('app.color.settings_divider')).margin({ left: 60, right: 16 })

        this.IconRow($r('sys.symbol.square_and_arrow_down'), $r('app.color.icon_bg_indigo'),
          $r('app.string.settings_import_library'), $r('app.string.settings_import_subtitle'),
          !this.transferBusy, () => {
            this.pickBackup = true
            this.backupOpen = true
          })
        Divider().color($r('app.color.settings_divider')).margin({ left: 60, right: 16 })

        this.IconRow($r('sys.symbol.doc_text'), $r('app.color.icon_bg_purple'),
          $r('app.string.settings_import_zotero'), $r('app.string.settings_import_zotero_subtitle'),
          true, () => {
            this.importZoteroLibrary()
          })
        Divider().color($r('app.color.settings_divider')).margin({ left: 60, right: 16 })

        this.IconRow($r('sys.symbol.doc_plaintext'), $r('app.color.icon_bg_orange'),
          $r('app.string.settings_import_endnote'), $r('app.string.settings_import_endnote_subtitle'),
          true, () => {
            this.importEndnoteLibrary()
          })

        if (this.pickerError.length > 0) {
          Text(this.pickerError).fontSize(this.ui.secondary).fontColor(this.fontError)
            .width('100%').padding({ left: 16, right: 16, bottom: 12 })
        }
        if (this.transfer.started > 0) {
          Row({ space: 10 }) {
            if (this.transferBusy) {
              if (LibraryTransferTask.percent(this.transfer) >= 0) {
                Text(String(LibraryTransferTask.percent(this.transfer)) + '%')
                  .fontSize(this.ui.secondary).fontColor(this.brandPrimary)
              } else {
                LoadingProgress().width(18).height(18).color(this.brandPrimary)
              }
              Column({ space: 3 }) {
                Text(LibraryTransferTask.stage(this.transfer))
                  .fontSize(this.ui.secondary).fontColor(this.fontSecondary)
                if (LibraryTransferTask.counts(this.transfer, this.getUIContext().getHostContext() as Context)) {
                  Text(LibraryTransferTask.counts(this.transfer, this.getUIContext().getHostContext() as Context))
                    .fontSize(this.ui.caption).fontColor(this.fontSecondary)
                }
                if (this.transfer.directory && this.transfer.current) {
                  Text(this.transfer.current).fontSize(this.ui.caption).fontColor(this.fontSecondary)
                    .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
                }
              }.layoutWeight(1).alignItems(HorizontalAlign.Start)
            } else {
              Text(this.transfer.result)
                .fontSize(this.ui.secondary).layoutWeight(1).maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
                .fontColor(!this.transfer.success ? this.fontError :
                  this.transfer.failed > 0 ? this.fontWarning : this.fontSuccess)
            }
            Text($r('app.string.transfer_ui_details')).fontSize(this.ui.secondary).fontColor(this.brandPrimary)
          }
          .width('100%').padding({ left: 16, right: 16, bottom: 12, top: 8 })
          .constraintSize({ minHeight: 44 })
          .onClick(() => { LibraryTransferTask.show() })
        }

        if (this.transfer.kind === 'zotero' && !this.transferBusy && this.transfer.missing > 0) {
          Column() {
            Row() {
              Column() {
                Text(I18nUtil.format(this.getUIContext().getHostContext() as Context,
                  $r('app.string.storage_rdf_ref_pdfs').id,
                  this.missingZoteroReferences.toString(), this.missingZoteroAttachments.toString()))
                  .fontSize(this.ui.caption)
                  .fontWeight(FontWeight.Medium)
                  .fontColor($r('app.color.settings_desc_text'))
                  .width('100%')
                Text($r('app.string.storage_items_preserved'))
                  .fontSize(this.ui.caption)
                  .fontColor($r('app.color.settings_desc_text'))
                  .width('100%')
                  .margin({ top: 2 })
              }
              .layoutWeight(1)
              .alignItems(HorizontalAlign.Start)
            }
            .width('100%')

            Button(this.showAttachmentHelp ? $r('app.string.storage_collapse_steps') :
              $r('app.string.storage_how_to_fix_pdfs'))
              .fontSize(this.ui.caption)
              .height(26)
              .padding({ left: 10, right: 10 })
              .fontColor($r('app.color.settings_group_title'))
              .backgroundColor($r('app.color.settings_seg_bg'))
              .border({ width: 1, color: $r('app.color.settings_divider'), radius: 5 })
              .margin({ top: 6 })
              .onClick(() => {
                this.showAttachmentHelp = !this.showAttachmentHelp
              })

            if (this.showAttachmentHelp) {
              Column() {
                Text($r('app.string.storage_step1'))
                  .fontSize(this.ui.caption).fontColor($r('app.color.settings_desc_text')).width('100%')
                if (this.missingLinkedAttachments > 0 || this.missingExternalAttachments > 0) {
                  Text($r('app.string.storage_step2_linked'))
                    .fontSize(this.ui.caption).fontColor($r('app.color.settings_desc_text')).width('100%').margin({ top: 3 })
                } else {
                  Text($r('app.string.storage_step2_zotero_broken'))
                    .fontSize(this.ui.caption).fontColor($r('app.color.settings_desc_text')).width('100%').margin({ top: 3 })
                }
                if (this.missingStoredAttachments > 0) {
                  Text($r('app.string.storage_step3_stored'))
                    .fontSize(this.ui.caption).fontColor($r('app.color.settings_desc_text')).width('100%').margin({ top: 3 })
                }
                Text($r('app.string.storage_step4_reexport'))
                  .fontSize(this.ui.caption).fontColor($r('app.color.settings_desc_text')).width('100%').margin({ top: 3 })
                Text($r('app.string.storage_step5_copy'))
                  .fontSize(this.ui.caption).fontColor($r('app.color.settings_desc_text')).width('100%').margin({ top: 3 })
              }
              .width('100%')
              .alignItems(HorizontalAlign.Start)
              .margin({ top: 6 })
            }
          }
          .width('100%')
          .padding(10)
          .margin({ left: 16, right: 16, top: 4, bottom: 8 })
          .backgroundColor($r('app.color.settings_seg_bg'))
          .borderRadius(7)
          .alignItems(HorizontalAlign.Start)
        }
      }
      .width('100%')
      .backgroundColor($r('app.color.settings_card_bg'))
      .borderRadius(16)
      .margin({ bottom: 16 })
  }

  private downloadMessage(message: string): void {
    if (this.currentSection() !== 8) return
    try {
      this.getUIContext().getPromptAction().showToast({ message: message })
    } catch (_) {
      // The settings window can close before the system operation finishes.
    }
  }

  private async openWindowsRelease(): Promise<void> {
    if (this.openingRelease) return
    this.openingRelease = true
    try {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext | undefined
      if (!context) throw new Error('No ability context')
      await context.openLink(WINDOWS_RELEASE_URL, { appLinkingOnly: false })
    } catch (_) {
      this.downloadMessage(this.t('无法打开发布页，请复制链接到浏览器中打开。',
        'Could not open the release page. Copy the link and open it in a browser.'))
    } finally {
      this.openingRelease = false
    }
  }

  private async copyWindowsRelease(): Promise<void> {
    if (this.copyingRelease) return
    this.copyingRelease = true
    try {
      await pasteboard.getSystemPasteboard().setData(
        pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, WINDOWS_RELEASE_URL))
      this.downloadMessage(this.t('下载链接已复制', 'Download link copied'))
    } catch (_) {
      this.downloadMessage(this.t('复制失败，请选中链接手动复制。', 'Could not copy. Select the link and copy it manually.'))
    } finally {
      this.copyingRelease = false
    }
  }

  @Builder
  private DownloadSection() {
    Column({ space: 14 }) {
      Row({ space: 12 }) {
        Image($r('app.media.startIcon')).width(44).height(44).objectFit(ImageFit.Contain)
          .borderRadius(10).clip(true).draggable(false).accessibilityLevel('no')
        Column({ space: 4 }) {
          Text('Citeora for Windows').fontSize(this.ui.title).fontWeight(FontWeight.Medium)
            .fontColor(this.fontPrimary)
          Text(WINDOWS_VERSION + '  ·  Windows x64').fontSize(this.ui.secondary).fontColor(this.fontSecondary)
        }.alignItems(HorizontalAlign.Start).layoutWeight(1)
      }.width('100%')
      Divider().color(this.dividerColor)
      Column({ space: 6 }) {
        Text(this.t('用 Windows 电脑打开 GitHub 发布页，从「Assets」下载以下安装包。',
          'On your Windows PC, open the GitHub release page and select this installer under Assets.'))
          .fontSize(this.ui.body).fontColor(this.fontPrimary)
        Text(WINDOWS_INSTALLER).fontSize(this.ui.secondary).fontWeight(FontWeight.Medium)
          .fontColor(this.fontPrimary).wordBreak(WordBreak.BREAK_ALL).copyOption(CopyOptions.LocalDevice)
      }.width('100%').alignItems(HorizontalAlign.Start)
      Text(WINDOWS_RELEASE_URL).fontSize(this.ui.secondary).fontColor(this.fontSecondary)
        .width('100%').wordBreak(WordBreak.BREAK_ALL).copyOption(CopyOptions.LocalDevice)
        .padding(12).backgroundColor(this.inputBackground).borderRadius(10)
      GridRow({ columns: { xs: 1, sm: 2 }, gutter: { x: 10, y: 10 },
        breakpoints: { value: ['360vp'], reference: BreakpointsReference.ComponentSize } }) {
        GridCol() {
          Button({ type: ButtonType.Normal }) {
            Text(this.openingRelease ? this.t('正在打开…', 'Opening…') : this.t('打开发布页', 'Open release page'))
              .fontSize(this.ui.body).fontColor(this.fontOnBrand).textAlign(TextAlign.Center)
          }.width('100%').constraintSize({ minHeight: this.ui.control }).padding(8)
          .backgroundColor(this.brandFill).borderRadius(10).enabled(!this.openingRelease)
          .onClick(() => this.openWindowsRelease())
        }
        GridCol() {
          Button({ type: ButtonType.Normal }) {
            Text(this.copyingRelease ? this.t('正在复制…', 'Copying…') : this.t('复制链接', 'Copy link'))
              .fontSize(this.ui.body).fontColor(this.fontPrimary).textAlign(TextAlign.Center)
          }.width('100%').constraintSize({ minHeight: this.ui.control }).padding(8)
          .backgroundColor(this.accentBackground).borderRadius(10).enabled(!this.copyingRelease)
          .onClick(() => this.copyWindowsRelease())
        }
      }.width('100%')
    }.width('100%').alignItems(HorizontalAlign.Start).padding(16)
    .backgroundColor(this.cardBackground).borderRadius(14)
  }

  @Builder
  HelpSection() {
    Column() {
      Text($r('app.string.settings_section_help'))
        .fontSize(this.ui.secondary)
        .fontColor($r('app.color.settings_group_title'))
        .width('100%')
        .margin({ bottom: 8 })

      Column() {
        this.IconRow($r('sys.symbol.book'), $r('app.color.icon_bg_teal'),
          $r('app.string.settings_user_guide'), '', true, () => {
            this.onRequestClose()
            setTimeout(() => {
              AppStorage.setOrCreate<number>('openHelpGuide', Date.now())
            }, 180)
          })
        Divider().color($r('app.color.settings_divider')).margin({ left: 60, right: 16 })
        this.IconRow($r('sys.symbol.envelope'), $r('app.color.icon_bg_pink'),
          $r('app.string.settings_feedback'), '', true, () => {
            this.openFeedback()
          })
        Divider().color($r('app.color.settings_divider')).margin({ left: 60, right: 16 })
        Row() {
          Row() {
            SymbolGlyph($r('sys.symbol.info_circle'))
              .fontSize(18)
              .fontColor([$r('app.color.settings_body_text')])
          }
          .width(32)
          .height(32)
          .borderRadius(8)
          .backgroundColor($r('app.color.icon_bg_indigo'))
          .justifyContent(FlexAlign.Center)
          .alignItems(VerticalAlign.Center)

          Column() {
            Text($r('app.string.settings_about'))
              .fontSize(this.ui.title)
              .fontColor($r('app.color.settings_body_text'))
          }
          .layoutWeight(1)
          .margin({ left: 12 })
          .alignItems(HorizontalAlign.Start)

          Row() {
            Text($r('app.string.settings_version'))
              .fontSize(this.ui.caption)
              .fontColor($r('app.color.settings_value_text'))
              .margin({ right: 4 })
            Text(this.appVersionName.length > 0 ? this.appVersionName : '…')
              .fontSize(this.ui.caption)
              .fontColor($r('app.color.settings_value_text'))
          }
        }
        .width('100%')
        .padding({ left: 16, right: 16, top: 12, bottom: 12 })
        .alignItems(VerticalAlign.Center)
      }
      .width('100%')
      .backgroundColor($r('app.color.settings_card_bg'))
      .borderRadius(16)
    }
    .width('100%')
    .margin({ bottom: 20 })
  }

  @Builder
  FooterSection() {
    Column() {
      Text($r('app.string.help_icp_label'))
        .fontSize(this.ui.caption)
        .fontColor(this.fontAccent)
        .decoration({ type: TextDecorationType.Underline, color: this.fontAccent })
        .onClick(() => {
          const wantInfo: Want = {
            action: 'ohos.want.action.viewData',
            entities: ['entity.system.browsable'],
            uri: 'https://beian.miit.gov.cn'
          }
          const context: common.UIAbilityContext = AppStorage.get<common.UIAbilityContext>('abilityContext') as common.UIAbilityContext
          context.startAbility(wantInfo)
        })
      Text($r('app.string.settings_copyright'))
        .fontSize(this.ui.caption)
        .fontColor($r('app.color.settings_icp'))
        .margin({ top: 4 })
    }
    .width('100%')
    .alignItems(HorizontalAlign.Center)
    .margin({ top: 4, bottom: 12 })
  }

  @Builder
  IconRow(icon: Resource, iconBg: ResourceColor, title: ResourceStr, subtitle: ResourceStr,
    enabled: boolean, action: () => void) {
    Row() {
      Row() {
        SymbolGlyph(icon)
          .fontSize(18)
          .fontColor([$r('app.color.settings_body_text')])
      }
      .width(32)
      .height(32)
      .borderRadius(8)
      .backgroundColor(iconBg)
      .justifyContent(FlexAlign.Center)
      .alignItems(VerticalAlign.Center)

      Column() {
        Text(title)
          .fontSize(this.ui.title)
          .fontColor(enabled ? $r('app.color.settings_body_text') : $r('app.color.settings_desc_text'))
        Text(subtitle)
          .fontSize(this.ui.caption)
          .fontColor($r('app.color.settings_desc_text'))
          .maxLines(2)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .margin({ top: 2 })
      }
      .layoutWeight(1)
      .margin({ left: 12 })
      .alignItems(HorizontalAlign.Start)

      SymbolGlyph($r('sys.symbol.chevron_right'))
        .width(12)
        .fontSize(13)
        .fontColor([$r('app.color.settings_arrow')])
    }
    .width('100%')
    .padding({ left: 16, right: 16, top: 12, bottom: 12 })
    .alignItems(VerticalAlign.Center)
    .enabled(enabled && !this.transferBusy && !this.migrating)
    .onClick(() => {
      action()
    })
  }

  @Builder
  SchemeItem(schemeId: string) {
    Button({ type: ButtonType.Normal }) {
      Stack() {
        Row().width(27).height(27).borderRadius(14).backgroundColor(this.isDarkMode ?
          SCHEME_BRAND_COLORS_DARK[schemeId] : SCHEME_BRAND_COLORS[schemeId])
        if (this.selectedSchemeId === schemeId) {
          SymbolGlyph($r('sys.symbol.checkmark')).fontSize(17)
            .fontColor([this.isDarkMode ? '#101820' : '#FFFFFF'])
        }
      }.width(35).height(35).borderRadius(18)
      .border({ width: 2, color: this.selectedSchemeId === schemeId ? this.fontAccent : this.transparent })
    }.layoutWeight(1).height(Math.max(44, this.ui.control)).padding(0).borderRadius(12)
    .backgroundColor(this.transparent).accessibilityText(this.schemeName(schemeId))
    .accessibilitySelected(this.selectedSchemeId === schemeId)
    .onClick(() => this.applyColorScheme(schemeId))
  }

  private schemeName(id: string): string {
    if (PreferencesUtil.isAppLanguageZh()) return SCHEME_LABELS[id] ?? id
    const names: Record<string, string> = {
      'A': 'Academic blue', 'B': 'Teal', 'C': 'Violet', 'D': 'Burgundy', 'ocean': 'Ocean', 'amber': 'Amber'
    }
    return names[id] ?? id
  }

  private applyLanguage(lang: string): void {
    if (this.selectedLanguage === lang) return
    this.selectedLanguage = lang
    PreferencesUtil.setAppLanguage(lang)
    try {
      const context: common.UIAbilityContext = AppStorage.get<common.UIAbilityContext>('abilityContext') as common.UIAbilityContext
      if (lang === 'auto') {
        i18n.System.setAppPreferredLanguage('default')
        const sysLang: string = i18n.System.getSystemLanguage()
        context.getApplicationContext().setLanguage(sysLang)
      } else {
        i18n.System.setAppPreferredLanguage(lang)
        context.getApplicationContext().setLanguage(lang)
      }
    } catch (e) {
      hilog.error(0xA000, 'StorageSettings', `applyLanguage failed: ${(e as Error).message}`)
    }
  }

  private applyColorScheme(schemeId: string): void {
    if (this.selectedSchemeId === schemeId) return
    this.selectedSchemeId = schemeId
    PreferencesUtil.setColorScheme(schemeId)
    AppStorage.setOrCreate<string>('currentColorScheme', schemeId)
    this.isDarkMode = resolveIsDark(this.selectedThemeMode)
    applyThemeToAppStorage(schemeId, this.isDarkMode)
  }

  private openFeedback(): void {
    try {
      this.getUIContext().getPromptAction().showToast({ message: 'chengrui_zhou@163.com' })
    } catch (_e) {
    }
  }
}

@Component
export struct WelcomeStorageDialog {
  @StorageProp('layoutMetrics') ui: LayoutMetrics = new LayoutMetrics()
  @StorageLink('themeBrandPrimary') brandPrimary: string = ''
  @StorageLink('themeFontPrimary') fontPrimary: string = ''
  @StorageLink('themeFontSecondary') fontSecondary: string = ''
  @StorageLink('themeComponentBackground') componentBackground: string = ''
  @StorageLink('themeAccentBackground') accentBackground: string = ''
  @StorageLink('themeRowSelected') rowSelected: string = ''
  @StorageLink('themeDividerColor') dividerColor: string = ''
  @State picking: boolean = false
  /** 'internal' | 'external' */
  @State selectedMode: string = 'internal'
  @State chosenFolderName: string = ''
  private isPcDevice: boolean = deviceInfo.deviceType === '2in1' || deviceInfo.deviceType === 'pc'
  onConfigured: () => void = () => {}
  onSkip: () => void = () => {}

  build() {
    Column() {
      Scroll() {
        Column() {
          Text($r('app.string.welcome_title'))
            .fontSize(22)
            .fontWeight(FontWeight.Bold)
            .fontColor(this.fontPrimary)
            .margin({ bottom: 4 })

          SymbolGlyph($r('sys.symbol.folder_badge_plus'))
            .fontSize(44)
            .fontColor([this.brandPrimary])
            .margin({ top: 16, bottom: 16 })

          Text($r('app.string.welcome_storage_hint'))
            .fontSize(this.ui.title)
            .fontWeight(FontWeight.Medium)
            .fontColor(this.fontPrimary)
            .margin({ bottom: 6 })

          Text($r('app.string.welcome_storage_desc'))
            .fontSize(this.ui.secondary)
            .fontColor(this.fontSecondary)
            .margin({ bottom: 12 })

          if (!this.isPcDevice) {
            Row({ space: 7 }) {
              SymbolGlyph($r('sys.symbol.info_circle'))
                .fontSize(14)
                .fontColor([this.brandPrimary])
              Text($r('app.string.storage_non_pc_notice_detail'))
                .fontSize(this.ui.caption)
                .fontColor(this.fontSecondary)
                .layoutWeight(1)
            }
            .width('100%')
            .padding(10)
            .backgroundColor(this.accentBackground)
            .borderRadius(8)
            .alignItems(VerticalAlign.Center)
            .margin({ bottom: 14 })
          }

          // Sliding segmented mode selector: internal sandbox vs custom folder
          if (this.isPcDevice) {
            Stack({ alignContent: Alignment.TopStart }) {
            Row()
              .width('50%')
              .height('100%')
              .borderRadius(10)
              .backgroundColor(this.rowSelected)
              .translate({ x: this.selectedMode === 'external' ? '100%' : '0' })
              .animation({ duration: 250, curve: Curve.EaseInOut })

            Row() {
              Column() {
                SymbolGlyph($r('sys.symbol.doc_text'))
                  .fontSize(14)
                  .fontColor([this.fontPrimary])
                  .margin({ bottom: 2 })
                Text($r('app.string.settings_storage_internal'))
                  .fontSize(this.ui.secondary)
                  .fontWeight(FontWeight.Medium)
                  .fontColor(this.fontPrimary)
                  .maxLines(1)
              }
              .layoutWeight(1)
              .justifyContent(FlexAlign.Center)
              .alignItems(HorizontalAlign.Center)
              .onClick(() => {
                this.selectMode('internal')
              })

              Column() {
                SymbolGlyph($r('sys.symbol.folder'))
                  .fontSize(14)
                  .fontColor([this.fontPrimary])
                  .margin({ bottom: 2 })
                Text($r('app.string.settings_storage_external'))
                  .fontSize(this.ui.secondary)
                  .fontWeight(FontWeight.Medium)
                  .fontColor(this.fontPrimary)
                  .maxLines(1)
              }
              .layoutWeight(1)
              .justifyContent(FlexAlign.Center)
              .alignItems(HorizontalAlign.Center)
              .onClick(() => {
                this.selectMode('external')
              })
            }
            .width('100%')
            .height('100%')
            }
            .width('100%')
            .height(56)
            .backgroundColor($r('app.color.settings_seg_bg'))
            .borderRadius(12)
            .padding(4)
            .margin({ bottom: 12 })
          }

          if (this.selectedMode === 'internal') {
            Text($r('app.string.settings_storage_internal_desc'))
              .fontSize(this.ui.caption)
              .fontColor(this.fontSecondary)
              .transition(TransitionEffect.OPACITY.animation({ duration: 200 }))
          } else {
            Text($r('app.string.welcome_mode_external_desc'))
              .fontSize(this.ui.caption)
              .fontColor(this.fontSecondary)
              .transition(TransitionEffect.OPACITY.animation({ duration: 200 }))
          }

          if (this.chosenFolderName.length > 0) {
            Row({ space: 6 }) {
              SymbolGlyph($r('sys.symbol.checkmark_circle'))
                .fontSize(14)
                .fontColor([this.brandPrimary])
              Text(this.chosenFolderName)
                .fontSize(this.ui.caption)
                .fontColor(this.fontPrimary)
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
            }
            .margin({ top: 10 })
          }

        }.width('100%').alignItems(HorizontalAlign.Center).padding({ top: 14, bottom: 4 })
      }.width('100%').layoutWeight(1).align(Alignment.Top).scrollBar(BarState.Auto)

      if (this.selectedMode === 'external') {
        Button($r('app.string.welcome_btn_choose'))
          .width('100%')
          .height(44)
          .fontSize(this.ui.title)
          .fontWeight(FontWeight.Medium)
          .fontColor(Color.White)
          .backgroundColor(this.brandPrimary)
          .borderRadius(10)
          .margin({ top: 16 })
          .enabled(!this.picking)
          .onClick(() => {
            this.pickFolder()
          })
      } else {
        Button($r('app.string.welcome_btn_start'))
          .width('100%')
          .height(44)
          .fontSize(this.ui.title)
          .fontWeight(FontWeight.Medium)
          .fontColor(Color.White)
          .backgroundColor(this.brandPrimary)
          .borderRadius(10)
          .margin({ top: 16 })
          .enabled(!this.picking)
          .onClick(() => {
            this.completeInternal()
          })
      }

      Button($r('app.string.welcome_btn_later'))
        .width('100%')
        .height(44)
        .fontSize(this.ui.body)
        .fontWeight(FontWeight.Normal)
        .fontColor(this.fontSecondary)
        .backgroundColor(Color.Transparent)
        .margin({ top: 4 })
        .enabled(!this.picking)
        .onClick(() => {
          this.onSkip()
        })
    }
    .width('100%')
    .constraintSize({ maxHeight: 574 }).height('100%')
    .padding({ left: this.ui.gutter, right: this.ui.gutter, top: 6, bottom: 10 })
    .alignItems(HorizontalAlign.Center)
  }

  private selectMode(mode: string): void {
    if (this.picking) return
    if (this.selectedMode === mode) return
    this.selectedMode = mode
  }

  private completeInternal(): void {
    PreferencesUtil.setStorageMode('sandbox')
    PreferencesUtil.setStorageUri('')
    PreferencesUtil.setStorageNoPersist(false)
    this.onConfigured()
  }

  private async pickFolder(): Promise<void> {
    this.picking = true
    const context: common.UIAbilityContext = AppStorage.get<common.UIAbilityContext>('abilityContext') as common.UIAbilityContext
    try {
      const uri: string = await StorageService.pickStorageFolder(context)
      if (uri.length > 0) {
        const lastSlash: number = uri.lastIndexOf('/')
        const encodedName: string = lastSlash >= 0 ? uri.substring(lastSlash + 1) : uri
        try {
          this.chosenFolderName = decodeURIComponent(encodedName)
        } catch (_e) {
          this.chosenFolderName = encodedName
        }
        const result: StorageMigrationResult = await StorageService.migrateStorageLocation(uri, context)
          if (result.success) {
            try {
              this.getUIContext().getPromptAction().showToast({ message: $r('app.string.welcome_storage_set') })
            } catch (_e) {
            }
            if (StorageService.isNoPersistMode()) {
              try {
                this.getUIContext().getPromptAction().showToast({
                  message: $r('app.string.msg_storage_nopersist_hint')
                })
              } catch (_e) {
              }
            }
            this.onConfigured()
            return
          }
      }
    } catch (e) {
      hilog.error(0xA000, 'StorageSettings', `pickFolder: storage migration failed: ${(e as Error).message}`)
    }
    this.picking = false
  }
}
