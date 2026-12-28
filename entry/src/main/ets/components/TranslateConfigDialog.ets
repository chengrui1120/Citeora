import { preferences } from '@kit.ArkData'
import { FoldInsets, LayoutMetrics } from '../utils/LayoutMetrics'
import { TranslateManager } from '../services/translate/TranslateManager'
import { PreferencesUtil } from '../utils/PreferencesUtil'
import { I18nUtil } from '../utils/I18nUtil'
import { LlmService } from '../services/llm/LlmService'
import { TranslateServiceRegistry } from '../services/translate/TranslateServiceRegistry'
import { TranslateSecretStore } from '../services/translate/TranslateSecretStore'
import {
  TRANSLATE_LANGUAGES,
  TranslateLangOption,
  TranslateServiceDef,
  translateLangName
} from '../services/translate/TranslateTypes'

const COLOR_OK: string = '#4caf50'
const COLOR_DANGER: string = '#f44336'

/** Services exposing an editable self-hosted endpoint in this dialog. */
const SERVICE_ENDPOINT_LABEL_KEYS: Record<string, string> = {
  'deeplx': 'translate_config_endpoint_deeplx',
  'deeplcustom': 'translate_config_endpoint_deeplcustom',
  'libretranslate': 'translate_config_endpoint_libretranslate',
  'mtranserver': 'translate_config_endpoint_mtranserver'
}

interface TranslateServiceGroupSpec {
  category: string
  labelKey: string
}

const TRANSLATE_SERVICE_GROUPS: Array<TranslateServiceGroupSpec> = [
  { category: 'free', labelKey: 'translate_group_free' },
  { category: 'keyed', labelKey: 'translate_group_keyed' },
  { category: 'signed', labelKey: 'translate_group_signed' },
  { category: 'llm', labelKey: 'translate_group_llm' }
]

/**
 * Embedded translation settings: default service (grouped free/keyed/signed/llm),
 * source/target languages, up to 2 fallback services, and the dynamic
 * per-service area (API key, self-hosted endpoints, MyMemory email, LLM status).
 */
@Component
export struct TranslateConfigDialog {
  @Prop parentBack: boolean = false
  @StorageProp('layoutMetrics') ui: LayoutMetrics = new LayoutMetrics()
  @State currentServiceId: string = 'google'
  @State sourceLang: string = 'auto'
  @State targetLang: string = 'zh-CN'
  @State candidates: Array<string> = []
  @State configTargetId: string = 'google'
  @State candidateGroupCollapsed: Record<string, boolean> = {}
  @State badgeRevision: number = 0
  // Per-service secret edit buffers (session-scoped). Unsaved edits survive
  // config-target switches; save() only persists services marked dirty so a
  // not-yet-loaded store is never overwritten with an empty buffer.
  private secretBufs: Record<string, string> = {}
  private secretDirtyIds: Record<string, boolean> = {}
  @State deeplxBuf: string = ''
  @State deeplcustomBuf: string = ''
  @State libretranslateBuf: string = ''
  @State mtranserverBuf: string = ''
  @State mymemoryEmailBuf: string = ''
  @State llmReady: boolean = false
  @StorageProp('foldInsets') fold: FoldInsets = new FoldInsets()
  @State availableWidth: number = 0
  @State availableHeight: number = 0
  @State page: string = 'prefs'
  @State featureEnabled: boolean = false
  @State pdfMode: string = 'manual'
  @State pdfDisplay: string = 'auto'
  @State delay: number = 800
  @State minLength: number = 8
  @State words: boolean = false
  @State saving: boolean = false
  @State testing: boolean = false
  @State testOutput: string = ''
  @State testError: string = ''
  @State elapsed: number = 0
  @State secretText: string = ''
  private probeSequence: number = 0
  private loadedDraft: string = ''
  private attached: boolean = false
  private scroller: Scroller = new Scroller()
  registerLeave: (handler: ((back: boolean, leave: () => void) => void) | null) => void = () => {}
  onRequestClose?: () => void
  controller?: CustomDialogController
  services: Array<TranslateServiceDef> = []
  preferZh: boolean = true
  resContext: Context | null = null

  @StorageProp('themeRowSelected') selectedBg: string = ''
  @StorageLink('themeBrandPrimary') brandPrimary: string = ''
  @StorageLink('themeFontPrimary') fontPrimary: string = ''
  @StorageLink('themeFontSecondary') fontSecondary: string = ''
  @StorageLink('themeFontTertiary') fontTertiary: string = ''
  @StorageLink('themeCardBackground') cardBackground: string = ''
  @StorageLink('themePageBackground') pageBackground: string = ''
  @StorageLink('themeComponentBackground') componentBackground: string = ''
  @StorageLink('themeInputBackground') inputBackground: string = ''
  @StorageLink('themeDividerColor') dividerColor: string = ''

  aboutToAppear(): void {
    this.attached = true
    this.registerLeave((back: boolean, leave: () => void): void => this.requestClose(back, leave))
    this.featureEnabled = PreferencesUtil.getTranslateEnabled()
    this.pdfMode = PreferencesUtil.getPdfTranslationMode()
    this.pdfDisplay = PreferencesUtil.getPdfTranslationDisplay()
    this.delay = PreferencesUtil.getPdfTranslationDelay()
    this.minLength = PreferencesUtil.getPdfTranslationMinLength()
    this.words = PreferencesUtil.getPdfTranslationWords()
    this.services = TranslateServiceRegistry.getAllServices()
    this.preferZh = PreferencesUtil.isAppLanguageZh()
    const storedService: string = PreferencesUtil.getTranslateService()
    this.currentServiceId = TranslateServiceRegistry.hasService(storedService) ? storedService : 'google'
    this.sourceLang = PreferencesUtil.getTranslateSourceLang()
    this.targetLang = PreferencesUtil.getTranslateTargetLang()
    this.candidates = this.sanitizeCandidates(PreferencesUtil.getTranslateFallbackServiceIds())
    this.configTargetId = this.currentServiceId
    this.ensureSecretBufLoaded(this.configTargetId)
    // Candidate groups: free expanded, the other three collapsed by default.
    this.candidateGroupCollapsed = {
      'free': false,
      'keyed': true,
      'signed': true,
      'llm': true
    }
    this.llmReady = LlmService.isConfigured()
    this.deeplxBuf = PreferencesUtil.getDeeplxEndpoint()
    this.deeplcustomBuf = PreferencesUtil.getDeeplcustomEndpoint()
    this.libretranslateBuf = PreferencesUtil.getLibretranslateEndpoint()
    this.mtranserverBuf = PreferencesUtil.getMtranserverEndpoint()
    this.mymemoryEmailBuf = PreferencesUtil.getMymemoryEmail()
    this.loadedDraft = JSON.stringify(this.draft())
  }

