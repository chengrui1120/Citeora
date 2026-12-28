import { LayoutMetrics } from '../utils/LayoutMetrics'
import { SettingsChoiceRow } from './SettingsChoiceRow'
import { SyncProgress } from './CloudSyncOverlay'
import { CloudSyncFailure, CloudSyncFeedback } from '../model/CloudSyncFailure'
import { CloudSyncService, CloudSyncResult, CloudTaskSnapshot, RestoreStatusInfo } from '../services/CloudSyncService'
import { PreferencesUtil } from '../utils/PreferencesUtil'
import { I18nUtil } from '../utils/I18nUtil'
import common from '@ohos.app.ability.common'
import { Want } from '@kit.AbilityKit'

interface WebDavFields {
  server: string
  user: string
  remoteDir: string
}

/**
 * Cloud settings with exactly one active provider. Only the selected
 * provider's configuration is rendered; switching never deletes the other
 * provider's saved configuration or remote data.
 */
@Component
export struct CloudSyncDialog {
  @Prop embedded: boolean = false
  @Prop parentBack: boolean = false
  @State paneWidth: number = 0
  @State paneHeight: number = 0
  @Prop windowWidth: number = 0
  @Prop windowHeight: number = 0
  @StorageProp('cloudBackRequest') @Watch('handleCloudBack') backRequest: number = 0
  private lastBack: number = 0
  private confirmingDiscard: boolean = false
  @StorageProp('cloudTaskSnapshot') @Watch('syncChanged') task: CloudTaskSnapshot = new CloudTaskSnapshot()
  @StorageLink('cloudTaskOpen') taskOpen: boolean = false
  @StorageProp('themeFontSuccess') success: string = ''
  @StorageProp('themeBrandFill') brandFill: string = ''
  @StorageProp('themeShadowColor') shadowTint: string = ''
  @State panel: string = ''
  @State autoSync: boolean = false
  @State hasPassword: boolean = false
  @State history: string[] = []
  @State lastSync: string = ''
  private active: boolean = false
  private usageRequest: number = 0
  private scroller: Scroller = new Scroller()
  @StorageProp('layoutMetrics') ui: LayoutMetrics = new LayoutMetrics()
  @StorageLink('themeBrandPrimary') brandPrimary: string = ''
  @StorageLink('themeComponentBackground') componentBackground: string = ''
  @StorageLink('themeFontPrimary') fontPrimary: string = ''
  @StorageLink('themeFontSecondary') fontSecondary: string = ''
  @StorageLink('themeFontTertiary') fontTertiary: string = ''
  @StorageLink('themeFontError') fontError: string = ''
  @StorageLink('themeFontOnBrand') fontOnBrand: string = ''
  @StorageLink('themeDividerColor') dividerColor: string = ''
  @StorageLink('themeInputBackground') inputBackground: string = ''

  onRequestClose: () => void = () => {}
  registerLeave: (handler: ((back: boolean, leave: () => void) => void) | null) => void = () => {}
  /** Fired after a sync changed local data so the workspace can reload. */
  onRestored: () => void = () => {}

  @State server: string = ''
  @State user: string = ''
  @State appPassword: string = ''
  @State remoteDir: string = ''
  @State savedWebDav: WebDavFields | undefined = undefined
  @State busyKind: string = ''
  @State busyStage: string = ''
  @State statusText: string = ''
  @State isError: boolean = false
  @State pendingAction: string = ''
  @State restoreLines: string[] = []
  @State resettingCloud: boolean = false
  @State provider: string = 'webdav'
  @State cloudConnected: boolean = false
  /** Conflict strategy: 'ask' | 'local' | 'cloud'. */
  @State conflictStrategy: string = 'ask'
  /** The system cloud-space sync switch for Citeora is off on this device:
   * remote data cannot arrive, so show guidance instead of "cloud empty". */
  @State huaweiSwitchOff: boolean = false
  private conflictChoices: Array<string[]> = [
    ['ask', 'cloud_conflict_ask'],
    ['local', 'cloud_conflict_local'],
    ['cloud', 'cloud_conflict_cloud']
  ]

  aboutToAppear(): void {
    this.active = true
    this.provider = PreferencesUtil.getCloudProvider()
    this.loadTarget()
    if (this.embedded) {
      this.registerLeave((back: boolean, proceed: () => void): void => {
        // Back pops an account or history page first. Section changes and
        // explicit settings closes must guard the same unsaved WebDAV fields.
        this.leave(!back || !this.panel, proceed)
      })
    }
  }

  aboutToDisappear(): void {
    this.active = false
    if (this.embedded) this.registerLeave(null)
    AppStorage.setOrCreate<boolean>('cloudEditing', false)
    this.usageRequest++
  }

  private loadTarget(): void {
    this.usageRequest++
    this.server = PreferencesUtil.getCloudServer()
    this.user = PreferencesUtil.getCloudUser()
    this.remoteDir = PreferencesUtil.getCloudRemoteDir()
    // Saving a draft may leave all three input values unchanged. Publish
    // the new baseline too, so the badge and sync controls update immediately.
    this.savedWebDav = { server: this.server, user: this.user, remoteDir: this.remoteDir }
    this.restoreLines = []
    this.appPassword = ''
    this.hasPassword = this.provider === 'webdav' && PreferencesUtil.getCloudAppPassword().length > 0
    this.pendingAction = ''
    this.isError = false
    this.statusText = ''
    this.huaweiSwitchOff = this.provider === 'huawei' && CloudSyncService.isHuaweiSyncSwitchBlocked()
    this.autoSync = PreferencesUtil.getCloudAutoSyncEnabled()
    this.conflictStrategy = PreferencesUtil.getCloudConflictStrategy()
    this.refreshLastSyncLine()
  }

  private syncChanged(): void {
    if (this.task.started && !this.task.ended && this.pendingAction === 'download') {
      this.pendingAction = ''
      this.statusText = ''
    }
    if (this.task.ended && this.task.target === PreferencesUtil.cloudTargetPrefix()) {
      this.huaweiSwitchOff = this.provider === 'huawei' && CloudSyncService.isHuaweiSyncSwitchBlocked()
      if (!this.busyKind && !this.pendingAction) {
        this.setStatus(this.task.message, !this.task.success && !this.task.deferred)
      }
      this.refreshLastSyncLine()
      if (this.panel === 'advanced') this.loadCloudUsage()
    }
  }

  private refreshLastSyncLine(): void {
    const at: number = PreferencesUtil.getCloudLastSuccessAt()
    this.lastSync = at > 0 ? new Date(at).toLocaleString() : ''
    this.cloudConnected = this.configFilled() && PreferencesUtil.getCloudConnectedFlag()
    this.history = PreferencesUtil.getCloudActivityLog()
  }

  private label(res: Resource): string {
    return I18nUtil.getString(this.getUIContext().getHostContext() as Context, res.id)
  }

  private tr(name: string): string {
    const context: common.UIAbilityContext | undefined =
      AppStorage.get<common.UIAbilityContext>('abilityContext') ?? undefined
    if (!context) {
      return ''
    }
    const id: number = this.resIdByName(name)
    if (id <= 0) {
      return ''
    }
    return I18nUtil.getString(context, id)
  }

  private resIdByName(name: string): number {
    if (name === 'cloud_err_download_limited') {
      return $r('app.string.cloud_err_download_limited').id
    }
    if (name === 'cloud_password_saved_ph') {
      return $r('app.string.cloud_password_saved_ph').id
    }
    if (name === 'cloud_status_connected') {
      return $r('app.string.cloud_status_connected').id
    }
    if (name === 'cloud_status_not_connected') {
      return $r('app.string.cloud_status_not_connected').id
    }
    if (name === 'cloud_interval_min_suffix') {
      return $r('app.string.cloud_interval_min_suffix').id
    }
    if (name === 'cloud_synced_tail') {
      return $r('app.string.cloud_synced_tail').id
    }
    if (name === 'cloud_conflict_local') {
      return $r('app.string.cloud_conflict_local').id
    }
    if (name === 'cloud_conflict_cloud') {
      return $r('app.string.cloud_conflict_cloud').id
    }
    if (name === 'cloud_conflict_ask') {
      return $r('app.string.cloud_conflict_ask').id
    }
    if (name === 'cloud_last_sync') {
      return $r('app.string.cloud_last_sync').id
    }
    if (name === 'cloud_test_ok') {
      return $r('app.string.cloud_test_ok').id
    }
    if (name === 'cloud_test_ok_empty') {
      return $r('app.string.cloud_test_ok_empty').id
    }
    if (name === 'cloud_switch_off_title') {
      return $r('app.string.cloud_switch_off_title').id
    }
    if (name === 'cloud_switch_off_body') {
      return $r('app.string.cloud_switch_off_body').id
    }
    if (name === 'cloud_switch_off_open') {
      return $r('app.string.cloud_switch_off_open').id
    }
    if (name === 'cloud_test_failed') {
      return $r('app.string.cloud_test_failed').id
    }
    if (name === 'cloud_confirm_overwrite') {
      return $r('app.string.cloud_confirm_overwrite').id
    }
    if (name === 'cloud_uploading') {
      return $r('app.string.cloud_uploading').id
    }
    if (name === 'cloud_downloading') {
      return $r('app.string.cloud_downloading').id
    }
    if (name === 'cloud_done_upload') {
      return $r('app.string.cloud_done_upload').id
    }
    if (name === 'cloud_done_restore') {
      return $r('app.string.cloud_done_restore').id
    }
    if (name === 'cloud_action_failed') {
      return $r('app.string.cloud_action_failed').id
    }
    if (name === 'cloud_fill_all') {
      return $r('app.string.cloud_fill_all').id
    }
    if (name === 'cloud_remote_info') {
      return $r('app.string.cloud_remote_info').id
    }
    if (name === 'cloud_no_remote') {
      return $r('app.string.cloud_no_remote').id
    }
    if (name === 'cloud_confirm_restore') {
      return $r('app.string.cloud_confirm_restore').id
    }
    if (name === 'cloud_up_to_date') {
      return $r('app.string.cloud_up_to_date').id
    }
    if (name === 'cloud_provider_webdav') {
      return $r('app.string.cloud_provider_webdav').id
    }
    if (name === 'cloud_provider_huawei') {
      return $r('app.string.cloud_provider_huawei').id
    }
    if (name === 'cloud_sync_busy') {
      return $r('app.string.cloud_sync_busy').id
    }
    return 0
  }

