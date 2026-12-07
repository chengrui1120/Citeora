import { PreferencesUtil } from '../utils/PreferencesUtil'
import { StorageMigrationResult, StorageService } from '../services/StorageService'
import { LlmService } from '../services/llm/LlmService'
import { AiConfigDialog } from './AiConfigDialog'
import { TranslateConfigDialog } from './TranslateConfigDialog'
import { LibraryTransferResult, LibraryTransferService } from '../services/LibraryTransferService'
import { common, ConfigurationConstant, Want, bundleManager } from '@kit.AbilityKit'
import { deviceInfo } from '@kit.BasicServicesKit'
import { Environment, fileIo as fs, picker } from '@kit.CoreFileKit'
import { hilog } from '@kit.PerformanceAnalysisKit'
import { I18nUtil } from '../utils/I18nUtil'
import { FolderPickerHelper } from '../utils/FolderPickerHelper'
import { i18n } from '@kit.LocalizationKit'
import { applyThemeToAppStorage, SCHEME_IDS, SCHEME_LABELS, SCHEME_BRAND_COLORS, SCHEME_BRAND_COLORS_DARK, SCHEME_ICON_BG_LIGHT, SCHEME_ICON_BG_DARK, DEFAULT_SCHEME_ID, resolveIsDark } from '../utils/ThemePalette'

@Component
export struct StorageSettingsDialog {
  @Prop requireSelection: boolean = false
  @Prop currentColorMode: number = 1
  @State storageFolderName: string = ''
  @State storageExternalMode: boolean = StorageService.isExternalStorage()
  @State aiFormat: string = 'openai'
  aiConfigController: CustomDialogController = new CustomDialogController({
    builder: AiConfigDialog(),
    alignment: DialogAlignment.Center,
    customStyle: true,
    autoCancel: true
  })
  translateConfigController: CustomDialogController = new CustomDialogController({
    builder: TranslateConfigDialog(),
    alignment: DialogAlignment.Center,
    customStyle: true,
    autoCancel: true
  })
  @State migrating: boolean = false
  @State migrateResult: string = ''
  @State migrateSucceeded: boolean = true
  @State transferBusy: boolean = false
  @State transferResult: string = ''
  @State transferSucceeded: boolean = true
  /** Live import progress published by LibraryTransferService via AppStorage. */
  @StorageProp('importProgressText') importProgressText: string = ''
  @StorageProp('importProgressPercent') importProgressPercent: number = -1
  @State missingZoteroAttachments: number = 0
  @State missingZoteroReferences: number = 0
  @State missingLinkedAttachments: number = 0
  @State missingStoredAttachments: number = 0
  @State missingExternalAttachments: number = 0
  @State showAttachmentHelp: boolean = false
  @State selectedThemeMode: number = 1
  @State selectedSchemeId: string = 'A'
  @State selectedLanguage: string = 'auto'
  @State isDarkMode: boolean = false
  @State appVersionName: string = ''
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
  onOpenCloudSync: () => void = () => {}