  aboutToDisappear(): void {
    this.attached = false
    this.probeSequence++
    this.registerLeave(null)
    this.secretBufs = {}
    this.secretDirtyIds = {}
    this.secretText = ''
  }


  /**
   * Resolve the host context and make sure the secret store is loaded
   * (idempotent init shared with TranslateManager). Runs on mount —
   * getUIContext() is not reliable inside aboutToAppear.
   */
  private ensureSecretStore(): void {
    const ctx: Context | undefined = this.getUIContext().getHostContext()
    if (ctx === undefined || ctx === null) {
      return
    }
    if (this.resContext === null) {
      this.resContext = ctx
    }
    TranslateSecretStore.init(ctx).then((): void => {
      if (!this.attached) return
      // Lazy-load the current config target's stored secret; dirty services
      // keep their in-session edit (per-service dirty protection).
      this.ensureSecretBufLoaded(this.configTargetId)
      // Secret store finished loading — re-evaluate the candidate badges.
      this.badgeRevision++
    }).catch((): void => {
    })
  }

  // ---------- state helpers ----------

  private resByName(name: string): string {
    if (name.length === 0) {
      return ''
    }
    if (this.resContext === null) {
      const ctx: Context | undefined = this.getUIContext().getHostContext()
      if (ctx === undefined || ctx === null) {
        return ''
      }
      this.resContext = ctx
    }
    return I18nUtil.getStringByName(this.resContext, name)
  }

  /** Change 7: service definition currently rendered by the config area. */
  private configTargetDef(): TranslateServiceDef | null {
    return TranslateServiceRegistry.getServiceById(this.configTargetId)
  }

  /**
   * Change 7: lazily mirror a service's stored secret into the session buffer.
   * Skipped when the user edited that service (dirty keeps unsaved edits) or
   * when the secret store has not finished loading yet.
   */
  private ensureSecretBufLoaded(serviceId: string): void {
    if (this.secretDirtyIds[serviceId] === true) {
      this.secretText = this.secretBufs[serviceId] ?? ''
      return
    }
    if (!TranslateSecretStore.isLoaded()) {
      this.secretText = ''
      return
    }
    this.secretBufs[serviceId] = TranslateSecretStore.getSecret(serviceId)
    this.secretText = this.secretBufs[serviceId]
  }

  private serviceName(def: TranslateServiceDef): string {
    const name: string = this.resByName(def.nameKey)
    return name.length > 0 ? name : def.id
  }

  /** Change 7: display name of the config-area target service. */
  private configTargetName(): string {
    const def: TranslateServiceDef | null = this.configTargetDef()
    return def === null ? this.configTargetId : this.serviceName(def)
  }

  private hasSecretField(): boolean {
    const def: TranslateServiceDef | null = this.configTargetDef()
    return def !== null && def.secretPlaceholderKey.length > 0
  }

  private secretRequired(): boolean {
    const def: TranslateServiceDef | null = this.configTargetDef()
    return def !== null && def.requiresSecret
  }

  private secretPlaceholderText(): string {
    const def: TranslateServiceDef | null = this.configTargetDef()
    return def === null ? '' : this.resByName(def.secretPlaceholderKey)
  }

  private formatHint(): string {
    const def: TranslateServiceDef | null = this.configTargetDef()
    return def === null ? '' : def.secretFormatHint
  }

  private endpointLabel(): string {
    const key: string = SERVICE_ENDPOINT_LABEL_KEYS[this.configTargetId] ?? ''
    return key.length > 0 ? this.resByName(key) : this.resByName('translate_config_endpoint')
  }

  private servicesOfCategory(category: string): Array<TranslateServiceDef> {
    const result: Array<TranslateServiceDef> = []
    for (const svc of this.services) {
      if (svc.category === category) {
        result.push(svc)
      }
    }
    return result
  }

  private sanitizeCandidates(raw: Array<string>): Array<string> {
    const cleaned: Array<string> = []
    for (const id of raw) {
      if (id === this.currentServiceId) {
        continue
      }
      if (!TranslateServiceRegistry.hasService(id)) {
        continue
      }
      if (cleaned.indexOf(id) >= 0) {
        continue
      }
      if (cleaned.length >= 2) {
        break
      }
      cleaned.push(id)
    }
    return cleaned
  }

  // ---------- actions ----------

  private showToast(message: string): void {
    if (message.length === 0) {
      return
    }
    try {
      this.getUIContext().getPromptAction().showToast({ message: message })
    } catch (_e) {
    }
  }

  private toggleCandidateGroup(category: string): void {
    const collapsed: boolean = this.candidateGroupCollapsed[category]
    this.candidateGroupCollapsed[category] = !collapsed
  }
  /** Current in-dialog endpoint buffer for a self-hosted endpoint service. */
  private endpointBufOf(serviceId: string): string {
    switch (serviceId) {
      case 'deeplx':
        return this.deeplxBuf
      case 'deeplcustom':
        return this.deeplcustomBuf
      case 'libretranslate':
        return this.libretranslateBuf
      case 'mtranserver':
        return this.mtranserverBuf
      default:
        return ''
    }
  }