  private configFilled(): boolean {
    if (this.provider === 'huawei') return true
    return this.server.trim().length > 0 && this.user.trim().length > 0 &&
      ((this.hasPassword && !this.accountChanged()) || this.appPassword.trim().length > 0) &&
      this.remoteDir.trim().length > 0
  }

  private accountChanged(): boolean {
    return this.server.trim().replace(/\/+$/, '') !== PreferencesUtil.getCloudServer().trim().replace(/\/+$/, '') ||
      this.user.trim() !== PreferencesUtil.getCloudUser().trim()
  }

  private saveConfig(): void {
    if (this.provider !== 'webdav' || PreferencesUtil.getCloudProvider() !== this.provider ||
      CloudSyncService.isSyncInProgress() || !this.configFilled()) return
    const previousTarget: string = PreferencesUtil.cloudTargetPrefix()
    const replacement = this.appPassword.trim()
    // Commit only from Save. Invalidate the shared WebDAV password first
    // so even an interrupted account switch cannot reuse it on a new host.
    if (this.accountChanged()) {
      PreferencesUtil.setCloudAppPassword('')
    }
    PreferencesUtil.setCloudServer(this.server.trim())
    PreferencesUtil.setCloudUser(this.user.trim())
    PreferencesUtil.setCloudRemoteDir(this.remoteDir.trim())
    if (replacement.length > 0) {
      PreferencesUtil.setCloudAppPassword(replacement)
      PreferencesUtil.setCloudConnectedFlag(false)
    }
    if (previousTarget !== PreferencesUtil.cloudTargetPrefix()) {
      CloudSyncService.cancelDeferredPullRetry()
      if (this.task.ended) CloudSyncService.clearTaskReport()
      const version = AppStorage.get<number>('cloudAutoPolicyVersion') ?? 0
      AppStorage.setOrCreate<number>('cloudAutoPolicyVersion', version + 1)
    }
    this.loadTarget()
  }

  private selectProvider(provider: string): void {
    if (this.busyKind.length > 0 || provider === this.provider) return
    if (provider !== 'webdav' && provider !== 'huawei') return
    if (CloudSyncService.isSyncInProgress()) {
      this.setStatus(this.tr('cloud_sync_busy'), true)
      return
    }
    if (this.task.ended) CloudSyncService.clearTaskReport()
    PreferencesUtil.setCloudProvider(provider)
    // A Huawei deferred-pull retry ladder must not keep firing against a
    // provider it was never scheduled for.
    CloudSyncService.cancelDeferredPullRetry()
    this.provider = provider
    this.panel = ''
    AppStorage.setOrCreate<boolean>('cloudEditing', false)
    this.loadTarget()
    const version: number = AppStorage.get<number>('cloudAutoPolicyVersion') ?? 0
    AppStorage.setOrCreate<number>('cloudAutoPolicyVersion', version + 1)
  }


  private showToast(message: string): void {
    try {
      this.getUIContext().getPromptAction().showToast({ message: message })
    } catch (_e) {
    }
  }

  /** Jump to the system cloud space app where the per-app sync switch
   * lives (云空间 → 使用云空间的应用 → Citeora). Falls back to a hint when
   * the system app is unavailable (some PC builds ship without it). */
  private openCloudSpaceSettings(): void {
    const context: common.UIAbilityContext | undefined =
      AppStorage.get<common.UIAbilityContext>('abilityContext') ?? undefined
    if (!context) return
    const want: Want = {
      bundleName: 'com.huawei.hmos.clouddrive',
      abilityName: 'MainAbility'
    }
    try {
      context.startAbility(want).catch(() => {
        this.showToast(this.tr('cloud_switch_off_body'))
      })
    } catch (_e) {
      this.showToast(this.tr('cloud_switch_off_body'))
    }
  }