  aboutToAppear(): void {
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

   build() {
     Column() {
       Row() {
         Row().width(28).height(28)
         Text($r('app.string.dialog_storage_settings_title'))
           .fontSize(18)
           .fontWeight(FontWeight.Medium)
           .fontColor($r('app.color.settings_title_text'))
           .layoutWeight(1)
           .textAlign(TextAlign.Center)
         Row() {
           Text('✕')
             .fontSize(13)
             .fontColor($r('app.color.settings_desc_text'))
         }
         .width(28)
         .height(28)
         .borderRadius(14)
         .backgroundColor($r('app.color.settings_close_bg'))
         .justifyContent(FlexAlign.Center)
         .alignItems(VerticalAlign.Center)
         .onClick(() => {
           this.onRequestClose()
         })
        }
         .width('100%')
         .height(48)
          .padding({ left: 16, right: 16, top: 4, bottom: 4 })
          .alignItems(VerticalAlign.Center)
          .backgroundColor($r('app.color.settings_card_bg'))
          .border({ width: { bottom: 0.5 }, color: $r('app.color.settings_header_line') })

        Scroll() {
           Column() {
             this.AppearanceSection()
             this.ColorSchemeSection()
             this.LanguageSection()
            this.StorageSection()
            this.CloudSyncSection()
            this.HelpSection()
            this.FooterSection()
          }
          .width('100%')
        }
         .layoutWeight(1)
         .scrollBar(BarState.Auto)
         .backgroundColor($r('app.color.settings_bg'))
         .padding({ left: 12, right: 12, top: 8, bottom: 16 })
       }
        .width('100%')
        .backgroundColor($r('app.color.settings_bg'))
         .padding({ left: 0, right: 0, bottom: 0 })
   }


  @Builder
  aiFormatChip(key: string, label: string) {
    Text(label)
      .fontSize(10)
      .fontColor(this.aiFormat === key ? Color.White : this.fontSecondary)
      .padding({ left: 10, right: 10, top: 4, bottom: 4 })
      .borderRadius(10)
      .backgroundColor(this.aiFormat === key ? this.brandPrimary : this.buttonSecondaryBg)
      .onClick(() => {
        this.aiFormat = key
      })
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
    const context: common.UIAbilityContext =
      AppStorage.get<common.UIAbilityContext>('abilityContext') as common.UIAbilityContext
    this.migrating = true
    this.migrateResult = ''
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
    }
    this.migrating = false
  }