  /**
   * Six-state config status for a candidate row, pure in-memory computation:
   * ok / warn_secret / warn_endpoint / warn_llm / free / loading.
   * Reads this.badgeRevision so badge rows re-render when secrets are
   * edited, saved, or the secret store finishes loading.
   */
  private badgeStatusFor(svc: TranslateServiceDef): string {
    if (this.badgeRevision < 0) {
      return 'loading'
    }
    if (svc.id === 'llm') {
      return this.llmReady ? 'ok' : 'warn_llm'
    }
    if (svc.id === 'deeplcustom' && !this.endpointBufOf(svc.id).trim()) return 'warn_endpoint'
    if (svc.requiresSecret) {
      if (this.secretDirtyIds[svc.id] === true) {
        return (this.secretBufs[svc.id] ?? '').length > 0 ? 'ok' : 'warn_secret'
      }
      if (!TranslateSecretStore.isLoaded()) {
        return 'loading'
      }
      return TranslateSecretStore.getSecret(svc.id).length > 0 ? 'ok' : 'warn_secret'
    }
    if (SERVICE_ENDPOINT_LABEL_KEYS[svc.id] !== undefined) {
      return this.endpointBufOf(svc.id).length > 0 ? 'ok' : 'warn_endpoint'
    }
    return 'free'
  }

  private badgeText(status: string): string {
    switch (status) {
      case 'ok':
        return this.resByName('translate_badge_configured')
      case 'warn_secret':
        return this.resByName('translate_badge_missing_secret')
      case 'warn_endpoint':
        return this.resByName('translate_badge_missing_endpoint')
      case 'warn_llm':
        return this.resByName('translate_badge_llm_not_configured')
      case 'free':
        return this.resByName('translate_badge_free')
      default:
        // loading: neutral de-emphasized placeholder, no extra resource key.
        return '…'
    }
  }

  private badgeColor(status: string): string {
    switch (status) {
      case 'ok':
        return COLOR_OK
      case 'warn_secret':
      case 'warn_endpoint':
      case 'warn_llm':
        return COLOR_DANGER
      default:
        return this.fontTertiary
    }
  }


  private t(zh: string, en: string): string {
    return this.preferZh ? zh : en
  }

  private draft(): Record<string, preferences.ValueType> {
    const values: Record<string, preferences.ValueType> = {}
    values['translateEnabled'] = this.featureEnabled
    values['translateService'] = this.currentServiceId
    values['translateSourceLang'] = this.sourceLang
    values['translateTargetLang'] = this.targetLang
    values['translateFallbackServices'] = JSON.stringify(this.candidates)
    values['deeplxEndpoint'] = this.deeplxBuf.trim()
    values['deeplcustomEndpoint'] = this.deeplcustomBuf.trim()
    values['libretranslateEndpoint'] = this.libretranslateBuf.trim()
    values['mtranserverEndpoint'] = this.mtranserverBuf.trim()
    values['mymemoryEmail'] = this.mymemoryEmailBuf.trim()
    values['pdfTranslationMode'] = this.pdfMode
    values['pdfTranslationDisplay'] = this.pdfDisplay
    values['pdfTranslationDelay'] = this.delay
    values['pdfTranslationMinLength'] = this.minLength
    values['pdfTranslationWords'] = this.words
    return values
  }

  private requestClose(back: boolean, leave?: () => void): void {
    if (!this.attached || this.saving) return
    if (back && !this.wide() && this.page !== 'prefs') {
      this.openPage(this.page === 'service' ? 'services' : 'prefs')
      return
    }
    const done = (): void => {
      if (!this.attached || this.saving) return
      if (leave) leave()
      else if (this.onRequestClose) this.onRequestClose()
      else this.controller?.close()
    }
    if (Object.keys(this.secretDirtyIds).length === 0 && JSON.stringify(this.draft()) === this.loadedDraft) {
      done()
      return
    }
    this.getUIContext().showAlertDialog({
      title: this.t('放弃未保存的翻译设置？', 'Discard unsaved translation settings?'),
      message: this.t('更改还没有保存。', 'Your changes have not been saved.'),
      primaryButton: { value: this.t('继续编辑', 'Keep editing'), action: () => {} },
      secondaryButton: { value: this.t('放弃修改', 'Discard'), action: done }
    })
  }

  private async save(): Promise<void> {
    if (this.saving) return
    this.saving = true
    this.invalidateProbe()
    const changes: Record<string, string> = {}
    for (const id of Object.keys(this.secretDirtyIds)) {
      changes[id] = this.secretBufs[id] ?? ''
    }
    const settings = this.draft()
    // saveDraft adds its own persistence fields to the preferences object.
    // Keep only the editable fields as the baseline for the next leave check.
    const snapshot = JSON.stringify(settings)
    try {
      if (Object.keys(changes).length && !TranslateSecretStore.isLoaded()) {
        const ctx = this.getUIContext().getHostContext()
        if (ctx) await TranslateSecretStore.init(ctx)
      }
      await TranslateSecretStore.saveDraft(changes, settings)
      TranslateManager.clearCache()
      AppStorage.setOrCreate<boolean>('translateEnabled', this.featureEnabled)
      AppStorage.setOrCreate<number>('translationRevision', Date.now())
    } catch (_error) {
      if (this.attached) {
        this.saving = false
        this.showToast(this.t('保存失败，请检查存储后重试。修改已保留。', 'Save failed. Check storage and retry. Edits retained.'))
      }
      return
    }
    if (this.attached) {
      // A wide settings window can stay on this page after a successful save.
      this.loadedDraft = snapshot
      this.secretDirtyIds = {}
      this.saving = false
      this.showToast(this.resByName('translate_config_saved'))
      if (JSON.stringify(this.draft()) === snapshot) this.requestClose(false)
    }
  }

  private wide(): boolean {
    return this.availableWidth >= (this.fold?.expanded ? 664 : 712)
  }

  private invalidateProbe(): void {
    this.probeSequence++
    this.testing = false
    this.testOutput = ''
    this.testError = ''
    this.elapsed = 0
  }

  private openPage(page: string, id: string = ''): void {
    if (this.saving) return
    this.invalidateProbe()
    if (id) {
      this.configTargetId = id
      this.ensureSecretBufLoaded(id)
    }
    this.page = page
    this.scroller.scrollEdge(Edge.Top)
  }

