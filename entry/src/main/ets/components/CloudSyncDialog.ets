import { CloudSyncService, CloudSyncResult, CloudUsageInfo, RestoreStatusInfo } from '../services/CloudSyncService'
import { PreferencesUtil } from '../utils/PreferencesUtil'
import { I18nUtil } from '../utils/I18nUtil'
import common from '@ohos.app.ability.common'
import { Want } from '@kit.AbilityKit'

/**
 * Cloud settings with exactly one active provider. Only the selected
 * provider's configuration is rendered; switching never deletes the other
 * provider's saved configuration or remote data.
 */
@Component
export struct CloudSyncDialog {
  @StorageLink('themeBrandPrimary') brandPrimary: string = ''
  @StorageLink('themeButtonSecondaryBg') buttonSecondaryBg: string = ''
  @StorageLink('themeComponentBackground') componentBackground: string = ''
  @StorageLink('themeFontPrimary') fontPrimary: string = ''
  @StorageLink('themeFontSecondary') fontSecondary: string = ''
  @StorageLink('themeFontTertiary') fontTertiary: string = ''
  @StorageLink('themeFontError') fontError: string = ''
  @StorageLink('themeFontOnBrand') fontOnBrand: string = ''
  @StorageLink('themeDividerColor') dividerColor: string = ''
  @StorageLink('themeInputBackground') inputBackground: string = ''

  onRequestClose: () => void = () => {}
  /** Fired after a sync changed local data so the workspace can reload. */
  onRestored: () => void = () => {}

  @State server: string = ''
  @State user: string = ''
  @State appPassword: string = ''
  @State remoteDir: string = ''
  @State busyKind: string = ''
  @State busyStage: string = ''
  @State statusText: string = ''
  @State isError: boolean = false
  @State pendingAction: string = ''
  @State cloudUsageText: string = ''
  @State restoreLines: string[] = []
  @State resettingCloud: boolean = false
  @State provider: string = 'webdav'
  /** A password stored in preferences is never echoed back into the field. */
  /** True once a sync/test against the configured server has succeeded. */
  @State cloudConnected: boolean = false
  /** Cloud change-probe cadence in minutes (15/30/60). */
  /** Conflict strategy: 'ask' | 'local' | 'cloud'. */
  @State conflictStrategy: string = 'ask'
  /** The system cloud-space sync switch for Citeora is off on this device:
   * remote data cannot arrive, so show guidance instead of "cloud empty". */
  @State huaweiSwitchOff: boolean = false
  private conflictChoices: Array<string[]> = [
    ['local', 'cloud_conflict_local'],
    ['cloud', 'cloud_conflict_cloud'],
    ['ask', 'cloud_conflict_ask']
  ]

  aboutToAppear(): void {
    this.provider = PreferencesUtil.getCloudProvider()
    this.server = PreferencesUtil.getCloudServer()
    this.user = PreferencesUtil.getCloudUser()
    this.appPassword = PreferencesUtil.getCloudAppPassword()
    this.remoteDir = PreferencesUtil.getCloudRemoteDir()
    this.conflictStrategy = PreferencesUtil.getCloudConflictStrategy()
    // 已连接 = 完成过测试并连接（持久标记），或有过一次成功同步
    if (!this.cloudConnected) {
      this.cloudConnected = PreferencesUtil.getCloudConnectedFlag() ||
        PreferencesUtil.getCloudLastSuccessAt() > 0
    }
    this.refreshLastSyncLine()
    // Logged in = credentials are configured. A failed server attempt (the
    // 409 throttle window, offline) must not kick the user back to the
    // setup screen after every app restart.
    if (!this.cloudConnected && this.configFilled()) {
      this.cloudConnected = true
    }
    if (this.cloudConnected) {
      this.loadCloudUsage()
    }
  }

  private refreshLastSyncLine(): void {
    const at: number = PreferencesUtil.getCloudLastSuccessAt()
    if (at > 0) {
      this.cloudConnected = true
    }
    // NOTE: a zero timestamp must never flip the dialog back to the setup
    // screen here — restore-pending waits legitimately have no sync time.
    if (at <= 0) {
      return
    }
    const device: string = PreferencesUtil.getCloudLastSuccessDevice()
    const when: string = new Date(at).toLocaleString()
    this.statusText = this.tr('cloud_last_sync') + ' ' +
      (device.length > 0 ? device + ' · ' : '') + when
    this.isError = false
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
      this.appPassword.trim().length > 0 &&
      this.remoteDir.trim().length > 0
  }