  private async pickStorageFolder(): Promise<void> {
    const context: common.UIAbilityContext = AppStorage.get<common.UIAbilityContext>('abilityContext') as common.UIAbilityContext
    try {
      const uri: string = await StorageService.pickStorageFolder(context)
      if (uri.length > 0) {
        this.migrating = true
        this.migrateResult = ''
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
        }
        this.migrating = false
      }
    } catch (e) {
      this.migrateSucceeded = false
      this.migrateResult = (e as Error).message
      this.migrating = false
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

  private async exportLibrary(): Promise<void> {
    const context: common.UIAbilityContext = AppStorage.get<common.UIAbilityContext>('abilityContext') as common.UIAbilityContext
    let selectedUri: string = ''
    try {
      const options: picker.DocumentSaveOptions = new picker.DocumentSaveOptions()
      options.newFileNames = ['Citeora-Library-' + Date.now().toString() + '.citeora']
      options.fileSuffixChoices = ['Citeora 文库备份 (*.citeora)|.citeora']
      const documentPicker: picker.DocumentViewPicker = new picker.DocumentViewPicker(context)
      const uris: Array<string> = await documentPicker.save(options)
      selectedUri = uris.length > 0 ? uris[0] : ''
    } catch (e) {
      this.transferSucceeded = false
      this.transferResult = (e as Error).message
      return
    }
    if (selectedUri.length === 0) return
    this.transferBusy = true
    this.transferResult = ''
    try {
      const result: LibraryTransferResult = await LibraryTransferService.exportLibraryFile(selectedUri, context)
      this.transferSucceeded = result.success
      this.transferResult = result.message
      if (result.success && result.archivePath.length > 0) {
        const locationLabel: string = I18nUtil.getString(
          this.getUIContext().getHostContext() as Context,
          $r('app.string.storage_save_location').id)
        this.transferResult += '\n' + locationLabel + result.archivePath
      }
    } catch (e) {
      this.transferSucceeded = false
       this.transferResult = I18nUtil.format(this.getUIContext().getHostContext() as Context, $r('app.string.err_export_failed').id, (e as Error).message)
    }
    LibraryTransferService.clearImportProgress()
    this.transferBusy = false
  }

  private async importLibrary(): Promise<void> {
    const context: common.UIAbilityContext = AppStorage.get<common.UIAbilityContext>('abilityContext') as common.UIAbilityContext
    let selectedUri: string = ''
    try {
      selectedUri = await this.pickSingleDocument(context,
        'Citeora 文库备份 (*.citeora, *.zip)|.citeora,.zip')
    } catch (e) {
      this.transferSucceeded = false
      this.transferResult = (e as Error).message
      return
    }
    if (selectedUri.length === 0) return
    this.transferBusy = true
    this.transferResult = ''
    try {
      const result: LibraryTransferResult = await LibraryTransferService.importLibraryFile(selectedUri, context)
      this.finishTransfer(result)
    } catch (e) {
      this.transferSucceeded = false
       this.transferResult = I18nUtil.format(this.getUIContext().getHostContext() as Context, $r('app.string.err_import_failed').id, (e as Error).message)
    }
    LibraryTransferService.clearImportProgress()
    this.transferBusy = false
  }

  private async importZoteroLibrary(): Promise<void> {
    const context: common.UIAbilityContext = AppStorage.get<common.UIAbilityContext>('abilityContext') as common.UIAbilityContext
    let selectedUri: string = ''
    try {
      // A Zotero export is a folder (the .rdf plus its files/ directory).
      // Folder selection authorizes the whole tree on PC/2-in-1; phones keep
      // the simpler file-level tap, where a docs-URI fallback still reaches
      // the sibling files/ directory of the picked .rdf.
      const pcLike: boolean = this.isPcDevice
      if (pcLike) {
        this.zoteroPickedFolder = true
        selectedUri = await this.pickZoteroExportFolder(context)
      } else {
        this.zoteroPickedFolder = false
        selectedUri = await this.pickSingleDocument(context, 'Zotero RDF (*.rdf)|.rdf')
      }
    } catch (e) {
      this.transferSucceeded = false
      this.transferResult = (e as Error).message
      return
    }
    if (selectedUri.length === 0) return
    this.transferBusy = true
    this.transferResult = ''
    this.resetZoteroMissingState()
    try {
      const result: LibraryTransferResult = await LibraryTransferService.importZoteroRdfFolder(
        selectedUri, context, !this.zoteroPickedFolder)
      this.missingZoteroAttachments = result.missingAttachments
      this.missingZoteroReferences = result.pdfAttachmentReferences
      this.missingLinkedAttachments = result.missingLinkedAttachments
      this.missingStoredAttachments = result.missingStoredAttachments
      this.missingExternalAttachments = result.missingExternalAttachments
      this.finishTransfer(result)
    } catch (e) {
      this.transferSucceeded = false
       this.transferResult = I18nUtil.format(this.getUIContext().getHostContext() as Context, $r('app.string.transfer_zotero_failed').id, (e as Error).message)
    }
    LibraryTransferService.clearImportProgress()
    this.transferBusy = false
  }

  private async importEndnoteLibrary(): Promise<void> {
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
      this.transferSucceeded = false
      this.transferResult = (e as Error).message
      return
    }
    if (selectedUri.length === 0) return
    this.transferBusy = true
    this.transferResult = ''
    this.resetZoteroMissingState()
    try {
      const result: LibraryTransferResult = await LibraryTransferService.importEndnoteXmlFolder(
        selectedUri, context, !endnotePickedFolder)
      this.finishTransfer(result)
    } catch (e) {
      this.transferSucceeded = false
      this.transferResult = I18nUtil.format(this.getUIContext().getHostContext() as Context,
        $r('app.string.transfer_endnote_failed').id, (e as Error).message)
    }
    LibraryTransferService.clearImportProgress()
    this.transferBusy = false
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
  private zoteroPickedFolder: boolean = false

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

  private resetZoteroMissingState(): void {
    this.missingZoteroAttachments = 0
    this.missingZoteroReferences = 0
    this.missingLinkedAttachments = 0
    this.missingStoredAttachments = 0
    this.missingExternalAttachments = 0
    this.showAttachmentHelp = false
  }

  private finishTransfer(result: LibraryTransferResult): void {
    this.transferSucceeded = result.success
    this.transferResult = result.message
    // Always bump version counters after a transfer attempt, because even a
    // rolled-back import may have partially mutated the database, and the
    // sidebar needs to refresh to reflect current state.
    const currentLocalVersion: number = AppStorage.get<number>('localDataVersion') ?? 0
    AppStorage.setOrCreate<number>('localDataVersion', currentLocalVersion + 1)
    const currentFeedVersion: number = AppStorage.get<number>('feedDataVersion') ?? 0
    AppStorage.setOrCreate<number>('feedDataVersion', currentFeedVersion + 1)
    const currentWebsiteVersion: number = AppStorage.get<number>('websiteDataVersion') ?? 0
    AppStorage.setOrCreate<number>('websiteDataVersion', currentWebsiteVersion + 1)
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
  AppearanceSection() {
    Column() {
      Text($r('app.string.settings_section_appearance'))
        .fontSize(13)
        .fontColor($r('app.color.settings_group_title'))
        .width('100%')
        .margin({ bottom: 8 })

      Column() {
        Row() {
          Text($r('app.string.title_appearance_mode'))
            .fontSize(15)
            .fontColor($r('app.color.settings_body_text'))

          Row() {
            Text($r('app.string.theme_light'))
              .fontSize(11)
              .fontWeight(this.selectedThemeMode === 1 ? FontWeight.Medium : FontWeight.Normal)
              .fontColor(this.selectedThemeMode === 1 ? $r('app.color.settings_title_text') : $r('app.color.settings_desc_text'))
              .padding({ left: 10, right: 10, top: 3, bottom: 3 })
              .borderRadius(6)
              .backgroundColor(this.selectedThemeMode === 1 ? this.rowSelected : $r('app.color.transparent'))
              .onClick(() => {
                this.applyThemeMode(1)
              })

            Text($r('app.string.theme_dark'))
              .fontSize(11)
              .fontWeight(this.selectedThemeMode === 0 ? FontWeight.Medium : FontWeight.Normal)
              .fontColor(this.selectedThemeMode === 0 ? $r('app.color.settings_title_text') : $r('app.color.settings_desc_text'))
              .padding({ left: 10, right: 10, top: 3, bottom: 3 })
              .borderRadius(6)
              .backgroundColor(this.selectedThemeMode === 0 ? this.rowSelected : $r('app.color.transparent'))
              .onClick(() => {
                this.applyThemeMode(0)
              })

            Text($r('app.string.theme_follow_system'))
              .fontSize(11)
              .fontWeight(this.selectedThemeMode === 2 ? FontWeight.Medium : FontWeight.Normal)
              .fontColor(this.selectedThemeMode === 2 ? $r('app.color.settings_title_text') : $r('app.color.settings_desc_text'))
              .padding({ left: 10, right: 10, top: 3, bottom: 3 })
              .borderRadius(6)
              .backgroundColor(this.selectedThemeMode === 2 ? this.rowSelected : $r('app.color.transparent'))
              .onClick(() => {
                this.applyThemeMode(2)
              })
          }
          .backgroundColor($r('app.color.settings_seg_bg'))
          .borderRadius(8)
          .padding(2)
        }
        .width('100%')
        .justifyContent(FlexAlign.SpaceBetween)
        .alignItems(VerticalAlign.Center)
      }
      .width('100%')
      .padding(12)
      .backgroundColor($r('app.color.settings_card_bg'))
      .borderRadius(16)
      .margin({ left: 12, right: 12 })
    }
    .width('100%')
    .margin({ bottom: 20 })
  }

  @Builder
  ColorSchemeSection() {
    Column() {
      Text($r('app.string.title_color_scheme'))
        .fontSize(13)
        .fontColor($r('app.color.settings_group_title'))
        .width('100%')
        .margin({ bottom: 8 })

      Row({ space: 12 }) {
        this.SchemeItem('A')
        this.SchemeItem('B')
        this.SchemeItem('C')
        this.SchemeItem('D')
      }
      .width('100%')
      .padding(12)
      .backgroundColor($r('app.color.settings_card_bg'))
      .borderRadius(16)
      .margin({ left: 12, right: 12 })
    }
    .width('100%')
    .margin({ bottom: 20 })
  }

  @Builder
  LanguageSection() {
    Column() {
      Text($r('app.string.settings_section_language'))
        .fontSize(13)
        .fontColor($r('app.color.settings_group_title'))
        .width('100%')
        .margin({ bottom: 8, left: 12, right: 12 })

      Row({ space: 8 }) {
        Column() {
          Text($r('app.string.settings_lang_chinese'))
            .fontSize(13)
            .fontColor(this.selectedLanguage === 'zh-Hans' ? $r('app.color.settings_title_text') : $r('app.color.settings_desc_text'))
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Center)
        .padding({ top: 8, bottom: 8 })
        .borderRadius(8)
        .backgroundColor(this.selectedLanguage === 'zh-Hans' ? this.rowSelected : $r('app.color.settings_seg_bg'))
        .onClick(() => {
          this.applyLanguage('zh-Hans')
        })

        Column() {
          Text($r('app.string.settings_lang_english'))
            .fontSize(13)
            .fontColor(this.selectedLanguage === 'en-Latn-US' ? $r('app.color.settings_title_text') : $r('app.color.settings_desc_text'))
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Center)
        .padding({ top: 8, bottom: 8 })
        .borderRadius(8)
        .backgroundColor(this.selectedLanguage === 'en-Latn-US' ? this.rowSelected : $r('app.color.settings_seg_bg'))
        .onClick(() => {
          this.applyLanguage('en-Latn-US')
        })

        Column() {
          Text($r('app.string.settings_lang_follow_system'))
            .fontSize(13)
            .fontColor(this.selectedLanguage === 'auto' ? $r('app.color.settings_title_text') : $r('app.color.settings_desc_text'))
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Center)
        .padding({ top: 8, bottom: 8 })
        .borderRadius(8)
        .backgroundColor(this.selectedLanguage === 'auto' ? this.rowSelected : $r('app.color.settings_seg_bg'))
        .onClick(() => {
          this.applyLanguage('auto')
        })
      }
      .width('100%')
      .padding(12)
      .backgroundColor($r('app.color.settings_card_bg'))
      .borderRadius(16)
      .margin({ left: 12, right: 12 })
    }
    .width('100%')
    .margin({ bottom: 20 })
  }

  @Builder
  StorageSection() {
    Column() {
      Row({ space: 8 }) {
        Text($r('app.string.settings_section_storage'))
          .fontSize(13)
          .fontColor($r('app.color.settings_group_title'))
        if (!this.isPcDevice) {
          Row({ space: 4 }) {
            SymbolGlyph($r('sys.symbol.info_circle'))
              .fontSize(12)
              .fontColor([this.fontTertiary])
            Text($r('app.string.storage_non_pc_notice'))
              .fontSize(10)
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
                .fontSize(13)
                .fontColor(!this.storageExternalMode ?
                  $r('app.color.settings_title_text') : $r('app.color.settings_desc_text'))
            }
            .layoutWeight(1)
            .alignItems(HorizontalAlign.Center)
            .onClick(() => {
              if (!this.storageExternalMode || this.migrating) return
              this.confirmSwitchToInternal()
            })

            Column() {
              Text($r('app.string.settings_storage_external'))
                .fontSize(13)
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
              if (this.migrating) return
              if (!this.storageExternalMode) {
                this.pickStorageFolder()
              }
            })
          }
          .width('100%')
          .height('100%')
        }
        .width('100%')
        .height(40)
        .padding(4)
        .margin({ bottom: 8 })
        .backgroundColor($r('app.color.settings_seg_bg'))
        .borderRadius(10)

        if (this.storageExternalMode) {
          Text($r('app.string.welcome_mode_external_desc'))
            .fontSize(11)
            .fontColor($r('app.color.settings_desc_text'))
            .width('100%')
            .padding({ left: 16, right: 16, bottom: 6 })
            .transition(TransitionEffect.OPACITY.animation({ duration: 200 }))
        } else {
          Text($r('app.string.settings_storage_internal_desc'))
            .fontSize(11)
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
              .fontSize(11)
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
              .fontSize(11)
              .fontColor(this.fontWarning)
              .layoutWeight(1)
            Button($r('app.string.storage_reauthorize'))
              .fontSize(11)
              .height(24)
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
              .fontSize(11)
              .fontColor($r('app.color.settings_desc_text'))
              .margin({ left: 6 })
          }
          .width('100%')
          .padding({ left: 60, right: 16, bottom: 6 })
        }

        if (this.migrateResult.length > 0) {
          Text(this.migrateResult)
            .fontSize(11)
            .fontColor(this.migrateSucceeded ? $r('app.color.settings_desc_text') : $r('app.color.settings_desc_text'))
            .width('100%')
            .padding({ left: 60, right: 16, bottom: 6 })
        }

        Divider().color($r('app.color.settings_divider')).margin({ left: 60, right: 16 })

        Divider().color($r('app.color.settings_divider')).margin({ left: 60, right: 16 })

        Divider().color($r('app.color.settings_divider')).margin({ left: 60, right: 16 })

        this.IconRow($r('sys.symbol.doc_text'), $r('app.color.icon_bg_indigo'),
          $r('app.string.settings_ai_title'),
          $r('app.string.settings_ai_subtitle'),
          true, () => {
            this.aiConfigController.open()
          })

        Divider().color($r('app.color.settings_divider')).margin({ left: 60, right: 16 })

        this.IconRow($r('sys.symbol.translate'), $r('app.color.icon_bg_blue'),
          $r('app.string.settings_translate_title'),
          $r('app.string.settings_translate_subtitle'),
          true, () => {
            this.translateConfigController.open()
          })

        Divider().color($r('app.color.settings_divider')).margin({ left: 60, right: 16 })

        this.IconRow($r('sys.symbol.share'), $r('app.color.icon_bg_teal'),
          $r('app.string.settings_export_library'), $r('app.string.settings_export_subtitle'),
          !this.transferBusy, () => {
            this.exportLibrary()
          })
        Divider().color($r('app.color.settings_divider')).margin({ left: 60, right: 16 })

        this.IconRow($r('sys.symbol.square_and_arrow_down'), $r('app.color.icon_bg_indigo'),
          $r('app.string.settings_import_library'), $r('app.string.settings_import_subtitle'),
          !this.transferBusy, () => {
            this.importLibrary()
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

        if (this.transferBusy) {
          Column({ space: 4 }) {
            Row() {
              LoadingProgress()
                .width(14)
                .height(14)
                .color($r('app.color.settings_group_title'))
              Text(this.importProgressText.length > 0 ? this.importProgressText :
                $r('app.string.msg_processing_library'))
                .fontSize(11)
                .fontColor($r('app.color.settings_desc_text'))
                .margin({ left: 6 })
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
            }
            .width('100%')
            .alignItems(VerticalAlign.Center)

            if (this.importProgressPercent >= 0) {
              Progress({ value: this.importProgressPercent, total: 100, type: ProgressType.Linear })
                .width('100%')
                .height(4)
                .color(this.brandPrimary)
                .backgroundColor($r('app.color.settings_divider'))
                .borderRadius(2)
            }
          }
          .width('100%')
          .padding({ left: 60, right: 16, top: 4, bottom: 6 })
          .alignItems(HorizontalAlign.Start)
        }

        if (this.transferResult.length > 0) {
          Text(this.transferResult)
            .fontSize(11)
            .fontColor(this.transferSucceeded ? $r('app.color.settings_desc_text') : $r('app.color.settings_desc_text'))
            .width('100%')
            .padding({ left: 60, right: 16, bottom: 6 })
        }

        if (this.missingZoteroAttachments > 0) {
          Column() {
            Row() {
              Column() {
                Text(I18nUtil.format(this.getUIContext().getHostContext() as Context,
                  $r('app.string.storage_rdf_ref_pdfs').id,
                  this.missingZoteroReferences.toString(), this.missingZoteroAttachments.toString()))
                  .fontSize(11)
                  .fontWeight(FontWeight.Medium)
                  .fontColor($r('app.color.settings_desc_text'))
                  .width('100%')
                Text($r('app.string.storage_items_preserved'))
                  .fontSize(10)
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
              .fontSize(10)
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
                  .fontSize(10).fontColor($r('app.color.settings_desc_text')).lineHeight(16).width('100%')
                if (this.missingLinkedAttachments > 0 || this.missingExternalAttachments > 0) {
                  Text($r('app.string.storage_step2_linked'))
                    .fontSize(10).fontColor($r('app.color.settings_desc_text')).lineHeight(16).width('100%').margin({ top: 3 })
                } else {
                  Text($r('app.string.storage_step2_zotero_broken'))
                    .fontSize(10).fontColor($r('app.color.settings_desc_text')).lineHeight(16).width('100%').margin({ top: 3 })
                }
                if (this.missingStoredAttachments > 0) {
                  Text($r('app.string.storage_step3_stored'))
                    .fontSize(10).fontColor($r('app.color.settings_desc_text')).lineHeight(16).width('100%').margin({ top: 3 })
                }
                Text($r('app.string.storage_step4_reexport'))
                  .fontSize(10).fontColor($r('app.color.settings_desc_text')).lineHeight(16).width('100%').margin({ top: 3 })
                Text($r('app.string.storage_step5_copy'))
                  .fontSize(10).fontColor($r('app.color.settings_desc_text')).lineHeight(16).width('100%').margin({ top: 3 })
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
      .margin({ left: 12, right: 12 })

      if (this.requireSelection && this.storageFolderName.length === 0) {
        Text($r('app.string.msg_first_select_storage'))
          .fontSize(11)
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
  CloudSyncSection() {
    Column() {
      Row({ space: 8 }) {
        Text($r('app.string.settings_section_cloud'))
          .fontSize(13)
          .fontColor($r('app.color.settings_group_title'))
      }
      .width('100%')
      .margin({ bottom: 8 })
      .alignItems(VerticalAlign.Center)

      Column() {
        Row({ space: 10 }) {
          SymbolGlyph($r('sys.symbol.icloud'))
            .fontSize(20)
            .fontColor([this.brandPrimary])
            .margin({ left: 4 })
          Column({ space: 2 }) {
            Text($r('app.string.cloud_sync_entry'))
              .fontSize(13)
              .fontColor($r('app.color.settings_title_text'))
            Text($r('app.string.cloud_sync_entry_desc'))
              .fontSize(10)
              .fontColor($r('app.color.settings_desc_text'))
              .maxLines(2)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
          .layoutWeight(1)
          .alignItems(HorizontalAlign.Start)

          SymbolGlyph($r('sys.symbol.chevron_right'))
            .width(12)
            .fontSize(13)
            .fontColor([this.fontTertiary])
        }
        .width('100%')
        .padding(10)
        .borderRadius(8)
        .onClick(() => {
          this.onOpenCloudSync()
        })
      }
      .width('100%')
      .backgroundColor($r('app.color.settings_card_bg'))
      .borderRadius(16)
      .margin({ left: 12, right: 12 })
    }
    .width('100%')
    .margin({ bottom: 20 })
  }

  @Builder
  HelpSection() {
    Column() {
      Text($r('app.string.settings_section_help'))
        .fontSize(13)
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
              .fontSize(15)
              .fontColor($r('app.color.settings_body_text'))
          }
          .layoutWeight(1)
          .margin({ left: 12 })
          .alignItems(HorizontalAlign.Start)

          Row() {
            Text($r('app.string.settings_version'))
              .fontSize(12)
              .fontColor($r('app.color.settings_value_text'))
              .margin({ right: 4 })
            Text(this.appVersionName.length > 0 ? this.appVersionName : '…')
              .fontSize(12)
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
      .margin({ left: 12, right: 12 })
    }
    .width('100%')
    .margin({ bottom: 20 })
  }

  @Builder
  FooterSection() {
    Column() {
      Text($r('app.string.help_icp_label'))
        .fontSize(10)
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
        .fontSize(10)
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
          .fontSize(15)
          .fontColor(enabled ? $r('app.color.settings_body_text') : $r('app.color.settings_desc_text'))
        Text(subtitle)
          .fontSize(11)
          .fontColor($r('app.color.settings_desc_text'))
          .maxLines(1)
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
    Column() {
      Row() {
        Column()
          .width(30)
          .height(30)
          .borderRadius(15)
          .backgroundColor(this.isDarkMode ?
            (SCHEME_BRAND_COLORS_DARK[schemeId] ?? '#999999') :
            (SCHEME_BRAND_COLORS[schemeId] ?? '#999999'))
      }
      .justifyContent(FlexAlign.Center)
      .borderWidth(this.selectedSchemeId === schemeId ? 2.5 : 0)
      .borderColor($r('app.color.settings_title_text'))
      .borderRadius(16)
      .width(32)
      .height(32)

      Text(SCHEME_LABELS[schemeId] ?? schemeId)
        .fontSize(10)
        .fontWeight(this.selectedSchemeId === schemeId ? FontWeight.Medium : FontWeight.Normal)
        .fontColor(this.selectedSchemeId === schemeId ? $r('app.color.settings_body_text') : $r('app.color.settings_desc_text'))
        .margin({ top: 6 })
    }
    .layoutWeight(1)
    .alignItems(HorizontalAlign.Center)
    .padding({ top: 10, bottom: 10 })
    .onClick(() => {
      this.applyColorScheme(schemeId)
    })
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
        .fontSize(16)
        .fontWeight(FontWeight.Medium)
        .fontColor(this.fontPrimary)
        .margin({ bottom: 6 })

      Text($r('app.string.welcome_storage_desc'))
        .fontSize(13)
        .fontColor(this.fontSecondary)
        .margin({ bottom: 12 })

      if (!this.isPcDevice) {
        Row({ space: 7 }) {
          SymbolGlyph($r('sys.symbol.info_circle'))
            .fontSize(14)
            .fontColor([this.brandPrimary])
          Text($r('app.string.storage_non_pc_notice_detail'))
            .fontSize(12)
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
              .fontSize(13)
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
              .fontSize(13)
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
          .fontSize(12)
          .fontColor(this.fontSecondary)
          .transition(TransitionEffect.OPACITY.animation({ duration: 200 }))
      } else {
        Text($r('app.string.welcome_mode_external_desc'))
          .fontSize(12)
          .fontColor(this.fontSecondary)
          .transition(TransitionEffect.OPACITY.animation({ duration: 200 }))
      }

      if (this.chosenFolderName.length > 0) {
        Row({ space: 6 }) {
          SymbolGlyph($r('sys.symbol.checkmark_circle'))
            .fontSize(14)
            .fontColor([this.brandPrimary])
          Text(this.chosenFolderName)
            .fontSize(12)
            .fontColor(this.fontPrimary)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .margin({ top: 10 })
      }

      if (this.selectedMode === 'external') {
        Button($r('app.string.welcome_btn_choose'))
          .width('100%')
          .height(44)
          .fontSize(16)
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
          .fontSize(16)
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
        .fontSize(14)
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
    .padding({ left: 28, right: 28, top: 32, bottom: 28 })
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