  private async testService(): Promise<void> {
    if (this.testing || this.saving) return
    if (this.page !== 'service') this.openPage('service', this.currentServiceId)
    this.invalidateProbe()
    const request = this.probeSequence
    const service = this.configTargetId
    this.testing = true
    const started = Date.now()
    try {
      if (!TranslateSecretStore.isLoaded()) {
        const ctx = this.getUIContext().getHostContext()
        if (ctx) await TranslateSecretStore.init(ctx)
        if (request !== this.probeSequence) return
        this.ensureSecretBufLoaded(service)
      }
      const def = this.configTargetDef()
      if (!def) throw new Error('No service')
      const status = this.badgeStatusFor(def)
      if (status.startsWith('warn_')) {
        this.testError = this.badgeText(status)
        return
      }
      const result = await TranslateManager.translate('Context helps resolve ambiguity.', {
        service: service, sourceLang: 'en-US', targetLang: 'zh-CN', probe: true,
        secretOverride: this.secretBufs[service] ?? '', endpointOverride: this.endpointBufOf(service).trim(),
        emailOverride: this.mymemoryEmailBuf.trim(),
        isCurrent: (): boolean => this.attached && request === this.probeSequence
      })
      if (request !== this.probeSequence) return
      if (result.trim().length === 0) {
        this.testError = this.t('服务未返回译文', 'No translation returned')
      } else {
        this.testOutput = result
      }
    } catch (err) {
      if (request !== this.probeSequence) return
      // Service exceptions can include URLs or credentials. Only show a safe category.
      const detail = (err as Error).message ?? ''
      this.testError = /401|403|auth|密钥/i.test(detail) ? this.t('请检查密钥和访问权限', 'Check key and permissions') :
        /timeout|timed out|超时/i.test(detail) ? this.t('连接超时', 'Connection timed out') :
          this.t('请求失败，请检查网络和服务配置', 'Request failed. Check network and service settings.')
    } finally {
      if (request === this.probeSequence) {
        this.elapsed = Math.max(0, Date.now() - started)
        this.testing = false
      }
    }
  }

  private serviceTitle(id: string): string {
    const def = TranslateServiceRegistry.getServiceById(id)
    return def ? this.serviceName(def) : id
  }

  private role(id: string): number {
    if (id === this.currentServiceId) return 0
    const idx = this.candidates.indexOf(id)
    return idx < 0 ? 3 : idx + 1
  }

  private roleName(role: number): string {
    return [this.t('默认服务', 'Default'), this.t('第一备用', 'Fallback 1'),
      this.t('第二备用', 'Fallback 2'), this.t('未启用', 'Inactive')][role]
  }

  private setRole(id: string, role: number): void {
    if (!TranslateServiceRegistry.hasService(id) || this.role(id) === role || role < 0 || role > 3) return
    const old = this.candidates.indexOf(id)
    const next = this.candidates.slice()
    if (role === 0) {
      if (old >= 0) next[old] = this.currentServiceId
      this.currentServiceId = id
    } else {
      if (id === this.currentServiceId) return
      if (old >= 0) next.splice(old, 1)
      if (role !== 3) {
        if (next.length >= 2) {
          this.showToast(this.resByName('translate_config_candidates_hint'))
          return
        }
        next.splice(role - 1, 0, id)
      }
    }
    this.candidates = next
  }

  private roleChoices(): number[] {
    if (this.role(this.configTargetId) === 3 && this.candidates.length >= 2) return [0, 3]
    return this.candidates.some((id: string) => id !== this.configTargetId) ? [0, 1, 2, 3] : [0, 1, 3]
  }

  private fallbackNames(): string {
    return this.candidates.length ? this.candidates.map((id: string) => this.serviceTitle(id)).join(' → ') :
      this.t('未选择', 'None')
  }

  private languages(source: boolean): TranslateLangOption[] {
    return source ? TRANSLATE_LANGUAGES : TRANSLATE_LANGUAGES.slice(1)
  }

  private modes(): string[] {
    return ['manual', 'auto', 'off']
  }

  private modeTitle(mode: string): string {
    return mode === 'manual' ? this.t('手动翻译', 'Manual') :
      (mode === 'auto' ? this.t('自动翻译', 'Auto') : this.t('关闭', 'Off'))
  }

  private displayTitle(value: string): string {
    if (value === 'side') return this.t('固定侧栏', 'Side pane')
    if (value === 'bottom') return this.t('底部面板', 'Bottom sheet')
    if (value === 'float') return this.t('临时浮窗', 'Floating')
    return this.t('自动适配', 'Adaptive')
  }


  private railActive(page: string, id: string): boolean {
    if (page === 'services' && this.page === 'service') return this.role(this.configTargetId) === 3
    return this.page === page && (!id || this.configTargetId === id)
  }

  @Builder
  private ServiceIcon(id: string) {
    Text(id === 'google' ? 'G' : id === 'llm' ? 'AI' : this.serviceTitle(id).slice(0, 1).toUpperCase())
      .fontColor(this.brandPrimary).fontSize(this.ui.body).fontWeight(FontWeight.Bold)
      .textAlign(TextAlign.Center).width(32).height(32).borderRadius(9).backgroundColor(this.inputBackground)
  }

  @Builder
  private RailItem(page: string, id: string) {
    Row({ space: 6 }) {
      if (id.length) {
        this.ServiceIcon(id)
      } else {
        SymbolGlyph(page === 'prefs' ? $r('sys.symbol.gearshape') : $r('sys.symbol.translate'))
          .fontSize(18).fontColor([this.railActive(page, id) ? this.brandPrimary : this.fontSecondary])
      }
      Column({ space: 2 }) {
        Text(id ? this.serviceTitle(id) :
          (page === 'prefs' ? this.t('翻译偏好', 'Preferences') : this.t('服务管理', 'Services')))
          .fontSize(this.ui.secondary).fontWeight(FontWeight.Medium)
          .fontColor(this.railActive(page, id) ? this.brandPrimary : this.fontPrimary)
          .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
        if (id.length) {
          Text(this.roleName(this.role(id))).fontSize(this.ui.caption).fontColor(this.fontSecondary)
            .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
        }
      }.alignItems(HorizontalAlign.Start).layoutWeight(1)
    }.layoutWeight(id ? 1.15 : 1).constraintSize({ minHeight: this.ui.control })
    .padding({ top: 5, bottom: 5, right: 6, left: 6 }).borderRadius(10)
    .backgroundColor(this.railActive(page, id) ? this.selectedBg : Color.Transparent)
    .focusable(true).accessibilityGroup(true).accessibilitySelected(this.railActive(page, id))
    .onClick(() => this.openPage(page, id))
  }