  private saveConfig(): void {
    if (this.provider !== 'webdav') return
    PreferencesUtil.setCloudServer(this.server.trim())
    PreferencesUtil.setCloudUser(this.user.trim())
    PreferencesUtil.setCloudAppPassword(this.appPassword.trim())
    PreferencesUtil.setCloudRemoteDir(this.remoteDir.trim())
  }

  private selectProvider(provider: string): void {
    if (this.busyKind.length > 0 || provider === this.provider) return
    if (provider !== 'webdav' && provider !== 'huawei') return
    if (CloudSyncService.isSyncInProgress()) {
      this.setStatus(this.tr('cloud_sync_busy'), true)
      return
    }
    if (this.provider === 'webdav') this.saveConfig()
    PreferencesUtil.setCloudProvider(provider)
    // A Huawei deferred-pull retry ladder must not keep firing against a
    // provider it was never scheduled for.
    CloudSyncService.cancelDeferredPullRetry()
    // The new provider starts from the setup screen: it must pass
    // 测试并连接 before the connected UI applies to it.
    this.cloudConnected = false
    PreferencesUtil.setCloudConnectedFlag(false)
    this.provider = provider
    this.pendingAction = ''
    this.statusText = ''
    this.isError = false
    this.huaweiSwitchOff = false
    this.refreshLastSyncLine()
    const version: number = AppStorage.get<number>('cloudSyncDataVersion') ?? 0
    AppStorage.setOrCreate<number>('cloudSyncDataVersion', version + 1)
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

  /** Re-run the switch probe: the first 22400001 may have been a warm-up. */
  private async retrySwitchDetection(): Promise<void> {
    if (this.busyKind.length > 0) return
    await CloudSyncService.syncProviderTransport()
    this.huaweiSwitchOff = this.provider === 'huawei' &&
      CloudSyncService.isHuaweiSyncSwitchBlocked()
    if (!this.huaweiSwitchOff) {
      this.setStatus(this.tr('cloud_test_ok_empty'), false)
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
          .fontSize(12)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.fontError)
          .layoutWeight(1)
      }
      .width('100%')

      Text(this.tr('cloud_switch_off_body'))
        .fontSize(11)
        .fontColor(this.fontSecondary)
        .lineHeight(16)
        .width('100%')

      Text(this.tr('cloud_switch_off_open'))
        .fontSize(12)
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

      Text(this.tr('cloud_switch_off_retry'))
        .fontSize(11)
        .fontColor(this.brandColor())
        .textAlign(TextAlign.Center)
        .width('100%')
        .padding({ top: 6 })
        .opacity(this.busyKind.length === 0 ? 1.0 : 0.4)
        .onClick(() => {
          this.retrySwitchDetection()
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
    const context: common.UIAbilityContext | undefined =
      AppStorage.get<common.UIAbilityContext>('abilityContext') ?? undefined
    if (!context) return
    try {
      const s: RestoreStatusInfo = await CloudSyncService.getRestoreStatus(context)
      const lines: string[] = []
      // Metadata-only sync: only the archive matters. The legacy per-item PDF
      // channels (mirror tree, object copies, PDF pull counter) are gone, so
      // reporting them would only mislead.
      lines.push(`① 云端文件下发：${s.deliveredFiles} 个 · ${this.formatBytes(s.deliveredBytes)}` +
        (s.deliveredFiles === 0 ?
          '（华为云空间尚未开始下发；若长时间无变化，请在 系统设置→华为账号→云空间→应用数据 中开启 Citeora 的同步开关）' : ''))
      lines.push(`② 元数据归档：${s.archiveReady ? '已到位 ✓' : '等待系统下发…'}`)
      if (s.archiveReady) {
        lines.push(`③ 文献导入：${s.localItems} 篇`)
      } else {
        lines.push(`③ 文献导入：归档到位后自动导入`)
      }
      // PDF coverage: how many imported items have their PDF on this device.
      const withPdf: number = Math.max(0, s.localItems - s.itemsWithoutPdf)
      if (s.itemsWithoutPdf > 0) {
        lines.push(`④ 本地 PDF：${withPdf}/${s.localItems} 篇（剩余 ${s.itemsWithoutPdf} 篇，点“立即同步”继续拉取，每次最多 500 篇）`)
      } else if (s.localItems > 0) {
        lines.push(`④ 本地 PDF：${s.localItems}/${s.localItems} 篇 全部就绪 ✓`)
      }
      this.restoreLines = lines
      this.cloudUsageText = ''
    } catch (_e) {
      this.restoreLines = []
    }
  }

  private confirmResetCloud(): void {
    try {
      this.getUIContext().showAlertDialog({
        title: '重置云端数据？',
        message: '将清空应用云空间中的全部文件（含重复副本），然后用当前文库重新上传一份干净数据。本地文献与 PDF 不受影响。',
        primaryButton: { value: '取消', action: () => {} },
        secondaryButton: {
          value: '重置',
          action: () => {
            this.runResetCloud()
          }
        }
      })
    } catch (_e) {
    }
  }

  private async runResetCloud(): Promise<void> {
    if (this.resettingCloud || this.busyKind.length > 0) return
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
      this.resettingCloud = false
      // Block auto-sync for 5 minutes so the daemon can finish processing
      // the deletions; the user manually taps "立即同步" when ready.
      PreferencesUtil.setCloudPullBlockedUntil(Date.now() + 5 * 60 * 1000)
      PreferencesUtil.setCloudPushBlockedUntil(Date.now() + 5 * 60 * 1000)
      this.setStatus('云端已重置，可手动点击"立即同步"上传干净数据', false)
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
    if (this.busyKind.length > 0) {
      return
    }
    if (!this.configFilled()) {
      this.setStatus(this.tr('cloud_fill_all'), true)
      return
    }
    this.saveConfig()
    this.busyKind = 'testing'
    this.pendingAction = ''
    try {
      const context: common.UIAbilityContext | undefined =
        AppStorage.get<common.UIAbilityContext>('abilityContext') ?? undefined
      if (context) {
        await CloudSyncService.syncProviderTransport()
        // Auto-create the remote folder so first-run test also prepares it.
        await CloudSyncService.ensureRemoteFolder(context)
      }
      const result: CloudSyncResult = await CloudSyncService.probeCloudLibrary()
      if (!result.success) {
        this.setStatus(this.tr('cloud_test_failed') + result.message, true)
        // Transient failures (409 throttle, offline) keep the logged-in card;
        // only an explicit credentials rejection drops back to setup.
        if (result.message.indexOf('401') >= 0) {
          this.cloudConnected = false
        }
        if (result.message.indexOf('409') >= 0) {
          // The provider is throttling this device: pause automatic sync for
          // a few minutes instead of hammering it and extending the block.
          const until: number = Date.now() + 10 * 60 * 1000
          PreferencesUtil.setCloudPullBlockedUntil(until)
          PreferencesUtil.setCloudPushBlockedUntil(until)
        }
      } else if (!result.cloudHasArchive) {
        this.cloudConnected = true;
        PreferencesUtil.setCloudConnectedFlag(true);
        // On Huawei an empty probe can mean the sync switch is off: surface
        // that instead of the misleading "cloud is empty".
        this.huaweiSwitchOff = this.provider === 'huawei' &&
          CloudSyncService.isHuaweiSyncSwitchBlocked()
        if (this.huaweiSwitchOff) {
          this.setStatus(this.tr('cloud_switch_off_title'), true)
        } else {
          this.setStatus(this.tr('cloud_test_ok_empty'), false)
        }
      } else {
        this.huaweiSwitchOff = false
        this.setStatus(this.tr('cloud_test_ok'), false);
        this.cloudConnected = true;
        PreferencesUtil.setCloudConnectedFlag(true);
      }
    } catch (e) {
      this.setStatus(this.tr('cloud_test_failed') + (e as Error).message, true)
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
    this.saveConfig()
    // An app-start auto sync may still hold the sync lock (the Huawei pull
    // alone can wait minutes for lazy materialization). The user's explicit
    // request must not bounce off with "sync in progress" — queue behind the
    // running pass and start right after it finishes.
    let waitedMs: number = 0
    while (CloudSyncService.isSyncInProgress() && waitedMs < 10 * 60 * 1000) {
      this.busyKind = 'syncing'
      this.busyStage = '自动同步进行中，完成后自动开始本次同步…'
      await new Promise<void>((resolve: () => void) => setTimeout(resolve, 1000))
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
        // The deferred message explains the retry plan; show it verbatim
        // even when this pass restored PDFs (changed=true) — "upload done"
        // would be factually wrong, the push was skipped.
        this.huaweiSwitchOff = false
        this.setStatus(result.message, false)
        this.showToast(result.message)
        this.refreshLastSyncLine()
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
        this.setStatus(this.tr('cloud_done_upload'), false)
        this.refreshLastSyncLine()
        this.showToast(this.tr('cloud_done_upload'))
        this.onRestored()
      } else {
        this.setStatus(this.tr('cloud_action_failed') + ' ' + result.message, true)
        this.showToast(this.tr('cloud_action_failed') + ' ' + result.message)
      }
    } finally {
      this.busyKind = ''
      this.busyStage = ''
      this.loadCloudUsage()
    }
  }

  private async runDownload(): Promise<void> {
    if (this.busyKind.length > 0) {
      return
    }
    if (!this.configFilled()) {
      this.setStatus(this.tr('cloud_fill_all'), true)
      return
    }
    this.saveConfig()
    if (this.pendingAction !== 'download') {
      this.busyKind = 'testing'
      try {
        const result: CloudSyncResult = await CloudSyncService.probeCloudLibrary()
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
        this.setStatus(this.tr('cloud_action_failed') + ' ' + result.message, true)
      }
    } finally {
      this.busyKind = ''
      this.busyStage = ''
    }
  }

  @Builder
  private configField(label: ResourceStr, value: string, isPassword: boolean,
    onChange: (v: string) => void) {
    Text(label)
      .fontSize(12)
      .fontColor(this.fontTertiary)
      .width('100%')
      .margin({ bottom: 4 })
    TextInput({
      text: value,
    })
      .fontSize(13)
      .width('100%')
      .margin({ bottom: 12 })
      .type(isPassword ? InputType.Password : InputType.Normal)
      .onChange((v: string) => {
        onChange(v)
        // Persist as the user types so closing the dialog without tapping an
        // action can never lose the entered credentials again.
        this.saveConfig()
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

  private buttonBgColor(): string {
    return this.buttonSecondaryBg.length > 0 ? this.buttonSecondaryBg : '#eef1f5'
  }

  @Builder
  private providerMenuBuilder() {
    Menu() {
      MenuItem({
        content: (this.provider === 'webdav' ? '✓  ' : '') +
          this.tr('cloud_provider_webdav')
      })
        .onClick(() => {
          this.selectProvider('webdav')
        })
      MenuItem({
        content: (this.provider === 'huawei' ? '✓  ' : '') +
          this.tr('cloud_provider_huawei')
      })
        .onClick(() => {
          this.selectProvider('huawei')
        })
    }
  }

  @Builder
  private huaweiInfoRow(label: ResourceStr, value: ResourceStr) {
    Row({ space: 12 }) {
      Text(label)
        .fontSize(12)
        .fontColor(this.fontSecondary)
        .layoutWeight(1)
      Text(value)
        .fontSize(12)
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
    this.saveConfig()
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
    } finally {
      this.busyKind = ''
      this.busyStage = ''
    }
  }

  build() {
    Column() {
      // Header
      Row() {
        Text($r('app.string.cloud_sync_title'))
          .fontSize(16)
          .fontWeight(FontWeight.Bold)
          .fontColor(this.fontPrimary)
          .layoutWeight(1)
        Text('×')
          .fontSize(18)
          .fontColor(this.fontSecondary)
          .padding({ left: 10, right: 4 })
          .onClick(() => {
            this.saveConfig()
            this.onRequestClose()
          })
      }
      .width('100%')
      .margin({ bottom: 10 })

      Scroll() {
        Column() {
          if (this.cloudConnected) {
            this.connectedCard()
            if (this.provider === 'webdav') {
              // Keep the remote folder visible and editable while logged in:
              // it is saved on every change and auto-created on the next sync.
              this.configField($r('app.string.cloud_remote_dir'), this.remoteDir, false,
                (v: string) => { this.remoteDir = v })
            } else {
              // Huawei: the sync location is fixed inside the system app
              // cloud space, so show it as read-only info instead of a field.
              Column() {
                this.huaweiInfoRow($r('app.string.cloud_huawei_account'),
                  $r('app.string.cloud_huawei_system_account'))
                Divider().color(this.dividerColor)
                this.huaweiInfoRow($r('app.string.cloud_huawei_location'),
                  $r('app.string.cloud_huawei_private_space'))
              }
              .width('100%')
              .padding({ left: 12, right: 12, top: 4, bottom: 4 })
              .backgroundColor(this.inputBackground)
              .borderRadius(8)
              .margin({ bottom: 14 })
            }
            if (this.provider === 'huawei' && this.huaweiSwitchOff) {
              this.huaweiSwitchBanner()
            }
            this.conflictSection()
            this.syncActionSection()
          } else {
            this.configSection()
          }

          if (this.busyKind.length > 0) {
            Row({ space: 8 }) {
              LoadingProgress()
                .width(16)
                .height(16)
                .color(this.brandPrimary)
              Text(this.busyStage.length > 0 ? this.busyStage :
                (this.statusText.length > 0 ? this.statusText : '…'))
                .fontSize(12)
                .fontColor(this.fontSecondary)
            }
            .width('100%')
            .margin({ top: 8 })
          } else if (this.statusText.length > 0) {
            Text(this.statusText)
              .fontSize(12)
              .fontColor(this.isError ? this.fontError : this.fontSecondary)
              .width('100%')
              .margin({ top: 8 })
          }
        }
        .width('100%')
        .alignItems(HorizontalAlign.Start)
      }
      .width('100%')
      .constraintSize({ maxHeight: 520 })
      .align(Alignment.TopStart)
      .scrollBar(BarState.Auto)
    }
    .width('100%')
    .padding(16)
    .backgroundColor(this.componentBackground)
  }

  @Builder
  private connectedCard() {
    Row({ space: 10 }) {
      Column()
        .width(10)
        .height(10)
        .borderRadius(5)
        .backgroundColor('#34c759')
        .margin({ left: 2 })
      Column({ space: 2 }) {
        Text(this.accountTitle())
          .fontSize(14)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.fontPrimary)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        Text(this.connectedSubtitle())
          .fontSize(11)
          .fontColor(this.fontTertiary)
          .maxLines(1)
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)
      Text($r('app.string.cloud_logout'))
        .fontSize(11)
        .fontColor(this.fontError)
        .padding({ left: 10, right: 10, top: 5, bottom: 5 })
        .borderRadius(6)
        .border({ width: 1, color: this.fontError })
        .opacity(this.busyKind.length === 0 ? 1.0 : 0.4)
        .onClick(() => {
          this.logout()
        })
    }
    .width('100%')
    .padding(12)
    .borderRadius(10)
    .backgroundColor(this.inputBackground)
    .border({ width: 1, color: this.dividerColor })
    .margin({ bottom: 14 })
  }

  /** The connected card headline: the WebDAV account name, or the system
   * Huawei ID description when the Huawei provider is active. */
  private accountTitle(): string {
    if (this.provider === 'huawei') {
      const device: string = CloudSyncService.deviceName()
      const account: string = this.tr('cloud_huawei_system_account')
      return device.length > 0 ? device + ' · ' + account : account
    }
    return this.user
  }

  @Builder
  private configSection() {
    Text($r('app.string.cloud_provider_label'))
      .fontSize(12)
      .fontColor(this.fontTertiary)
      .width('100%')
      .margin({ bottom: 4 })

    Row({ space: 8 }) {
      Text(this.provider === 'huawei' ?
        $r('app.string.cloud_provider_huawei') : $r('app.string.cloud_provider_webdav'))
        .fontSize(14)
        .fontWeight(FontWeight.Medium)
        .fontColor(this.primaryTextColor())
        .layoutWeight(1)
      Text('⌄')
        .fontSize(14)
        .fontColor(this.fontSecondary)
    }
    .width('100%')
    .padding({ left: 12, right: 12, top: 10, bottom: 10 })
    .backgroundColor(this.inputBackground)
    .border({ width: 1, color: this.dividerColor })
    .borderRadius(8)
    .margin({ bottom: 14 })
    .opacity(this.busyKind.length === 0 ? 1.0 : 0.5)
    .bindMenu(this.providerMenuBuilder)

    if (this.provider === 'webdav') {
      this.configField($r('app.string.cloud_server'), this.server, false,
        (v: string) => { this.server = v })
      this.configField($r('app.string.cloud_account'), this.user, false,
        (v: string) => { this.user = v })
      this.passwordField()
      Text($r('app.string.cloud_password_hint'))
        .fontSize(10)
        .fontColor(this.fontTertiary)
        .width('100%')
        .margin({ bottom: 12 })
      this.configField($r('app.string.cloud_remote_dir'), this.remoteDir, false,
        (v: string) => { this.remoteDir = v })
      Text($r('app.string.cloud_dir_hint'))
        .fontSize(10)
        .fontColor(this.fontTertiary)
        .width('100%')
        .margin({ bottom: 12 })
    } else {
      Column() {
        this.huaweiInfoRow($r('app.string.cloud_huawei_account'),
          $r('app.string.cloud_huawei_system_account'))
        Divider().color(this.dividerColor)
        this.huaweiInfoRow($r('app.string.cloud_huawei_location'),
          $r('app.string.cloud_huawei_private_space'))
      }
      .width('100%')
      .padding({ left: 12, right: 12, top: 4, bottom: 4 })
      .backgroundColor(this.inputBackground)
      .borderRadius(8)
      .margin({ bottom: 8 })

      Text($r('app.string.cloud_huawei_system_hint'))
        .fontSize(10)
        .fontColor(this.fontTertiary)
        .lineHeight(16)
        .width('100%')
        .margin({ bottom: 10 })
    }

    // Primary action of the unconnected state: test + connect in one tap.
    Text($r('app.string.cloud_test_and_connect'))
      .fontSize(14)
      .fontWeight(FontWeight.Medium)
      .fontColor(this.busyKind === 'testing' ? this.onBrandColor() : this.onBrandColor())
      .maxLines(1)
      .textAlign(TextAlign.Center)
      .width('100%')
      .padding({ top: 11, bottom: 11 })
      .borderRadius(8)
      .backgroundColor(this.brandColor())
      .opacity(this.busyKind.length === 0 ? 1.0 : 0.4)
      .onClick(() => {
        this.runTest()
      })
      .margin({ bottom: 12 })
  }

  @Builder
  private passwordField() {
    Text($r('app.string.cloud_app_password'))
      .fontSize(12)
      .fontColor(this.fontTertiary)
      .width('100%')
      .margin({ bottom: 4 })
    Row() {
      TextInput({
        text: this.appPassword,
      })
        .fontSize(13)
        .layoutWeight(1)
        .type(InputType.Password)
        .onChange((v: string) => {
          this.appPassword = v
          this.saveConfig()
        })
    }
    .width('100%')
    .backgroundColor(this.inputBackground)
    .borderRadius(6)
    .margin({ bottom: 12 })
  }

  @Builder
  private conflictSection() {
    Text($r('app.string.cloud_conflict_title'))
      .fontSize(12)
      .fontColor(this.fontTertiary)
      .width('100%')
      .margin({ bottom: 6 })
    Row({ space: 8 }) {
      ForEach(this.conflictChoices, (choice: Array<string>) => {
        Text(this.tr(choice[1]))
          .fontSize(11)
          .fontColor(this.conflictStrategy === choice[0] ?
            this.onBrandColor() : this.fontSecondary)
          .backgroundColor(this.conflictStrategy === choice[0] ?
            this.brandColor() : this.inputBackground)
          .borderRadius(6)
          .padding({ left: 10, right: 10, top: 5, bottom: 5 })
          .onClick(() => {
            this.conflictStrategy = choice[0]
            PreferencesUtil.setCloudConflictStrategy(choice[0])
          })
      }, (choice: Array<string>) => choice[0])
    }
    .width('100%')
    .margin({ bottom: 14 })
  }

  @Builder
  private syncActionSection() {
    Text(this.busyKind === 'syncing' ?
      this.tr('cloud_sync_busy') : $r('app.string.cloud_upload'))
      .fontSize(14)
      .fontWeight(FontWeight.Medium)
      .fontColor(this.busyKind === 'syncing' ? this.onBrandColor() : this.primaryTextColor())
      .maxLines(1)
      .textAlign(TextAlign.Center)
      .width('100%')
      .padding({ top: 11, bottom: 11 })
      .borderRadius(8)
      .backgroundColor(this.busyKind === 'syncing' ? this.brandColor() : this.buttonBgColor())
      .border({ width: this.busyKind === 'syncing' ? 0 : 1, color: this.dividerColor })
      .opacity(this.busyKind.length === 0 ? 1.0 : 0.4)
      .onClick(() => {
        if (this.busyKind.length === 0) {
          this.runUpload()
        }
      })
      .margin({ bottom: 12 })

    // 云空间维护：恢复进度诊断 + 重置（清理重复副本后重新干净上传）
    Row({ space: 8 }) {
      Text('恢复进度')
        .fontSize(12)
        .fontWeight(FontWeight.Medium)
        .fontColor(this.fontPrimary)
        .layoutWeight(1)
    }
    .width('100%')
    .margin({ bottom: 4 })

    if (this.restoreLines.length > 0) {
      Column() {
        ForEach(this.restoreLines, (line: string) => {
          Text(line)
            .fontSize(11)
            .fontColor(this.fontSecondary)
            .width('100%')
            .margin({ bottom: 3 })
        }, (line: string) => line)
      }
      .width('100%')
      .padding(10)
      .borderRadius(8)
      .backgroundColor(this.inputBackground)
      .alignItems(HorizontalAlign.Start)
      .margin({ bottom: 6 })
    } else {
      Text('恢复进度统计中…')
        .fontSize(11)
        .fontColor(this.fontTertiary)
        .width('100%')
        .margin({ bottom: 6 })
    }
    Text($r('app.string.cloud_reset_cloud'))
      .fontSize(13)
      .fontColor(this.resettingCloud ? this.fontTertiary : this.fontError)
      .textAlign(TextAlign.Center)
      .width('100%')
      .padding({ top: 10, bottom: 10 })
      .borderRadius(8)
      .border({ width: 1, color: this.fontError })
      .opacity(this.resettingCloud || this.busyKind.length > 0 ? 0.5 : 1.0)
      .onClick(() => {
        if (this.busyKind.length === 0 && !this.resettingCloud) {
          this.confirmResetCloud()
        }
      })
      .margin({ bottom: 4 })
    Text($r('app.string.cloud_reset_cloud_hint'))
      .fontSize(10)
      .fontColor(this.fontTertiary)
      .width('100%')
      .margin({ bottom: 8 })
  }


  private formatActivityEntry(entry: string): string {
    const sep: number = entry.indexOf('|')
    if (sep <= 0) return entry
    const when: Date = new Date(Number(entry.substring(0, sep)))
    const hh: string = when.getHours().toString().padStart(2, '0')
    const mm: string = when.getMinutes().toString().padStart(2, '0')
    return hh + ':' + mm + '  ' + entry.substring(sep + 1)
  }

  private connectedSubtitle(): string {
    const provider: string = this.provider === 'huawei' ?
      this.tr('cloud_provider_huawei') : this.tr('cloud_provider_webdav')
    const rel: string = this.relativeSyncText()
    if (rel.length === 0) {
      return provider + ' · ' + this.tr('cloud_status_connected')
    }
    return provider + ' · ' + this.tr('cloud_status_connected') +
      ' · ' + rel + this.tr('cloud_synced_tail')
  }

  private relativeSyncText(): string {
    const at: number = PreferencesUtil.getCloudLastSuccessAt()
    if (at <= 0) return ''
    const diffMs: number = Date.now() - at
    const minutes: number = Math.floor(diffMs / 60000)
    const context: common.UIAbilityContext | undefined =
      AppStorage.get<common.UIAbilityContext>('abilityContext') ?? undefined
    if (!context) return ''
    if (minutes < 1) {
      return I18nUtil.getString(context, $r('app.string.cloud_rel_now').id)
    }
    if (minutes < 60) {
      return I18nUtil.format(context, $r('app.string.cloud_rel_min').id,
        minutes.toString())
    }
    const hours: number = Math.floor(minutes / 60)
    if (hours < 24) {
      return I18nUtil.format(context, $r('app.string.cloud_rel_hour').id,
        hours.toString())
    }
    const days: number = Math.floor(hours / 24)
    return I18nUtil.format(context, $r('app.string.cloud_rel_day').id,
      days.toString())
  }

  private logout(): void {
    PreferencesUtil.setCloudAppPassword('')
    this.appPassword = ''
    this.cloudConnected = false
    PreferencesUtil.setCloudAutoSyncEnabled(false)
    PreferencesUtil.setCloudConnectedFlag(false)
    PreferencesUtil.setCloudPullBlockedUntil(0)
    PreferencesUtil.setCloudPushBlockedUntil(0)
    // Clear the success markers too — otherwise the next launch would show
    // the connected card even though the credentials are gone.
    PreferencesUtil.setCloudLastSuccess(0, '')
    PreferencesUtil.setCloudPushedSha('')
    PreferencesUtil.setCloudRemoteEtag('')
    this.statusText = this.tr('cloud_status_not_connected')
    this.isError = false
  }
}