  @Builder
  private huaweiSwitchBanner() {
    Column({ space: 6 }) {
      Row({ space: 6 }) {
        SymbolGlyph($r('sys.symbol.exclamationmark_triangle'))
          .fontSize(14)
          .fontColor([this.fontError])
        Text(this.tr('cloud_switch_off_title'))
          .fontSize(this.ui.caption)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.fontError)
          .layoutWeight(1)
      }
      .width('100%')

      Text(this.tr('cloud_switch_off_body'))
        .fontSize(this.ui.caption)
        .fontColor(this.fontSecondary)
        .width('100%')

      Text(this.tr('cloud_switch_off_open'))
        .fontSize(this.ui.caption)
        .fontWeight(FontWeight.Medium)
        .fontColor(this.onBrandColor())
        .textAlign(TextAlign.Center)
        .width('100%')
        .padding({ top: 7, bottom: 7 })
        .borderRadius(6)
        .backgroundColor(this.brandColor())
        .opacity(this.busyKind.length === 0 ? 1.0 : 0.4)
        .onClick(() => {
          if (this.busyKind.length === 0) this.openCloudSpaceSettings()
        })

      Text($r('app.string.cloud_switch_off_retry'))
        .fontSize(this.ui.caption)
        .fontColor(this.brandColor())
        .textAlign(TextAlign.Center)
        .width('100%')
        .padding({ top: 6 })
        .opacity(this.busyKind.length === 0 ? 1.0 : 0.4)
        .onClick(() => {
          this.runTest()
        })
    }
    .width('100%')
    .padding(10)
    .borderRadius(8)
    .border({ width: 1, color: this.fontError })
    .backgroundColor(this.inputBackground)
    .margin({ bottom: 12 })
  }

  private formatBytes(bytes: number): string {
    if (bytes >= 1073741824) return (bytes / 1073741824).toFixed(2) + ' GB'
    if (bytes >= 1048576) return (bytes / 1048576).toFixed(1) + ' MB'
    return Math.max(1, Math.round(bytes / 1024)) + ' KB'
  }

  private async loadCloudUsage(): Promise<void> {
    const context = AppStorage.get<common.UIAbilityContext>('abilityContext')
    if (!this.active || !context || this.panel !== 'advanced') return
    const request = ++this.usageRequest
    const target = PreferencesUtil.cloudTargetPrefix()
    try {
      const s: RestoreStatusInfo = await CloudSyncService.getRestoreStatus(context)
      if (request !== this.usageRequest || target !== PreferencesUtil.cloudTargetPrefix()) return
      const lines: string[] = []
      if (this.provider === 'huawei') {
        lines.push(this.label($r('app.string.cloud_ui_delivered')) + ' · ' + s.deliveredFiles.toString() + ' · ' +
          (s.deliveredBytes > 0 ? this.formatBytes(s.deliveredBytes) : '0 B'))
        lines.push(this.label($r('app.string.cloud_ui_archive')) + ' · ' +
          this.label(s.archiveReady ? $r('app.string.transfer_ui_complete') : $r('app.string.transfer_ui_waiting')))
      }
      lines.push(this.label($r('app.string.transfer_ui_items')) + ' · ' + s.localItems.toString())
      lines.push(this.label($r('app.string.cloud_ui_local_pdf')) + ' · ' +
        Math.max(0, s.localItems - s.itemsWithoutPdf).toString() + ' / ' + s.localItems.toString())
      this.restoreLines = lines
    } catch (_e) {
      if (request === this.usageRequest) this.restoreLines = [this.label($r('app.string.cloud_ui_stats_error'))]
    }
  }

  private confirmResetCloud(): void {
    if (this.busyKind.length > 0 || CloudSyncService.isSyncInProgress()) return
    const target: string = PreferencesUtil.cloudTargetPrefix()
    const provider = this.provider
    if (provider !== PreferencesUtil.getCloudProvider()) return
    const hw = provider === 'huawei'
    this.getUIContext().showAlertDialog({
      title: hw ? $r('app.string.cloud_reset_cloud') : $r('app.string.cloud_ui_dav_reset'),
      message: hw ? $r('app.string.cloud_ui_hw_hint') : $r('app.string.cloud_ui_dav_hint'),
      primaryButton: { value: $r('app.string.btn_cancel'), action: () => {} },
      secondaryButton: {
        value: hw ? $r('app.string.cloud_ui_reset_action') : $r('app.string.cloud_ui_confirm_dav'),
        action: () => {
          if (this.active && provider === this.provider && target === PreferencesUtil.cloudTargetPrefix()) {
            this.runResetCloud()
          }
        }
      }
    })
  }

  private async runResetCloud(): Promise<void> {
    if (this.resettingCloud || this.busyKind.length > 0) return
    if (CloudSyncService.isSyncInProgress()) {
      this.setStatus(this.tr('cloud_sync_busy'), true)
      return
    }
    this.busyKind = 'resetting'
    this.pendingAction = ''
    this.resettingCloud = true
    this.statusText = ''
    try {
      const context: common.UIAbilityContext | undefined =
        AppStorage.get<common.UIAbilityContext>('abilityContext') ?? undefined
      if (!context) {
        this.resettingCloud = false
        return
      }
      // The cloud state this ladder was waiting for is being wiped: stop it
      // regardless of how the reset itself unfolds.
      CloudSyncService.cancelDeferredPullRetry()
      await CloudSyncService.resetCloudData(context, (stage: string): void => {
        this.busyStage = stage
      })
      this.setStatus(this.label(this.provider === 'huawei' ? $r('app.string.cloud_ui_hw_done') :
        $r('app.string.cloud_ui_reset_done')), false)
      this.refreshLastSyncLine()
      this.loadCloudUsage()
    } catch (e) {
      this.setStatus(this.tr('cloud_action_failed') + ' ' + (e as Error).message, true)
    } finally {
      this.resettingCloud = false
      this.busyKind = ''
      this.busyStage = ''
    }
  }

  private setStatus(text: string, error: boolean): void {
    this.statusText = text
    this.isError = error
  }


  private async runTest(): Promise<void> {
    if (this.busyKind.length > 0 || this.provider !== PreferencesUtil.getCloudProvider()) return
    if (CloudSyncService.isSyncInProgress()) {
      this.setStatus(this.tr('cloud_sync_busy'), true)
      return
    }
    if (!this.configFilled()) {
      this.setStatus(this.tr('cloud_fill_all'), true)
      return
    }
    if (this.panel === 'account' || this.panel === 'location') this.saveConfig()
    const target = PreferencesUtil.cloudTargetPrefix()
    this.busyKind = 'testing'
    this.pendingAction = ''
    try {
      const context: common.UIAbilityContext | undefined =
        AppStorage.get<common.UIAbilityContext>('abilityContext') ?? undefined
      if (context) {
        await CloudSyncService.syncProviderTransport()
        if (!this.active || target !== PreferencesUtil.cloudTargetPrefix()) return
        // Auto-create the remote folder so first-run test also prepares it.
        await CloudSyncService.ensureRemoteFolder(context)
        if (!this.active || target !== PreferencesUtil.cloudTargetPrefix()) return
      }
      const result: CloudSyncResult = await CloudSyncService.probeCloudLibrary()
      if (!this.active || target !== PreferencesUtil.cloudTargetPrefix()) return
      if (!result.success) throw new Error(result.message)
      if (this.provider === 'huawei' && CloudSyncService.isHuaweiSyncSwitchBlocked()) {
        // A cached local mirror can still be readable while system sync is disabled.
        this.huaweiSwitchOff = true
        this.cloudConnected = false
        PreferencesUtil.setCloudConnectedFlag(false)
        this.setStatus(this.tr('cloud_switch_off_title'), true)
      } else {
        this.huaweiSwitchOff = false
        this.setStatus(this.tr(result.cloudHasArchive ? 'cloud_test_ok' : 'cloud_test_ok_empty'), false)
        this.cloudConnected = true
        PreferencesUtil.setCloudConnectedFlag(true)
      }
    } catch (e) {
      if (!this.active || target !== PreferencesUtil.cloudTargetPrefix()) return
      const message: string = (e as Error).message ?? ''
      this.setStatus(this.tr('cloud_test_failed') + message, true)
      // Folder creation throws, whereas archive probes return failures.
      // Prefer an explicit HTTP status over digits in the folder name.
      const http = /HTTP\s+(\d{3})\b/i.exec(message)
      const status: string = http ? http[1] : message
      if (status === '401' || /[（(]401[）)]/.test(status)) {
        this.cloudConnected = false
        PreferencesUtil.setCloudConnectedFlag(false)
      } else if (status === '409' || /[（(]409[）)]/.test(status)) {
        const until: number = Date.now() + 10 * 60 * 1000
        PreferencesUtil.setCloudPullBlockedUntil(until)
        PreferencesUtil.setCloudPushBlockedUntil(until)
      }
    } finally {
      this.busyKind = ''
    }
  }

  private async runUpload(): Promise<void> {
    if (this.busyKind.length > 0) {
      return
    }
    if (!this.configFilled()) {
      this.setStatus(this.tr('cloud_fill_all'), true)
      return
    }
    // An app-start auto sync may still hold the sync lock (the Huawei pull
    // alone can wait minutes for lazy materialization). The user's explicit
    // request must not bounce off with "sync in progress" — queue behind the
    // running pass and start right after it finishes.
    let waitedMs: number = 0
    const queuedTarget = CloudSyncService.isSyncInProgress() ? PreferencesUtil.cloudTargetPrefix() : ''
    while (CloudSyncService.isSyncInProgress() && waitedMs < 10 * 60 * 1000) {
      this.busyKind = 'syncing'
      this.busyStage = this.label($r('app.string.cloud_ui_queued'))
      await new Promise<void>((resolve: () => void) => setTimeout(resolve, 1000))
      if (!this.active || queuedTarget !== PreferencesUtil.cloudTargetPrefix()) {
        this.busyKind = ''
        this.busyStage = ''
        return
      }
      waitedMs += 1000
    }
    this.pendingAction = ''
    this.busyKind = 'syncing'
    try {
      const context: common.UIAbilityContext | undefined =
        AppStorage.get<common.UIAbilityContext>('abilityContext') ?? undefined
      if (!context) {
        this.setStatus(this.tr('cloud_action_failed'), true)
        return
      }
      const result: CloudSyncResult = await CloudSyncService.uploadArchive(context,
        (stage: ResourceStr): void => {
          const stageContext: common.UIAbilityContext | undefined =
            AppStorage.get<common.UIAbilityContext>('abilityContext') ?? undefined
          if (typeof stage === 'string') {
            this.busyStage = stage
          } else if (stageContext) {
            this.busyStage = I18nUtil.getString(stageContext, (stage as Resource).id)
          }
        }, true, true)
      // Deferred-pull bookkeeping: only a deferred result keeps the gradient
      // retry ladder alive; any real completion cancels the remaining rungs.
      if (result.deferred) {
        CloudSyncService.scheduleDeferredPullRetry()
      } else {
        CloudSyncService.cancelDeferredPullRetry()
      }
      if (result.deferred) {
        // A deferred pass may have staged data but has no final receipt.
        this.huaweiSwitchOff = this.provider === 'huawei' && CloudSyncService.isHuaweiSyncSwitchBlocked()
        this.setStatus(result.message, false)
        this.showToast(result.message)
        this.refreshLastSyncLine()
        if (result.changed) this.onRestored()
      } else if (result.success && !result.changed) {
        this.huaweiSwitchOff = this.provider === 'huawei' &&
          CloudSyncService.isHuaweiSyncSwitchBlocked()
        if (this.huaweiSwitchOff) {
          this.setStatus(this.tr('cloud_switch_off_title'), true)
        } else {
          // A provider may attach an explanatory message to a no-change sync
          // (e.g. Huawei cloud restore still materializing) — prefer it.
          const text: string = result.message.length > 0 ?
            result.message : this.tr('cloud_up_to_date')
          this.setStatus(text, false)
          this.showToast(text)
        }
        this.refreshLastSyncLine()
      } else if (result.success) {
        this.huaweiSwitchOff = false
        const summary = result.downloadRequests > 0 ? result.message : this.tr('cloud_done_upload')
        this.setStatus(summary, false)
        this.refreshLastSyncLine()
        this.showToast(summary)
        this.onRestored()
      } else {
        if (result.changed) this.onRestored()
        const failure = this.task.fileSyncFailure && this.task.target === PreferencesUtil.cloudTargetPrefix() &&
          this.task.message === result.message ? result.message : this.tr('cloud_action_failed') + ' ' + result.message
        this.setStatus(failure, true)
        this.showToast(failure)
      }
    } catch (e) {
      this.setStatus(this.tr('cloud_action_failed') + ' ' + (e as Error).message, true)
    } finally {
      this.busyKind = ''
      this.busyStage = ''
      this.loadCloudUsage()
    }
  }

  private async runDownload(): Promise<void> {
    if (this.busyKind.length > 0 || CloudSyncService.isSyncInProgress()) {
      return
    }
    if (!this.configFilled()) {
      this.setStatus(this.tr('cloud_fill_all'), true)
      return
    }
    if (this.pendingAction !== 'download') {
      this.busyKind = 'testing'
      const target: string = PreferencesUtil.cloudTargetPrefix()
      try {
        const result: CloudSyncResult = await CloudSyncService.probeCloudLibrary()
        if (!this.active || this.panel !== 'advanced' || target !== PreferencesUtil.cloudTargetPrefix() ||
          CloudSyncService.isSyncInProgress()) return
        if (result.success && result.cloudHasArchive) {
          this.pendingAction = 'download'
          this.setStatus(this.tr('cloud_confirm_restore'), false)
          this.busyKind = ''
          return
        }
        this.setStatus(result.success ? this.tr('cloud_no_remote') :
          this.tr('cloud_test_failed') + result.message, true)
        this.busyKind = ''
        return
      } catch (error) {
        this.setStatus(this.tr('cloud_test_failed') + (error as Error).message, true)
        return
      } finally {
        this.busyKind = this.busyKind === 'testing' ? '' : this.busyKind
      }
    }
    this.pendingAction = ''
    this.busyKind = 'downloading'
    this.setStatus(this.tr('cloud_downloading'), false)
    try {
      const context: common.UIAbilityContext | undefined =
        AppStorage.get<common.UIAbilityContext>('abilityContext') ?? undefined
      if (!context) {
        this.setStatus(this.tr('cloud_action_failed'), true)
        return
      }
      const result: CloudSyncResult = await CloudSyncService.downloadAndRestore(context)
      if (result.success && result.changed) {
        this.huaweiSwitchOff = false
        this.setStatus(this.tr('cloud_done_restore'), false)
        this.refreshLastSyncLine()
        // Reload lists and the collection tree after local data changed.
        this.onRestored()
      } else if (result.success) {
        this.huaweiSwitchOff = this.provider === 'huawei' &&
          CloudSyncService.isHuaweiSyncSwitchBlocked()
        if (this.huaweiSwitchOff) {
          this.setStatus(this.tr('cloud_switch_off_title'), true)
        } else {
          this.setStatus(result.message.length > 0 ? result.message :
            this.tr('cloud_up_to_date'), false)
        }
      } else {
        if (result.changed) this.onRestored()
        this.setStatus(this.tr('cloud_action_failed') + ' ' + result.message, true)
      }
    } catch (e) {
      this.setStatus(this.tr('cloud_action_failed') + ' ' + (e as Error).message, true)
    } finally {
      this.busyKind = ''
      this.busyStage = ''
    }
  }

  @Builder
  private configField(label: ResourceStr, value: () => string, accountField: boolean,
    onChange: (v: string) => void) {
    Text(label)
      .fontSize(this.ui.caption)
      .fontColor(this.fontTertiary)
      .width('100%')
      .margin({ bottom: 4 })
    TextInput({
      text: value(),
    })
      .fontSize(this.ui.secondary)
      .width('100%')
      .margin({ bottom: 12 })
      .type(InputType.Normal)
      .enabled(!this.busyKind && (!this.task.started || !!this.task.ended))
      .onChange((v: string) => {
        onChange(v)
        // Password drafts belong to the exact account the user typed them for.
        if (accountField) this.appPassword = ''
        this.statusText = ''
        this.isError = false
      })
  }

  /** Theme color with a hard fallback: an empty theme key must never leave
   * button text invisible (transparent-on-transparent). */
  private primaryTextColor(): string {
    return this.fontPrimary.length > 0 ? this.fontPrimary : '#1f2329'
  }

  private brandColor(): string {
    return this.brandPrimary.length > 0 ? this.brandPrimary : '#0a59f7'
  }

  private onBrandColor(): string {
    return this.fontOnBrand.length > 0 ? this.fontOnBrand : '#ffffff'
  }

  @Builder
  private huaweiInfoRow(label: ResourceStr, value: ResourceStr) {
    Row({ space: 12 }) {
      Text(label)
        .fontSize(this.ui.caption)
        .fontColor(this.fontSecondary)
        .layoutWeight(1)
      Text(value)
        .fontSize(this.ui.caption)
        .fontColor(this.primaryTextColor())
        .textAlign(TextAlign.End)
    }
    .width('100%')
    .padding({ top: 6, bottom: 6 })
  }

  private async runMirror(): Promise<void> {
    if (this.busyKind.length > 0) {
      return
    }
    if (!this.configFilled()) {
      this.setStatus(this.tr('cloud_fill_all'), true)
      return
    }
    this.pendingAction = ''
    this.busyKind = 'mirror'
    try {
      const context: common.UIAbilityContext | undefined =
        AppStorage.get<common.UIAbilityContext>('abilityContext') ?? undefined
      if (!context) {
        this.setStatus(this.tr('cloud_action_failed'), true)
        return
      }
      const result: CloudSyncResult = await CloudSyncService.rebuildCategoryMirror(
        context, (stage: string): void => {
          this.busyStage = stage
        })
      if (result.success) {
        this.setStatus(result.message, false)
      } else {
        this.setStatus(this.tr('cloud_action_failed') + ' ' + result.message, true)
      }
    } catch (e) {
      this.setStatus(this.tr('cloud_action_failed') + ' ' + (e as Error).message, true)
    } finally {
      this.busyKind = ''
      this.busyStage = ''
    }
  }

  private wide(): boolean {
    return this.embedded ? this.paneWidth >= 672 : this.windowWidth >= 760
  }

  private stackedProfile(): boolean {
    return !this.embedded && this.wide()
  }

  private cards(): boolean {
    return this.embedded && (this.ui.desktop || !this.parentBack || this.wide())
  }

  private inlineAccount(): boolean {
    return this.cards() && this.panel === 'account'
  }

  private roomy(): boolean {
    return this.paneWidth >= (this.ui.body > 15 ? 576 : 520)
  }

  private toggleAccount(): void {
    this.openPanel('account')
  }

  private openPanel(page: string): void {
    if (!this.active || this.confirmingDiscard || (this.cards() && this.busyKind)) return
    // A directory-only editor cannot complete first-time WebDAV setup.
    const setup = page === 'location' && this.provider === 'webdav' && this.panel !== 'location' &&
      (!this.hasPassword || !this.configFilled())
    if (setup && this.panel === 'account') {
      this.scroller.scrollEdge(Edge.Top)
      return
    }
    const next = setup ? 'account' : this.cards() && this.panel === page ? '' : page
    const change = (): void => {
      this.navigate(next, this.cards() && next !== 'account')
    }
    if (this.hasDraft()) this.leave(true, change)
    else change()
  }

  private changeService(provider: string): void {
    if (!this.active || this.busyKind || this.confirmingDiscard || provider === this.provider ||
      (provider !== 'huawei' && provider !== 'webdav')) return
    const change = (): void => {
      this.selectProvider(provider)
      if (this.provider === provider && this.cards() && provider === 'webdav' && !this.configFilled()) {
        this.navigate('account')
      }
    }
    // The switch is visible while editing. Use the same draft guard as
    // Settings navigation, including the option to save and test first.
    if (this.hasDraft()) this.leave(true, change)
    else change()
  }

  private optionHeight(): number {
    if (!this.embedded) return Math.max(44, this.ui.control + 6)
    return this.wide() ? 55 : Math.max(44, this.ui.control)
  }

  private title(): Resource {
    if (this.panel === 'account') return $r('app.string.cloud_ui_account')
    if (this.panel === 'location') return $r('app.string.cloud_ui_location')
    if (this.panel === 'history') return $r('app.string.cloud_ui_history')
    if (this.panel === 'conflict') return $r('app.string.cloud_ui_conflict')
    if (this.panel === 'advanced') return $r('app.string.cloud_ui_advanced')
    return $r('app.string.cloud_ui_title')
  }

  private handleCloudBack(): void {
    if (!this.active || this.lastBack === this.backRequest) return
    this.lastBack = this.backRequest
    this.leave(!this.panel)
  }

  private hasDraft(): boolean {
    if (this.provider !== 'webdav' || (this.panel !== 'account' && this.panel !== 'location')) return false
    const saved = this.savedWebDav
    return this.server.trim() !== (saved?.server ?? PreferencesUtil.getCloudServer()).trim() ||
      this.user.trim() !== (saved?.user ?? PreferencesUtil.getCloudUser()).trim() ||
      this.remoteDir.trim() !== (saved?.remoteDir ?? PreferencesUtil.getCloudRemoteDir()).trim() || !!this.appPassword
  }

  private async leave(close: boolean, proceed?: () => void): Promise<void> {
    if (!this.active || this.confirmingDiscard) return
    if (this.hasDraft()) {
      const zh = PreferencesUtil.isAppLanguageZh()
      this.confirmingDiscard = true
      try {
        const result = await this.getUIContext().getPromptAction().showDialog({
          title: zh ? 'WebDAV 设置尚未保存' : 'Unsaved WebDAV settings',
          message: zh ? '保存并测试会连接当前填写的服务器。' : 'Save and test connects to the server you entered.',
          buttons: [
            { text: zh ? '继续编辑' : 'Keep editing', color: this.brandPrimary },
            { text: zh ? '放弃修改' : 'Discard', color: this.fontError },
            { text: zh ? '保存并测试' : 'Save and test', color: this.brandPrimary }
          ]
        })
        if (!this.active) return
        if (result.index === 2) {
          await this.runTest()
          return
        }
        if (result.index !== 1) return
      } catch (_) {
        return
      } finally {
        this.confirmingDiscard = false
      }
    }
    if (!close) this.navigate('')
    else if (proceed) proceed()
    else this.onRequestClose()
  }

  private navigate(panel: string, keepPosition: boolean = false): void {
    if (this.provider === 'webdav' && (this.panel === 'account' || this.panel === 'location')) {
      this.loadTarget()
    }
    this.panel = panel
    AppStorage.setOrCreate<boolean>('cloudEditing', this.provider === 'webdav' &&
      (panel === 'account' || panel === 'location'))
    this.pendingAction = ''
    if (this.busyKind === '') {
      this.statusText = ''
      this.isError = false
    }
    if (panel === 'advanced') this.loadCloudUsage()
    if (panel === 'history') this.refreshLastSyncLine()
    if (!keepPosition) this.scroller.scrollEdge(Edge.Top)
  }

  private setAutomatic(enabled: boolean): void {
    if (this.provider !== PreferencesUtil.getCloudProvider()) return
    this.autoSync = enabled
    PreferencesUtil.setCloudAutoSyncEnabled(enabled)
    if (!enabled) CloudSyncService.cancelDeferredPullRetry()
  }

  private logout(): void {
    if (this.busyKind || CloudSyncService.isSyncInProgress() ||
      this.provider !== PreferencesUtil.getCloudProvider()) return
    if (this.task.ended) CloudSyncService.clearTaskReport()
    if (this.provider === 'webdav') PreferencesUtil.setCloudAppPassword('')
    this.appPassword = ''
    this.hasPassword = false
    this.cloudConnected = false
    this.setAutomatic(false)
    PreferencesUtil.setCloudConnectedFlag(false)
    PreferencesUtil.setCloudPullBlockedUntil(0)
    PreferencesUtil.setCloudPushBlockedUntil(0)
    PreferencesUtil.setCloudLastSuccess(0, '')
    PreferencesUtil.setCloudPushedSha('')
    PreferencesUtil.setCloudRemoteEtag('')
    this.pendingAction = ''
    this.lastSync = ''
    this.statusText = ''
    this.isError = false
  }

  private editPassword(value: string): void {
    if (this.provider !== 'webdav' || PreferencesUtil.getCloudProvider() !== 'webdav' ||
      CloudSyncService.isSyncInProgress()) return
    this.appPassword = value
    this.pendingAction = ''
    this.statusText = ''
    this.isError = false
  }

  private connectionLabel(): Resource {
    if (this.huaweiSwitchOff) return $r('app.string.cloud_ui_switch_off')
    if (this.cloudConnected) return $r('app.string.cloud_status_connected')
    return this.configFilled() ? $r('app.string.cloud_ui_unverified') : $r('app.string.cloud_ui_unset')
  }

  private formatActivityEntry(entry: string): string {
    const sep = entry.indexOf('|')
    if (sep < 1) return entry
    const text = entry.substring(sep + 1)
    const time = new Date(Number(entry.substring(0, sep))).toLocaleString()
    if (text.startsWith('{')) {
      try {
        const data = JSON.parse(text) as Record<string, Object>
        // Previous automatic reports also use kind=auto, without action counts.
        const incremental = data['kind'] === 'auto' && (data['autoUploads'] !== undefined ||
          data['autoDownloads'] !== undefined || data['autoDeletes'] !== undefined)
        const publication = incremental ? data['publication'] : ''
        const requests = Number(data['downloadRequests'] ?? 0)
        const kind = data['kind'] === 'confirmation' ? (PreferencesUtil.isAppLanguageZh() ? '检查确认' : 'Check confirmation') :
          data['kind'] === 'attachment' ? (PreferencesUtil.isAppLanguageZh() ? '重试附件' : 'Retry attachment') :
          this.label(data['kind'] === 'auto' ? $r('app.string.cloud_auto_sync') :
          data['kind'] === 'restore' ? $r('app.string.cloud_ui_restore') : $r('app.string.cloud_ui_manual'))
        const pending = data['deferred'] || (incremental && data['success'] &&
          (requests > 0 || publication === 'waiting' || publication === 'prepared'))
        const status = this.label(pending ? $r('app.string.cloud_ui_deferred') :
          data['success'] && publication !== 'unconfirmed' ? $r('app.string.transfer_ui_complete') :
          $r('app.string.transfer_ui_failure'))
        const issue = data['fileSyncFailure'] as CloudSyncFailure | undefined
        let reason = ''
        if (issue && Number.isInteger(issue.state) && Number.isInteger(issue.error)) {
          const zh = PreferencesUtil.isAppLanguageZh()
          reason = '\n' + SyncProgress.phaseName(issue.step, zh, incremental) + ' · ' + CloudSyncFeedback.title(issue, zh)
        }
        const zipIssues = data['zipIssues'] as Record<string, number> | undefined
        if (zipIssues) {
          const detail = CloudSyncFeedback.packageSummary(zipIssues, PreferencesUtil.isAppLanguageZh())
          if (detail) reason += '\n' + detail
        }
        const retry = Number(data['retryAttempt'] ?? 0)
        if (Number.isInteger(retry) && retry > 0) {
          reason += PreferencesUtil.isAppLanguageZh() ? '\n第 ' + retry + ' 次自动重试' : '\nAutomatic retry ' + retry
        }
        if (Number.isInteger(requests) && requests > 0) {
          const zh = PreferencesUtil.isAppLanguageZh()
          const prefix = data['kind'] === 'confirmation' ? (zh ? '上次同步 · ' : 'Original sync · ') : ''
          reason += '\n' + prefix + (zh ? '后台下载请求 ' + requests + ' · 附件待复核' :
            'Background requests ' + requests + ' · Attachments pending')
        }
        const duration = ' · ' + (Number(data['elapsed'] ?? 0) / 1000).toFixed(1) + ' s'
        if (data['kind'] === 'confirmation') {
          return time + ' · ' + kind + ' · ' + status + duration + reason
        }
        if (incremental) {
          const zh = PreferencesUtil.isAppLanguageZh()
          const count = (field: string): number => {
            const value = data[field] as number
            return Number.isSafeInteger(value) && value > 0 ? value : 0
          }
          const details: string[] = []
          if (publication === 'confirmed') details.push(zh ? '文库已确认' : 'Library confirmed')
          if (publication === 'waiting') details.push(zh ? '文库待确认' : 'Library awaiting confirmation')
          if (publication === 'unconfirmed') details.push(zh ? '文库未获确认' : 'Library not confirmed')
          const added = count('imported')
          if (added) details.push(zh ? '新增 ' + added + ' 篇文献' : 'Added ' + added +
            (added === 1 ? ' reference' : ' references'))
          // Share the live overlay's units. A submitted package may contain
          // several PDFs, and its confirmation can arrive in a later round.
          const task = new CloudTaskSnapshot()
          task.autoUploads = count('autoUploads')
          task.autoDownloads = count('autoDownloads')
          task.autoDeletes = count('autoDeletes')
          const actions = SyncProgress.changes(task, zh)
          if (actions) details.push(actions)
          const verified = count('pdfConfirmed')
          if (verified) details.push(zh ? '已核验 ' + verified + ' 份 PDF' : 'Verified ' + verified +
            (verified === 1 ? ' PDF' : ' PDFs'))
          return time + ' · ' + kind + ' · ' + status + duration +
            (details.length ? '\n' + details.join(' · ') : '') + reason
        }
        const counts = I18nUtil.format(this.getUIContext().getHostContext() as Context,
          $r('app.string.cloud_ui_counts').id, String(data['imported'] ?? 0), String(data['merged'] ?? 0))
        return time + ' · ' + kind + ' · ' + status + '\n' + counts + ' · ' +
          this.label($r('app.string.cloud_ui_pdfs')) + ' ' + String(data['pdfs'] ?? 0) + duration + reason
      } catch (_invalid) {
        // Older releases also store free-form messages.
      }
    }
    return time + '\n' + text
  }

  private openOrSync(): void {
    if (this.task.started && !this.task.ended) {
      this.taskOpen = true
    } else if (this.provider === 'webdav' && !this.configFilled()) {
      this.navigate('account')
    } else if (this.huaweiSwitchOff) {
      this.openCloudSpaceSettings()
    } else if (!this.cloudConnected) {
      this.runTest()
    } else {
      this.runUpload()
    }
  }

  private hasLiveTask(): boolean {
    return !!this.task.started && !this.task.ended && this.task.target === PreferencesUtil.cloudTargetPrefix()
  }

  private recheckReceipt(): void {
    const previous = this.task
    if (!previous.canCheck || !previous.ended || this.busyKind || this.hasDraft() ||
      previous.target !== PreferencesUtil.cloudTargetPrefix() || CloudSyncService.isSyncInProgress()) return
    this.taskOpen = true
    CloudSyncService.checkPublication(previous)
  }

  @Builder
  private feedback() {
    if (this.hasLiveTask() && (!this.busyKind || this.busyKind === 'syncing' || this.busyKind === 'downloading')) {
      Text(this.task.step === 'pull' && this.busyKind === 'syncing' && this.busyStage ? this.busyStage :
        SyncProgress.activity(this.task, PreferencesUtil.isAppLanguageZh()) ||
          SyncProgress.phaseName(this.task.step, PreferencesUtil.isAppLanguageZh()))
        .fontSize(this.ui.secondary).width('100%').fontColor(this.fontSecondary)
    } else if (this.busyKind) {
      Row({ space: 8 }) {
        LoadingProgress().height(18).width(18).color(this.brandPrimary)
        Text(this.busyStage || (this.busyKind === 'testing' ? $r('app.string.cloud_ui_test_wait') :
          this.busyKind === 'resetting' ? $r('app.string.cloud_ui_resetting') : $r('app.string.cloud_ui_running')))
          .fontSize(this.ui.secondary).fontColor(this.fontSecondary).layoutWeight(1)
      }.width('100%')
    } else if (this.statusText) {
      Text(this.statusText).fontSize(this.ui.secondary).width('100%')
        .fontColor(this.isError ? this.fontError : this.fontSecondary)
    }
    if (this.provider === 'huawei' && this.huaweiSwitchOff) {
      this.huaweiSwitchBanner()
    }
  }

  @Builder
  private providerButton(value: string, label: Resource) {
    Button(label)
      .fontSize(this.ui.secondary).layoutWeight(1).height(this.ui.control)
      .labelStyle({ maxLines: 2, minFontSize: 11, maxFontSize: this.ui.secondary })
      .fontColor(value === this.provider ? this.brandColor() : this.fontSecondary)
      .backgroundColor(value === this.provider ? this.componentBackground : Color.Transparent)
      .fontWeight(this.provider === value ? FontWeight.Bold : FontWeight.Regular)
      .accessibilitySelected(this.provider === value)
      .enabled(!this.busyKind && (!this.task.started || !!this.task.ended))
      .borderRadius(10).onClick(() => { this.changeService(value) })
  }

  private profileTitle(): ResourceStr {
    if (this.provider === 'huawei') return $r('app.string.cloud_ui_system')
    return this.server.trim().replace(/^https?:\/\//i, '').split(/[/?#]/)[0].split('@').pop() || 'WebDAV'
  }

  @Builder
  private profileText() {
    Column({ space: 4 }) {
      Text(this.profileTitle())
        .fontSize(this.stackedProfile() ? this.ui.heading : this.ui.title).fontWeight(FontWeight.Bold)
        .fontColor(this.fontPrimary).maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
      Row({ space: 4 }) {
        SymbolGlyph(this.cloudConnected && !this.huaweiSwitchOff ?
          $r('sys.symbol.checkmark_circle') : $r('sys.symbol.info_circle'))
          .fontSize(14).fontColor([this.cloudConnected && !this.huaweiSwitchOff ? this.success : this.fontSecondary])
        Text(this.connectionLabel()).fontSize(this.ui.caption)
          .fontColor(this.cloudConnected && !this.huaweiSwitchOff ? this.success : this.fontSecondary)
      }
    }.alignItems(this.stackedProfile() ? HorizontalAlign.Center : HorizontalAlign.Start)
  }

  @Builder
  private logo() {
    Stack({ alignContent: Alignment.Center }) {
      SymbolGlyph(this.provider === 'huawei' ? $r('sys.symbol.icloud') : $r('sys.symbol.externaldrive_3'))
        .fontSize(this.stackedProfile() ? 34 : 25).fontColor([this.onBrandColor()])
    }.width(this.stackedProfile() ? 62 : 46).height(this.stackedProfile() ? 62 : 46)
    .backgroundColor(this.brandFill).borderRadius(14)
  }

  @Builder
  private providers() {
    Row() {
      this.providerButton('huawei', $r('app.string.cloud_provider_huawei'))
      this.providerButton('webdav', $r('app.string.cloud_ui_dav'))
    }.width(this.cards() && this.roomy() ? 260 : '100%')
    .backgroundColor(this.cards() ? this.inputBackground : this.dividerColor).padding(3).borderRadius(12)
  }

  @Builder
  private sectionHeading(name: Resource) {
    Text(name).fontSize(this.ui.title).fontWeight(FontWeight.Bold).fontColor(this.fontPrimary)
  }

  @Builder
  private manageAccount() {
    Button(this.inlineAccount() ? $r('app.string.cloud_ui_close_account') :
      this.provider === 'huawei' ? $r('app.string.cloud_ui_manage') : $r('app.string.cloud_ui_connection_settings'))
      .width(this.roomy() ? 136 : '100%').height(this.ui.control).borderRadius(10)
      .fontSize(this.ui.secondary).fontColor(this.brandColor()).backgroundColor(this.inputBackground)
      .labelStyle({ maxLines: 2, minFontSize: 11, maxFontSize: this.ui.secondary })
      .enabled(!this.busyKind).onClick(() => { this.toggleAccount() })
  }

  @Builder
  private accountCard() {
    Column({ space: 14 }) {
      if (this.roomy()) {
        Row({ space: 10 }) {
          this.sectionHeading($r('app.string.cloud_ui_login'))
          Blank()
          this.providers()
        }.width('100%')
      } else {
        this.sectionHeading($r('app.string.cloud_ui_login'))
        this.providers()
      }
      Divider().color(this.dividerColor)
      Row({ space: 12 }) {
        this.logo()
        Column({ space: 4 }) {
          Flex({ wrap: FlexWrap.Wrap, alignItems: ItemAlign.Center }) {
            Text(this.profileTitle()).fontSize(this.ui.title).fontWeight(FontWeight.Bold)
              .fontColor(this.fontPrimary).maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
              .constraintSize({ maxWidth: '100%' }).margin({ right: 8 })
            Row({ space: 4 }) {
              SymbolGlyph(this.verified() ? $r('sys.symbol.checkmark_circle') : $r('sys.symbol.info_circle'))
                .fontSize(14).fontColor([this.verified() ? this.success : this.fontSecondary])
              Text(this.hasDraft() ? $r('app.string.cloud_ui_unsaved') : this.connectionLabel())
                .fontSize(this.ui.caption).fontColor(this.verified() ? this.success : this.fontSecondary)
                .flexShrink(1)
            }.padding({ left: 8, right: 8, top: 3, bottom: 3 }).borderRadius(13)
            .backgroundColor(this.inputBackground).constraintSize({ maxWidth: '100%' })
          }.width('100%')
          Text(this.provider === 'huawei' ? $r('app.string.cloud_ui_system_login') :
            this.configFilled() ? $r('app.string.cloud_ui_dav') : $r('app.string.cloud_ui_setup_dav'))
            .fontSize(this.ui.secondary).fontColor(this.fontSecondary)
        }.layoutWeight(1).alignItems(HorizontalAlign.Start)
        if (this.roomy()) {
          this.manageAccount()
        }
      }.width('100%')
      if (!this.roomy()) {
        this.manageAccount()
      }
      if (this.inlineAccount()) {
        Column({ space: 8 }) {
          this.editAccount()
          this.feedback()
        }.width('100%').alignItems(HorizontalAlign.Start)
      }
    }.width('100%').alignItems(HorizontalAlign.Start).padding(this.ui.gutter)
    .backgroundColor(this.componentBackground).borderRadius(14)
  }

  private verified(): boolean {
    return this.cloudConnected && !this.huaweiSwitchOff && !this.hasDraft()
  }

  private canSync(): boolean {
    if (this.task.started && !this.task.ended) return true
    if (this.busyKind || this.hasDraft()) return false
    return !this.inlineAccount() || this.verified() || this.huaweiSwitchOff
  }

  @Builder
  private syncButton() {
    Button() {
      Row({ space: 7 }) {
        SymbolGlyph($r('sys.symbol.arrow_clockwise')).fontSize(18).fontColor([this.onBrandColor()])
        Text(this.task.started && !this.task.ended ? $r('app.string.cloud_ui_in_progress') :
          this.huaweiSwitchOff ? $r('app.string.cloud_switch_off_open') :
          this.inlineAccount() ? $r('app.string.cloud_upload') :
          !this.configFilled() ? $r('app.string.cloud_ui_account') :
          this.cloudConnected ? $r('app.string.cloud_upload') : $r('app.string.cloud_test_and_connect'))
          .fontSize(this.ui.body).fontWeight(FontWeight.Medium).fontColor(this.onBrandColor())
          .maxLines(2).minFontSize(12).maxFontSize(this.ui.body).constraintSize({ maxWidth: '82%' })
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
    }.width(this.cards() && this.roomy() ? 170 : '100%').height(this.ui.control)
    .borderRadius(10).backgroundColor(this.brandFill)
    .enabled(this.canSync())
    .onClick(() => { if (this.canSync()) this.openOrSync() })
  }

  @Builder
  private notices() {
    if (this.task.ended && this.task.conflicts.length && this.task.target === PreferencesUtil.cloudTargetPrefix()) {
      Button((PreferencesUtil.isAppLanguageZh() ? '处理待确认变更 · ' : 'Review changes · ') + this.task.conflicts.length)
        .width('100%').height(this.ui.control).borderRadius(10).backgroundColor(this.inputBackground)
        .fontSize(this.ui.body).fontColor(this.brandColor()).onClick(() => { this.taskOpen = true })
    } else if (this.task.ended && this.task.target === PreferencesUtil.cloudTargetPrefix() &&
      (this.task.files.length || !this.task.success || this.task.deferred)) {
      if (this.task.fileSyncFailure && !this.statusText && !this.busyKind) {
        Text(this.task.message).fontSize(this.ui.secondary).fontColor(this.fontPrimary).width('100%')
      } else if (this.task.files[0]?.verifyReason && this.task.publication === 'confirmed' &&
        !this.statusText && !this.busyKind) {
        Text(this.task.message).fontSize(this.ui.secondary).fontColor(this.fontPrimary).width('100%')
          .padding(10).backgroundColor(this.inputBackground).borderRadius(10)
      }
      Row({ space: 8 }) {
        Button(this.task.files.length ? (PreferencesUtil.isAppLanguageZh() ? '待处理附件包 · ' : 'Pending packages · ') +
          this.task.files.length : $r('app.string.cloud_ui_last_task'))
          .layoutWeight(1).height(this.ui.control).borderRadius(10).backgroundColor(this.inputBackground)
          .labelStyle({ maxLines: 2, minFontSize: 12, maxFontSize: this.ui.body })
          .fontColor(this.brandColor()).onClick(() => { this.taskOpen = true })
        if (this.task.canCheck) {
          Button(PreferencesUtil.isAppLanguageZh() ? '检查确认' : 'Check again')
            .layoutWeight(1).height(this.ui.control).borderRadius(10).backgroundColor(this.inputBackground)
            .labelStyle({ maxLines: 2, minFontSize: 12, maxFontSize: this.ui.body })
            .enabled(!this.busyKind && !this.hasDraft()).fontColor(this.brandColor())
            .onClick(() => { this.recheckReceipt() })
        }
      }.width('100%')
      if (this.task.success && this.task.downloadRequests > 0 && !this.statusText && !this.busyKind) {
        Text(this.task.message).fontSize(this.ui.secondary).fontColor(this.fontPrimary).width('100%')
      }
    }
  }

  @Builder
  private syncStamp() {
    if (this.hasLiveTask()) {
      Text(SyncProgress.heading(this.task, PreferencesUtil.isAppLanguageZh()) + (SyncProgress.percent(this.task) >= 0 ?
        ' · ' + SyncProgress.percent(this.task) + '%' : '')).fontSize(this.ui.secondary).fontColor(this.brandColor())
      if (SyncProgress.summary(this.task, PreferencesUtil.isAppLanguageZh())) {
        Text(SyncProgress.summary(this.task, PreferencesUtil.isAppLanguageZh()))
          .fontSize(this.ui.secondary).fontWeight(FontWeight.Medium).fontColor(this.fontPrimary)
      }
    } else {
      Text(this.hasDraft() || (this.inlineAccount() && !this.verified()) ? $r('app.string.cloud_ui_connect_first') :
        this.lastSync ? this.label($r('app.string.cloud_ui_last')) + ' · ' + this.lastSync :
        this.task.ended && !this.task.success && this.task.target === PreferencesUtil.cloudTargetPrefix() ?
          (PreferencesUtil.isAppLanguageZh() ? '尚未成功同步' : 'No completed sync yet') :
        $r('app.string.cloud_ui_none')).fontSize(this.ui.caption).fontColor(this.fontSecondary)
        .textAlign(this.cards() ? TextAlign.Start : TextAlign.Center)
    }
  }

  @Builder
  private operationsHeader() {
    Column({ space: 10 }) {
      if (this.roomy()) {
        Row({ space: 12 }) {
          Column({ space: 4 }) {
            this.sectionHeading($r('app.string.cloud_ui_actions'))
            this.syncStamp()
          }.layoutWeight(1).alignItems(HorizontalAlign.Start)
          this.syncButton()
        }.width('100%')
      } else {
        this.sectionHeading($r('app.string.cloud_ui_actions'))
        this.syncStamp()
        this.syncButton()
      }
      if (this.task.started && !this.task.ended && this.task.target === PreferencesUtil.cloudTargetPrefix() &&
        SyncProgress.percent(this.task) >= 0) {
        Progress({ value: SyncProgress.percent(this.task), total: 100, type: ProgressType.Linear })
          .style({ strokeWidth: 5 }).width('100%').color(this.brandFill).backgroundColor(this.inputBackground)
      }
      if (!this.hasDraft()) {
        this.notices()
      }
      if (!this.panel || this.panel === 'history') {
        this.feedback()
      }
    }.width('100%').alignItems(HorizontalAlign.Start).margin({ bottom: 12 })
    Divider().color(this.dividerColor)
  }

  @Builder
  private summary() {
    Column({ space: this.wide() ? 18 : 9 }) {
      this.providers()
      if (this.stackedProfile()) {
        this.logo()
        this.profileText()
      } else {
        Row({ space: 12 }) {
          this.logo()
          Column() {
            this.profileText()
          }.layoutWeight(1).alignItems(HorizontalAlign.Start)
        }.width('100%')
      }
      this.syncButton()
      this.notices()
      this.syncStamp()
      this.feedback()
    }.width('100%').padding({ left: this.ui.gutter, right: this.ui.gutter,
      top: this.wide() ? 22 : 10, bottom: this.wide() ? 22 : 12 }).backgroundColor(this.inputBackground)
  }

  @Builder
  private section(name: Resource) {
    Text(name).fontSize(this.ui.caption).fontColor(this.fontSecondary).width('100%').margin({ bottom: 4 })
  }

  private rowValue(page: string, value: ResourceStr): ResourceStr {
    if (page === 'location') return this.provider === 'huawei' ? $r('app.string.cloud_ui_private') : this.remoteDir
    if (this.cards() && this.panel === page) return $r('app.string.cloud_ui_close_account')
    if (this.cards() && page === 'history') return $r('app.string.cloud_ui_show_history')
    if (this.cards() && page === 'advanced') return $r('app.string.cloud_ui_show_details')
    return value
  }

  @Builder
  private row(icon: Resource, name: Resource, page: string, value: ResourceStr = '') {
    Row({ space: 8 }) {
      SymbolGlyph(icon).fontSize(17).fontColor([this.brandPrimary])
      Text(name).layoutWeight(1).fontSize(this.ui.body).fontColor(this.fontPrimary)
      if (page === 'auto') {
        Toggle({ type: ToggleType.Switch, isOn: this.autoSync }).selectedColor(this.brandFill)
          .accessibilityText($r('app.string.cloud_auto_sync'))
          .onChange((checked: boolean) => {
            if (checked !== this.autoSync) this.setAutomatic(checked)
          })
      } else {
        Text(this.rowValue(page, value)).fontSize(this.ui.secondary).fontColor(this.fontSecondary).maxLines(2)
          .textOverflow({ overflow: TextOverflow.Ellipsis }).constraintSize({ maxWidth: '48%' })
        SymbolGlyph(this.cards() ? (this.panel === page ? $r('sys.symbol.chevron_up') :
          $r('sys.symbol.chevron_down')) : $r('sys.symbol.chevron_right')).fontSize(13).fontColor([this.fontSecondary])
      }
    }.width('100%').constraintSize({ minHeight: this.optionHeight() })
    .focusable(page !== 'auto').accessibilityGroup(page !== 'auto')
    .onClick(() => { if (page !== 'auto') this.openPanel(page) })
    if (this.cards() && this.panel === page) {
      Column({ space: 10 }) {
        this.panelBody()
      }.width('100%').padding({ bottom: 12 }).alignItems(HorizontalAlign.Start)
    }
  }

  private chooseConflict(index: number): void {
    const choice = this.conflictChoices[index]
    if (!this.active || !choice || this.conflictStrategy === choice[0]) return
    this.conflictStrategy = choice[0]
    PreferencesUtil.setCloudConflictStrategy(choice[0])
  }

  @Builder
  private options() {
    Column() {
      if (this.cards()) {
        this.operationsHeader()
      } else {
        this.section($r('app.string.cloud_ui_prefs'))
      }
      this.row($r('sys.symbol.arrow_clockwise'), $r('app.string.cloud_auto_sync'), 'auto')
      Divider().color(this.dividerColor)
      if (this.embedded) {
        SettingsChoiceRow({
          leadingIcon: $r('sys.symbol.arrow_triangle_merge'), label: $r('app.string.cloud_ui_conflict'),
          choices: this.conflictChoices.map((item: string[]): string => this.tr(item[1])),
          current: this.conflictChoices.findIndex((item: string[]): boolean => item[0] === this.conflictStrategy),
          minRowHeight: this.optionHeight(), onChoose: (index: number) => this.chooseConflict(index)
        })
      } else {
        this.row($r('sys.symbol.arrow_triangle_merge'), $r('app.string.cloud_ui_conflict'), 'conflict',
          this.conflictStrategy === 'ask' ? $r('app.string.cloud_conflict_ask') :
            this.conflictStrategy === 'cloud' ? $r('app.string.cloud_conflict_cloud') : $r('app.string.cloud_conflict_local'))
      }
      if (this.conflictStrategy === 'local') {
        Text($r('app.string.cloud_local_conflict_scope')).fontSize(this.ui.secondary).fontColor(this.fontSecondary)
          .width('100%').padding({ bottom: 10, top: 4 })
      }
      Divider().color(this.dividerColor)
      this.row($r('sys.symbol.folder'), $r('app.string.cloud_ui_location'), 'location')
      if (!this.cards()) {
        Blank().height(10)
        this.section($r('app.string.cloud_ui_management'))
        this.row($r('sys.symbol.person'), $r('app.string.cloud_ui_account'), 'account')
      }
      Divider().color(this.dividerColor)
      this.row($r('sys.symbol.clock'), $r('app.string.cloud_ui_history'), 'history')
      Divider().color(this.dividerColor)
      this.row($r('sys.symbol.slider_horizontal_2'), $r('app.string.cloud_ui_advanced'), 'advanced')
    }.width('100%').padding({ left: this.ui.gutter, right: this.ui.gutter,
      top: this.embedded && !this.cards() ? 10 : this.ui.gutter,
      bottom: this.embedded && !this.cards() ? 10 : this.ui.gutter })
    .backgroundColor(this.componentBackground).borderRadius(this.cards() ? 14 : 0)
  }

  @Builder
  private editAccount() {
    if (this.provider === 'huawei') {
      this.huaweiInfoRow($r('app.string.cloud_huawei_account'), $r('app.string.cloud_huawei_system_account'))
      this.huaweiInfoRow($r('app.string.cloud_huawei_location'), $r('app.string.cloud_huawei_private_space'))
      Text($r('app.string.cloud_huawei_system_hint')).fontSize(this.ui.secondary).fontColor(this.fontSecondary)
      Button($r('app.string.cloud_switch_off_open')).width('100%').height(this.ui.control)
        .backgroundColor(this.inputBackground).fontColor(this.brandColor()).fontSize(this.ui.body).borderRadius(9)
        .onClick(() => { this.openCloudSpaceSettings() })
    } else {
      if (this.panel === 'account') {
        this.configField($r('app.string.cloud_server'), (): string => this.server, true, (v: string) => { this.server = v })
        this.configField($r('app.string.cloud_account'), (): string => this.user, true, (v: string) => { this.user = v })
        Text($r('app.string.cloud_app_password')).fontSize(this.ui.secondary).fontColor(this.fontSecondary)
        TextInput({ text: this.appPassword, placeholder: this.hasPassword && !this.accountChanged() ?
          $r('app.string.cloud_ui_webdav_saved') : $r('app.string.cloud_app_password') })
          .type(InputType.Password).width('100%').fontSize(this.ui.secondary).height(this.ui.control)
          .backgroundColor(this.inputBackground).borderRadius(8)
          .enabled(!this.busyKind && (!this.task.started || !!this.task.ended))
          .onChange((value: string) => { this.editPassword(value) })
        Text($r('app.string.cloud_password_hint')).fontSize(this.ui.caption).fontColor(this.fontSecondary)
      }
      this.configField($r('app.string.cloud_remote_dir'), (): string => this.remoteDir, false,
        (v: string) => { this.remoteDir = v })
      Text($r('app.string.cloud_dir_hint')).fontSize(this.ui.caption).fontColor(this.fontSecondary)
    }
    Button(this.provider === 'webdav' ? $r('app.string.cloud_ui_save_probe') : $r('app.string.cloud_test_connection'))
      .width('100%').height(this.ui.control).fontSize(this.ui.body).fontColor(this.onBrandColor())
      .backgroundColor(this.brandFill).borderRadius(9).enabled(!this.busyKind && (!this.task.started || !!this.task.ended))
      .onClick(() => { this.runTest() })
    if (this.panel === 'account' && (this.cloudConnected || this.hasPassword) &&
      (this.provider === 'huawei' || !this.hasDraft())) {
      Button(this.provider === 'huawei' ? $r('app.string.cloud_ui_logoff') : $r('app.string.cloud_logout'))
        .width('100%').height(this.ui.control).fontSize(this.ui.body).fontColor(this.fontError)
        .backgroundColor(this.inputBackground).borderRadius(9).enabled(!this.busyKind && (!this.task.started || !!this.task.ended))
        .onClick(() => { this.logout() })
    }
  }

  @Builder
  private advanced() {
    this.section($r('app.string.cloud_ui_diagnostics'))
    if (this.restoreLines.length > 0) {
      Column({ space: 6 }) {
        ForEach(this.restoreLines, (line: string) => {
          Text(line).fontSize(this.ui.secondary).fontColor(this.fontSecondary).width('100%')
        }, (line: string) => line)
      }.width('100%').padding(12).borderRadius(10).backgroundColor(this.inputBackground)
    } else {
      LoadingProgress().width(20).height(20).color(this.brandPrimary)
    }
    if (this.pendingAction === 'download') {
      Text($r('app.string.cloud_confirm_restore')).fontSize(this.ui.secondary).fontColor(this.fontSecondary)
    }
    Button(this.pendingAction === 'download' ? $r('app.string.cloud_confirm_restore_short') :
      $r('app.string.cloud_download')).width('100%').height(this.ui.control).fontSize(this.ui.body)
      .fontColor(this.brandColor()).backgroundColor(this.inputBackground).borderRadius(9)
      .enabled(!this.busyKind && (!this.task.started || !!this.task.ended)).onClick(() => { this.runDownload() })
    if (this.provider === 'huawei') {
      Button($r('app.string.cloud_mirror_button')).width('100%').height(this.ui.control).fontSize(this.ui.body)
        .fontColor(this.brandColor()).backgroundColor(this.inputBackground).borderRadius(9)
        .enabled(!this.busyKind && (!this.task.started || !!this.task.ended)).onClick(() => { this.runMirror() })
    }
    Divider().color(this.dividerColor)
    Text(this.provider === 'huawei' ? $r('app.string.cloud_ui_hw_hint') : $r('app.string.cloud_ui_dav_hint'))
      .fontSize(this.ui.secondary).fontColor(this.fontSecondary).width('100%')
    Button(this.provider === 'huawei' ? $r('app.string.cloud_reset_cloud') : $r('app.string.cloud_ui_dav_reset'))
      .width('100%').height(this.ui.control).fontSize(this.ui.body).fontColor(this.fontError)
      .backgroundColor(this.inputBackground).borderRadius(9)
      .enabled(!this.busyKind && (!this.task.started || !!this.task.ended)).onClick(() => { this.confirmResetCloud() })
  }

  @Builder
  private subpage() {
    Column({ space: 10 }) {
      if (this.embedded && this.parentBack) {
        Text(this.title()).fontSize(this.ui.heading).fontColor(this.fontPrimary).fontWeight(FontWeight.Medium)
      }
      Text(this.provider === 'huawei' ? $r('app.string.cloud_provider_huawei') : $r('app.string.cloud_ui_dav'))
        .fontSize(this.ui.title).fontWeight(FontWeight.Medium).fontColor(this.fontPrimary)
      this.panelBody()
    }.width('100%').padding(this.ui.gutter).alignItems(HorizontalAlign.Start)
  }

  @Builder
  private panelBody() {
    if (this.panel === 'conflict') {
      ForEach(this.conflictChoices, (choice: string[], index: number) => {
        Row() {
          Text(this.tr(choice[1])).fontSize(this.ui.body).layoutWeight(1)
            .fontColor(this.conflictStrategy === choice[0] ? this.brandColor() : this.fontPrimary)
          if (this.conflictStrategy === choice[0]) {
            SymbolGlyph($r('sys.symbol.checkmark')).fontSize(16).fontColor([this.brandPrimary])
          }
        }.width('100%').constraintSize({ minHeight: this.ui.control })
        .onClick(() => {
          this.chooseConflict(index)
          this.navigate('')
        })
        Divider().color(this.dividerColor)
      }, (choice: string[]) => choice[0])
    } else if (this.panel === 'history') {
      if (this.task.started && this.task.target === PreferencesUtil.cloudTargetPrefix()) {
        Button(this.task.ended ? $r('app.string.cloud_ui_last_task') : $r('app.string.cloud_ui_in_progress'))
          .fontSize(this.ui.body).fontColor(this.brandColor()).height(this.ui.control)
          .backgroundColor(this.inputBackground).borderRadius(9).onClick(() => { this.taskOpen = true })
      }
      if (this.history.length === 0) {
        Text($r('app.string.cloud_ui_none')).fontSize(this.ui.body).fontColor(this.fontSecondary)
      }
      ForEach(this.history, (line: string) => {
        Text(this.formatActivityEntry(line)).fontSize(this.ui.secondary).fontColor(this.fontPrimary).width('100%')
        Divider().color(this.dividerColor)
      }, (line: string, index: number) => index.toString() + line)
    } else if (this.panel === 'advanced') {
      this.advanced()
    } else {
      this.editAccount()
    }
    if (!this.cards() || this.panel !== 'history') {
      this.feedback()
    }
  }

  private heightLimit(): number {
    const preferred = this.panel === 'conflict' ? 326 : this.panel === 'location' ? 380 : 680
    return Math.min(preferred, Math.max(0, this.windowHeight - (this.windowHeight < 480 ? 8 : 32)))
  }

  @Builder
  private content() {
    Scroll(this.scroller) {
      if (this.panel && (!this.cards() || this.panel === 'conflict')) {
        this.subpage()
      } else {
        Column({ space: this.cards() ? (this.roomy() ? 16 : 12) : 0 }) {
          if (this.cards()) {
            this.accountCard()
          } else {
            this.summary()
          }
          this.options()
        }.width('100%').constraintSize({ minHeight: this.embedded ? this.paneHeight : 0 })
        .justifyContent(FlexAlign.Start).padding(this.cards() ? this.ui.gutter : 0)
      }
    }.layoutWeight(1).width('100%').scrollBar(BarState.Auto).align(Alignment.TopStart)
    .backgroundColor(this.cards() ? $r('app.color.settings_bg') : this.componentBackground)
  }

  @Builder
  private header() {
    Row() {
      if (this.panel) {
        SymbolGlyph($r('sys.symbol.chevron_left')).fontSize(18).fontColor([this.fontSecondary])
          .width(this.ui.control).height(this.ui.control).accessibilityText($r('app.string.cloud_ui_return'))
          .onClick(() => { this.leave(false) })
      }
      Text(this.title()).fontColor(this.fontPrimary).fontSize(this.ui.heading).fontWeight(FontWeight.Bold)
        .layoutWeight(1).maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
      if (!this.embedded) {
        SymbolGlyph($r('sys.symbol.xmark')).fontSize(18).fontColor([this.fontSecondary])
          .width(this.ui.control).height(this.ui.control).accessibilityText($r('app.string.btn_close'))
          .onClick(() => { this.leave(true) })
      }
    }.width('100%').constraintSize({ minHeight: this.ui.toolbar + 6 })
    .padding({ left: this.panel ? 4 : this.ui.gutter, right: 6 })
    Divider().color(this.dividerColor)
  }

  @Builder
  private standalone() {
    Stack({ alignContent: this.windowWidth < 600 ? Alignment.Bottom : Alignment.Center }) {
      Column().width('100%').height('100%').backgroundColor($r('app.color.hover_overlay'))
        .onClick(() => { this.leave(true) })
      Column() {
        if (this.windowWidth < 600) {
          Row().width(40).height(4).backgroundColor(this.dividerColor).borderRadius(2).margin({ top: 10 })
        }
        this.header()
        this.content()
      }.width(this.windowWidth < 600 ? '100%' :
        Math.min(this.windowWidth - 48, this.panel || !this.wide() ? 536 : 814))
      .height(this.heightLimit())
      .constraintSize({ maxHeight: this.windowHeight < 480 ? '99%' : '94%' })
      .backgroundColor(this.componentBackground).clip(true)
      .borderRadius({ topLeft: 20, topRight: 20, bottomLeft: this.windowWidth < 600 ? 0 : 20,
        bottomRight: this.windowWidth < 600 ? 0 : 20 })
      .shadow({ radius: 22, color: this.shadowTint, offsetY: 5 })
    }.width('100%').height('100%').zIndex(190)
  }

  build() {
    if (this.embedded) {
      Column() {
        if (this.panel && !this.parentBack) {
          if (this.panel === 'conflict') {
            this.header()
          }
        }
        this.content()
      }.width('100%').height('100%').backgroundColor(this.componentBackground)
      .onAreaChange((_old: Area, area: Area) => {
        this.paneWidth = Number(area.width)
        this.paneHeight = Number(area.height)
      })
    } else {
      this.standalone()
    }
  }
}