  @Builder
  private Rail() {
    Row({ space: 4 }) {
      this.RailItem('prefs', '')
      this.RailItem('services', '')
      Divider().vertical(true).color(this.dividerColor).height(24)
      ForEach([this.currentServiceId].concat(this.candidates), (id: string) => {
        this.RailItem('service', id)
      }, (id: string, idx: number) => id + ':' + idx)
    }.width('100%').padding({ top: 4, bottom: 4, left: this.ui.gutter, right: this.ui.gutter })
    .backgroundColor(this.cardBackground)
  }

  @Builder
  private SectionTitle(title: string) {
    Text(title).width('100%').fontSize(this.ui.secondary).fontColor(this.fontSecondary)
      .margin({ top: 16, bottom: 7 })
  }

  @Builder
  private Language(source: boolean) {
    Select(this.languages(source).map((lang: TranslateLangOption): SelectOption =>
      ({ value: translateLangName(lang.code, this.preferZh) })))
      .menuAlign(this.ui.selectAlignment).avoidance(this.ui.selectAvoidance)
      .selected(this.languages(source).findIndex((lang: TranslateLangOption) =>
        lang.code === (source ? this.sourceLang : this.targetLang)))
      .value(translateLangName(source ? this.sourceLang : this.targetLang, this.preferZh))
      .font({ size: this.ui.secondary }).fontColor(this.fontPrimary).layoutWeight(1)
      .backgroundColor(this.inputBackground).borderRadius(9).constraintSize({ minHeight: this.ui.control })
      .accessibilityText(this.resByName(source ? 'translate_config_source_lang' : 'translate_config_target_lang'))
      .onSelect((index: number) => {
        const langs = this.languages(source)
        if (index < 0 || index >= langs.length) return
        if (source) this.sourceLang = langs[index].code
        else this.targetLang = langs[index].code
      })
  }

  @Builder
  private ServiceLink(main: boolean) {
    Row({ space: 8 }) {
      Text(main ? this.t('默认服务', 'Default') : this.t('备用服务', 'Fallbacks'))
        .fontSize(this.ui.secondary).fontColor(this.fontPrimary).constraintSize({ maxWidth: '40%' })
      Row({ space: 6 }) {
        if (main) {
          this.ServiceIcon(this.currentServiceId)
        }
        Text(main ? this.serviceTitle(this.currentServiceId) : this.fallbackNames())
          .fontSize(this.ui.secondary).fontColor(this.fontSecondary).flexShrink(1)
          .textAlign(TextAlign.End)
      }.layoutWeight(1).justifyContent(FlexAlign.End)
      SymbolGlyph($r('sys.symbol.chevron_right')).fontSize(14).fontColor([this.fontSecondary])
    }.width('100%').constraintSize({ minHeight: Math.max(46, this.ui.control) }).padding({ top: 5, bottom: 5 })
    .onClick(() => this.openPage('services'))
  }

  @Builder
  private ReadingOptions() {
    Column() {
      Row({ space: 3 }) {
        ForEach(this.modes(), (mode: string) => {
          Button(this.modeTitle(mode), { type: ButtonType.Normal }).layoutWeight(1)
            .fontSize(this.ui.secondary).height(this.ui.control).padding({ left: 2, right: 2 })
            .fontColor(this.pdfMode === mode ? this.brandPrimary : this.fontSecondary)
            .backgroundColor(this.pdfMode === mode ? this.cardBackground : Color.Transparent)
            .borderRadius(8).accessibilitySelected(this.pdfMode === mode)
            .onClick(() => { this.pdfMode = mode })
        }, (mode: string) => mode)
      }.width('100%').padding(3).borderRadius(10).backgroundColor(this.inputBackground)
      if (this.pdfMode === 'auto') {
        Row() {
          Text(this.t('松开后延迟', 'Delay after release')).layoutWeight(1)
            .fontSize(this.ui.secondary).fontColor(this.fontPrimary)
          Select([500, 800, 1200].map((v: number): SelectOption => ({ value: v + ' ms' })))
            .menuAlign(this.ui.selectAlignment).avoidance(this.ui.selectAvoidance)
            .value(this.delay + ' ms').selected([500, 800, 1200].indexOf(this.delay))
            .font({ size: this.ui.secondary }).fontColor(this.fontPrimary).backgroundColor(this.inputBackground)
            .onSelect((idx: number) => { if (idx >= 0 && idx < 3) this.delay = [500, 800, 1200][idx] })
        }.width('100%').constraintSize({ minHeight: 48 })
        Row() {
          Text(this.t('最少字符数', 'Minimum characters')).layoutWeight(1)
            .fontSize(this.ui.secondary).fontColor(this.fontPrimary)
          Select([1, 4, 8, 16].map((v: number): SelectOption => ({ value: v.toString() })))
            .menuAlign(this.ui.selectAlignment).avoidance(this.ui.selectAvoidance)
            .value(this.minLength.toString()).selected([1, 4, 8, 16].indexOf(this.minLength))
            .font({ size: this.ui.secondary }).fontColor(this.fontPrimary).backgroundColor(this.inputBackground)
            .onSelect((idx: number) => { if (idx >= 0 && idx < 4) this.minLength = [1, 4, 8, 16][idx] })
        }.width('100%').constraintSize({ minHeight: 48 })
        Row() {
          Text(this.t('单词不受字符数限制', 'Ignore minimum for single words')).layoutWeight(1)
            .fontSize(this.ui.secondary).fontColor(this.fontPrimary)
          Toggle({ type: ToggleType.Switch, isOn: this.words }).selectedColor(this.brandPrimary)
            .onChange((value: boolean) => { this.words = value })
        }.width('100%').constraintSize({ minHeight: 48 })
      }
      if (this.pdfMode !== 'off') {
        Row() {
          Text(this.t('译文显示', 'Translation view')).fontSize(this.ui.secondary)
            .fontColor(this.fontPrimary).layoutWeight(1)
          Select(['auto', 'float', 'side', 'bottom'].map((v: string): SelectOption =>
            ({ value: this.displayTitle(v) })))
            .menuAlign(this.ui.selectAlignment).avoidance(this.ui.selectAvoidance)
            .selected(['auto', 'float', 'side', 'bottom'].indexOf(this.pdfDisplay))
            .value(this.displayTitle(this.pdfDisplay)).constraintSize({ maxWidth: '65%', minHeight: this.ui.control })
            .font({ size: this.ui.secondary }).fontColor(this.fontPrimary).backgroundColor(this.inputBackground)
            .onSelect((idx: number) => {
              if (idx >= 0 && idx < 4) this.pdfDisplay = ['auto', 'float', 'side', 'bottom'][idx]
            })
        }.width('100%').constraintSize({ minHeight: 48 }).margin({ top: 5 })
      }
    }.width('100%').padding(12).backgroundColor(this.cardBackground).borderRadius(13)
    Text(this.pdfMode === 'auto' ?
      this.t('选文将发送给翻译服务。复制或批注时暂停自动翻译。', 'Selected text is sent to translation services. Copying or annotating pauses auto-translation.') :
      (this.pdfMode === 'off' ? this.t('仅关闭 PDF 翻译。', 'Only PDF translation is disabled.') :
        this.t('选中文字后，点击「翻译」查看译文。', 'Select text and choose Translate.')))
      .fontSize(this.ui.caption).fontColor(this.fontSecondary).margin({ top: 8 })
  }

  @Builder
  private PreferencesPage() {
    Row({ space: 10 }) {
      SymbolGlyph($r('sys.symbol.translate')).fontSize(21).fontColor([this.brandPrimary])
      Column({ space: 3 }) {
        Text(this.resByName('translate_config_enable_label')).fontSize(this.ui.body)
          .fontWeight(FontWeight.Medium).fontColor(this.fontPrimary)
        Text(this.t('用于 PDF、文献详情和网页', 'PDFs, article details and web pages'))
          .fontSize(this.ui.caption).fontColor(this.fontSecondary)
      }.alignItems(HorizontalAlign.Start).layoutWeight(1)
      Toggle({ type: ToggleType.Switch, isOn: this.featureEnabled }).selectedColor(this.brandPrimary)
        .onChange((value: boolean) => { this.featureEnabled = value })
    }.width('100%').padding(12).backgroundColor(this.cardBackground).borderRadius(13)
    this.SectionTitle(this.t('语言与服务', 'Languages & services'))
    Column() {
      Row({ space: 6 }) {
        this.Language(true)
        Text('→').fontColor(this.fontSecondary)
        this.Language(false)
      }.width('100%').margin({ top: 8, bottom: 8 })
      Divider().color(this.dividerColor)
      this.ServiceLink(true)
      Divider().color(this.dividerColor)
      this.ServiceLink(false)
    }.width('100%').padding({ left: 12, right: 12, bottom: 3 }).backgroundColor(this.cardBackground).borderRadius(13)
    this.SectionTitle(this.t('PDF 阅读', 'PDF reader'))
    this.ReadingOptions()
  }


  @Builder
  private ServiceRow(svc: TranslateServiceDef) {
    Row({ space: 9 }) {
      this.ServiceIcon(svc.id)
      Column({ space: 3 }) {
        Text(this.serviceName(svc)).fontSize(this.ui.secondary).fontColor(this.fontPrimary)
        if (this.role(svc.id) !== 3) {
          Text(this.roleName(this.role(svc.id))).fontSize(this.ui.caption).fontColor(this.brandPrimary)
        }
      }.alignItems(HorizontalAlign.Start).layoutWeight(1)
      Text(this.badgeText(this.badgeStatusFor(svc))).fontSize(this.ui.caption)
        .fontColor(this.badgeColor(this.badgeStatusFor(svc))).constraintSize({ maxWidth: '33%' })
      SymbolGlyph($r('sys.symbol.chevron_right')).fontSize(14).fontColor([this.fontSecondary])
    }.width('100%').constraintSize({ minHeight: 48 }).padding({ top: 7, bottom: 7 })
    .onClick(() => this.openPage('service', svc.id))
  }

  @Builder
  private ServicesPage() {
    Text(this.t('使用中的服务', 'Active services')).fontSize(this.ui.body)
      .fontWeight(FontWeight.Medium).fontColor(this.fontPrimary).margin({ bottom: 8 })
    Column() {
      ForEach([this.currentServiceId].concat(this.candidates), (id: string) => {
        if (TranslateServiceRegistry.hasService(id)) {
          this.ServiceRow(TranslateServiceRegistry.getServiceById(id) as TranslateServiceDef)
        }
      }, (id: string, idx: number) => id + ':' + idx)
    }.width('100%').padding({ left: 12, right: 12 }).backgroundColor(this.cardBackground).borderRadius(13)
    this.HintText(this.resByName('translate_config_candidates_hint'))
    this.SectionTitle(this.t('其他服务', 'Other services'))
    Column() {
      ForEach(TRANSLATE_SERVICE_GROUPS, (group: TranslateServiceGroupSpec) => {
        Row({ space: 8 }) {
          Text(this.resByName(group.labelKey)).layoutWeight(1).fontColor(this.fontPrimary)
            .fontSize(this.ui.secondary).fontWeight(FontWeight.Medium)
          SymbolGlyph(this.candidateGroupCollapsed[group.category] ?
            $r('sys.symbol.chevron_down') : $r('sys.symbol.chevron_up')).fontSize(16).fontColor([this.fontSecondary])
        }.width('100%').constraintSize({ minHeight: 46 }).onClick(() => this.toggleCandidateGroup(group.category))
        if (!this.candidateGroupCollapsed[group.category]) {
          ForEach(this.servicesOfCategory(group.category), (svc: TranslateServiceDef) => {
            if (this.role(svc.id) === 3) {
              this.ServiceRow(svc)
            }
          }, (svc: TranslateServiceDef) => svc.id)
        }
        Divider().color(this.dividerColor)
      }, (group: TranslateServiceGroupSpec) => group.category)
    }.width('100%').padding({ left: 12, right: 12 }).backgroundColor(this.cardBackground).borderRadius(13)
  }

  @Builder
  private FieldLabel(text: string) {
    Text(text)
      .fontSize(this.ui.secondary)
      .fontWeight(FontWeight.Medium)
      .fontColor(this.fontPrimary)
      .width('100%')
      .margin({ bottom: 6 })
  }

  @Builder
  private HintText(text: string) {
    Text(text)
      .fontSize(this.ui.caption)
      .fontColor(this.fontTertiary)
      .width('100%')
      .margin({ top: 5 })
  }

  /** Labelled text field with optional hint line under the input. */
  @Builder
  private TextInputField(label: string, text: string, placeholder: string, hint: string,
    onChange: (v: string) => void) {
    Column() {
      this.FieldLabel(label)
      TextInput({ text: text, placeholder: placeholder })
        .fontSize(this.ui.caption)
        .height(this.ui.control)
        .padding({ left: 11, right: 11 })
        .backgroundColor(this.inputBackground)
        .borderRadius(6)
        .border({ width: 1, color: this.dividerColor })
        .onChange((v: string) => {
          this.invalidateProbe()
          onChange(v)
        })
      if (hint.length > 0) {
        this.HintText(hint)
      }
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
    .margin({ top: 12 })
  }

  @Builder
  private LlmStatusBlock() {
    Column() {
      Row({ space: 6 }) {
        Text(this.llmReady ? '✓' : '✕')
          .fontSize(this.ui.secondary)
          .fontWeight(FontWeight.Bold)
          .fontColor(this.llmReady ? COLOR_OK : COLOR_DANGER)
        Text(this.llmReady
          ? this.resByName('translate_service_llm_reuse_hint')
          : this.resByName('translate_error_llm_not_configured'))
          .fontSize(this.ui.caption)
          .fontColor(this.llmReady ? this.fontSecondary : COLOR_DANGER)
          .layoutWeight(1)
      }
      .width('100%')
      .alignItems(VerticalAlign.Top)
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
    .margin({ top: 12 })
  }


  @Builder
  private ServiceDynamicArea(id: string) {
    Column() {
      if (this.hasSecretField()) {
        Column() {
          this.FieldLabel(this.resByName('translate_config_secret') + (this.secretRequired() ? ' *' : ''))
          TextInput({ text: this.secretText, placeholder: this.secretPlaceholderText() })
            .type(InputType.Password).showPasswordIcon(true).fontSize(this.ui.secondary)
            .height(this.ui.control).borderRadius(9).backgroundColor(this.inputBackground)
            .onChange((v: string) => {
              if (this.configTargetId !== id || this.saving) return
              this.invalidateProbe()
              this.secretText = v
              this.secretBufs[id] = v
              this.secretDirtyIds[id] = true
              this.badgeRevision++
            })
          if (this.formatHint()) {
            this.HintText(this.formatHint())
          }
        }.width('100%').margin({ top: 10 })
      }
      if (this.configTargetId === 'deeplx') {
        this.TextInputField(this.endpointLabel(), this.deeplxBuf,
          'https://www2.deepl.com/jsonrpc', '',
          (v: string): void => {
            this.deeplxBuf = v
          })
      } else if (this.configTargetId === 'deeplcustom') {
        this.TextInputField(this.endpointLabel(), this.deeplcustomBuf,
          'https://example.com/v2/translate',
          this.resByName('translate_config_endpoint_required_hint'),
          (v: string): void => {
            this.deeplcustomBuf = v
          })
      } else if (this.configTargetId === 'libretranslate') {
        this.TextInputField(this.endpointLabel(), this.libretranslateBuf,
          'http://localhost:5000', '',
          (v: string): void => {
            this.libretranslateBuf = v
          })
      } else if (this.configTargetId === 'mtranserver') {
        this.TextInputField(this.endpointLabel(), this.mtranserverBuf,
          'http://localhost:8989/translate', '',
          (v: string): void => {
            this.mtranserverBuf = v
          })
      } else if (this.configTargetId === 'mymemory') {
        this.TextInputField(this.resByName('translate_config_mymemory_email'), this.mymemoryEmailBuf,
          'name@example.com', '',
          (v: string): void => {
            this.mymemoryEmailBuf = v
          })
      } else if (this.configTargetId === 'llm') {
        this.LlmStatusBlock()
      }
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }

  @Builder
  private TestPanel() {
    Row() {
      Text(this.t('测试翻译', 'Test translation')).fontSize(this.ui.secondary)
        .fontColor(this.fontSecondary).layoutWeight(1)
      Button(this.testing ? this.t('测试中…', 'Testing…') :
        (this.testOutput || this.testError ? this.t('重新测试', 'Test again') : this.t('开始测试', 'Run test')))
        .fontSize(this.ui.secondary).fontColor(this.brandPrimary).backgroundColor(Color.Transparent)
        .height(this.ui.control).enabled(!this.testing).onClick(() => { this.testService() })
    }.width('100%').margin({ top: 8 })
    Column({ space: 8 }) {
      Text(this.t('英语 → 简体中文', 'English → Chinese (Simplified)'))
        .fontColor(this.fontSecondary).fontSize(this.ui.caption)
      Text('Context helps resolve ambiguity.').fontSize(this.ui.secondary).fontColor(this.fontPrimary)
      if (this.testOutput || this.testError) {
        Divider().color(this.dividerColor)
        if (this.testOutput) {
          Text(this.testOutput).fontSize(this.ui.body).fontColor(this.fontPrimary)
        }
        Row({ space: 8 }) {
          Text(this.testOutput ? this.t('测试成功', 'Success') : this.testError)
            .layoutWeight(1).fontSize(this.ui.secondary).fontColor(this.testOutput ? COLOR_OK : COLOR_DANGER)
          Text(this.elapsed + ' ms').fontSize(this.ui.caption).fontColor(this.fontSecondary)
        }.width('100%')
      }
    }.width('100%').alignItems(HorizontalAlign.Start).padding(13)
    .borderRadius(13).backgroundColor(this.cardBackground)
  }

  @Builder
  private ServicePage() {
    Row({ space: 10 }) {
      this.ServiceIcon(this.configTargetId)
      Text(this.configTargetName()).fontSize(this.ui.title).fontColor(this.fontPrimary)
        .layoutWeight(1).fontWeight(FontWeight.Medium)
      Button(this.t('切换服务', 'Change')).height(this.ui.control).fontSize(this.ui.secondary)
        .fontColor(this.brandPrimary).backgroundColor(Color.Transparent).onClick(() => this.openPage('services'))
    }.width('100%').margin({ bottom: 10 })
    Column() {
      Row() {
        Text(this.t('使用顺序', 'Priority')).layoutWeight(1).fontSize(this.ui.secondary).fontColor(this.fontPrimary)
        if (this.configTargetId === this.currentServiceId) {
          Text(this.roleName(0)).fontSize(this.ui.secondary).fontColor(this.brandPrimary)
        } else {
          Select(this.roleChoices().map((role: number): SelectOption => ({ value: this.roleName(role) })))
            .menuAlign(this.ui.selectAlignment).avoidance(this.ui.selectAvoidance)
            .selected(this.roleChoices().indexOf(this.role(this.configTargetId)))
            .value(this.roleName(this.role(this.configTargetId)))
            .font({ size: this.ui.secondary }).fontColor(this.fontPrimary).backgroundColor(this.inputBackground)
            .constraintSize({ maxWidth: '64%', minHeight: this.ui.control })
            .onSelect((idx: number) => {
              const roles = this.roleChoices()
              if (idx >= 0 && idx < roles.length) this.setRole(this.configTargetId, roles[idx])
            })
        }
      }.width('100%').constraintSize({ minHeight: this.ui.control })
      if (this.role(this.configTargetId) === 3 && this.candidates.length >= 2) {
        this.HintText(this.t('备用服务已满，先将一项改为未启用。', 'Both fallback slots are full. Disable one to add another.'))
      }
      if (this.configTargetId === 'deeplfree' || this.configTargetId === 'deeplpro') {
        Row() {
          Text(this.t('接口版本', 'API version')).layoutWeight(1).fontSize(this.ui.secondary).fontColor(this.fontPrimary)
          Select([{ value: 'DeepL API Free' }, { value: 'DeepL API Pro' }])
            .menuAlign(this.ui.selectAlignment).avoidance(this.ui.selectAvoidance)
            .selected(this.configTargetId === 'deeplfree' ? 0 : 1)
            .value(this.configTargetId === 'deeplfree' ? 'DeepL API Free' : 'DeepL API Pro')
            .font({ size: this.ui.secondary }).fontColor(this.fontPrimary).backgroundColor(this.inputBackground)
            .constraintSize({ maxWidth: '70%', minHeight: this.ui.control })
            .onSelect((idx: number) => {
              if (idx === 0 || idx === 1) this.openPage('service', idx === 0 ? 'deeplfree' : 'deeplpro')
            })
        }.width('100%').margin({ top: 8 })
        this.HintText(this.t('Free 和 Pro 分别配置密钥与使用顺序。', 'Free and Pro have separate keys and priorities.'))
      }
      ForEach([this.configTargetId], (id: string) => {
        this.ServiceDynamicArea(id)
      }, (id: string) => id)
    }.width('100%').backgroundColor(this.cardBackground).padding(13).borderRadius(13)
    this.TestPanel()
  }


  @Builder
  private SaveBar() {
    Row({ space: 10 }) {
      if (this.wide()) {
        Text(this.page === 'service' ? this.t('测试仅使用当前服务', 'Tests use this service only') :
          this.t('保存后应用更改', 'Changes apply on save'))
          .fontColor(this.fontSecondary).fontSize(this.ui.caption).layoutWeight(1)
      }
      Button(this.page === 'service' ? this.t('全部服务', 'All services') : this.t('测试翻译', 'Test'),
        { type: ButtonType.Normal })
        .fontColor(this.fontPrimary).fontSize(this.ui.secondary).backgroundColor(this.componentBackground)
        .width(this.wide() ? 128 : '46%').height(this.ui.control).borderRadius(10)
        .labelStyle({ maxLines: 2, minFontSize: 12, maxFontSize: this.ui.secondary })
        .onClick(() => {
          if (this.page === 'service') this.openPage('services')
          else this.testService()
        })
      Button(this.saving ? this.t('保存中…', 'Saving…') : this.t('保存设置', 'Save'),
        { type: ButtonType.Normal }).fontSize(this.ui.secondary).fontColor(Color.White)
        .backgroundColor(this.brandPrimary).width(this.wide() ? 128 : '49%')
        .labelStyle({ maxLines: 2, minFontSize: 12, maxFontSize: this.ui.secondary })
        .height(this.ui.control).borderRadius(10).onClick(() => { this.save() })
    }.width('100%')
    .padding({ left: 14, right: 14, top: this.availableHeight < 280 ? 4 : 10, bottom: this.availableHeight < 280 ? 4 : 10 })
    .justifyContent(FlexAlign.Center)
  }

  build() {
    Column() {
      if (this.wide()) {
        this.Rail()
      } else if (!this.parentBack && this.page !== 'prefs') {
        Button(this.page === 'service' ? this.t('‹  全部服务', '‹  All services') : this.t('‹  翻译偏好', '‹  Preferences'),
          { type: ButtonType.Normal }).fontSize(this.ui.secondary).fontColor(this.brandPrimary)
          .backgroundColor(Color.Transparent).height(this.ui.control)
          .accessibilityText(this.t('返回', 'Back')).onClick(() => this.requestClose(true))
      }
      Scroll(this.scroller) {
        Column() {
          if (this.page === 'prefs') {
            this.PreferencesPage()
          } else if (this.page === 'services') {
            this.ServicesPage()
          } else {
            this.ServicePage()
          }
        }.alignItems(HorizontalAlign.Start).width('100%').padding(this.ui.gutter)
      }.align(Alignment.Top).layoutWeight(1).width('100%').backgroundColor(this.pageBackground)
      .scrollBar(BarState.Auto).edgeEffect(EdgeEffect.None)
      Divider().color(this.dividerColor)
      this.SaveBar()
    }.width('100%').height('100%').alignItems(HorizontalAlign.Start)
    .backgroundColor(this.cardBackground).enabled(!this.saving)
    .onAreaChange((_old: Area, area: Area) => {
      this.availableWidth = Number(area.width)
      this.availableHeight = Number(area.height)
    })
    .onAppear(() => this.ensureSecretStore())
  }
}
