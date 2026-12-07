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
 * Translation settings dialog: default service (grouped free/keyed/signed/llm),
 * source/target languages, up to 2 fallback services, and the dynamic
 * per-service area (API key, self-hosted endpoints, MyMemory email, LLM status).
 */
@CustomDialog
export struct TranslateConfigDialog {
  @State currentServiceId: string = 'google'
  @State serviceOpen: boolean = false
  @State sourceLang: string = 'auto'
  @State sourceOpen: boolean = false
  @State targetLang: string = 'zh-CN'
  @State targetOpen: boolean = false
  @State candidates: Array<string> = []
  // Change 7: independent config-area target service. Follows the default
  // service unconditionally on selectService(); the config-area dropdown
  // (selectConfigTarget) never touches currentServiceId/candidates.
  @State configTargetId: string = 'google'
  @State configTargetOpen: boolean = false
  // Candidate list: per-category collapse state (free expanded by default,
  // keyed/signed/llm collapsed) + badge re-render revision counter.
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
  // US5 toggle: mirrors AppStorage('translateEnabled'); flipping the switch
  // persists immediately (no save button needed) and gates every translate
  // entry (PDF auto-translate, detail-page buttons) via @StorageLink.
  @StorageLink('translateEnabled') translateEnabled: boolean = false
  services: Array<TranslateServiceDef> = []
  preferZh: boolean = true
  resContext: Context | null = null

  @StorageLink('themeBrandPrimary') brandPrimary: string = ''
  @StorageLink('themeFontPrimary') fontPrimary: string = ''
  @StorageLink('themeFontSecondary') fontSecondary: string = ''
  @StorageLink('themeFontTertiary') fontTertiary: string = ''
  @StorageLink('themeCardBackground') cardBackground: string = ''
  @StorageLink('themePageBackground') pageBackground: string = ''
  @StorageLink('themeComponentBackground') componentBackground: string = ''
  @StorageLink('themeInputBackground') inputBackground: string = ''
  @StorageLink('themeDividerColor') dividerColor: string = ''

  controller: CustomDialogController = new CustomDialogController({
    builder: TranslateConfigDialog()
  })

  aboutToAppear(): void {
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

  private currentDef(): TranslateServiceDef | null {
    return TranslateServiceRegistry.getServiceById(this.currentServiceId)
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
      return
    }
    if (!TranslateSecretStore.isLoaded()) {
      return
    }
    this.secretBufs[serviceId] = TranslateSecretStore.getSecret(serviceId)
  }

  private serviceName(def: TranslateServiceDef): string {
    const name: string = this.resByName(def.nameKey)
    return name.length > 0 ? name : def.id
  }

  private currentServiceName(): string {
    const def: TranslateServiceDef | null = this.currentDef()
    return def === null ? this.currentServiceId : this.serviceName(def)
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

  private isCandidate(id: string): boolean {
    return this.candidates.indexOf(id) >= 0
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

  private toggleServiceOpen(): void {
    this.serviceOpen = !this.serviceOpen
    if (this.serviceOpen) {
      this.sourceOpen = false
      this.targetOpen = false
      this.configTargetOpen = false
    }
  }

  private toggleSourceOpen(): void {
    this.sourceOpen = !this.sourceOpen
    if (this.sourceOpen) {
      this.serviceOpen = false
      this.targetOpen = false
      this.configTargetOpen = false
    }
  }

  private toggleTargetOpen(): void {
    this.targetOpen = !this.targetOpen
    if (this.targetOpen) {
      this.serviceOpen = false
      this.sourceOpen = false
      this.configTargetOpen = false
    }
  }

  /** Change 7: config-area service dropdown, mutually exclusive with the rest. */
  private toggleConfigTargetOpen(): void {
    this.configTargetOpen = !this.configTargetOpen
    if (this.configTargetOpen) {
      this.serviceOpen = false
      this.sourceOpen = false
      this.targetOpen = false
    }
  }

  private selectService(id: string): void {
    this.serviceOpen = false
    // Change 7: the config area follows the default service unconditionally
    // (even when re-picking the same service after a manual config switch).
    // Secret edit buffers are NOT reset here — unsaved edits survive the
    // switch (per-service session buffers replace the old single buffer).
    this.configTargetId = id
    this.ensureSecretBufLoaded(id)
    if (this.currentServiceId === id) {
      return
    }
    this.currentServiceId = id
    const idx: number = this.candidates.indexOf(id)
    if (idx >= 0) {
      this.candidates.splice(idx, 1)
    }
    if (id === 'llm') {
      this.llmReady = LlmService.isConfigured()
    }
  }

  /**
   * Change 7: pick the config-area target. One-way decoupling — never touches
   * the default service or the candidate list.
   */
  private selectConfigTarget(id: string): void {
    this.configTargetOpen = false
    this.configTargetId = id
    this.ensureSecretBufLoaded(id)
    if (id === 'llm') {
      this.llmReady = LlmService.isConfigured()
    }
  }

  private selectSourceLang(code: string): void {
    this.sourceLang = code
    this.sourceOpen = false
  }

  private selectTargetLang(code: string): void {
    this.targetLang = code
    this.targetOpen = false
  }

  private toggleCandidate(id: string): void {
    const idx: number = this.candidates.indexOf(id)
    if (idx >= 0) {
      this.candidates.splice(idx, 1)
      return
    }
    if (this.candidates.length >= 2) {
      this.showToast(this.resByName('translate_config_candidates_hint'))
      return
    }
    this.candidates.push(id)
  }

  // ---------- candidate grouping & status badges (change 7) ----------

  private toggleCandidateGroup(category: string): void {
    const collapsed: boolean = this.candidateGroupCollapsed[category]
    this.candidateGroupCollapsed[category] = !collapsed
  }

  /** Candidate rows of one category (default service stays excluded). */
  private candidatesOfCategory(category: string): Array<TranslateServiceDef> {
    const result: Array<TranslateServiceDef> = []
    for (const svc of this.servicesOfCategory(category)) {
      if (svc.id !== this.currentServiceId) {
        result.push(svc)
      }
    }
    return result
  }

  /** Visible row count of one candidate group (for the group header). */
  private candidateCountOfCategory(category: string): number {
    return this.candidatesOfCategory(category).length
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

  /** US5: switch flip -> write back to AppStorage (via @StorageLink) + persist. */
  private onTranslateToggleChanged(isOn: boolean): void {
    this.translateEnabled = isOn
    PreferencesUtil.setTranslateEnabled(isOn)
  }

  private save(): void {
    PreferencesUtil.setTranslateService(this.currentServiceId)
    PreferencesUtil.setTranslateSourceLang(this.sourceLang)
    PreferencesUtil.setTranslateTargetLang(this.targetLang)
    PreferencesUtil.setTranslateFallbackServices(JSON.stringify(this.candidates))
    PreferencesUtil.setDeeplxEndpoint(this.deeplxBuf)
    PreferencesUtil.setDeeplcustomEndpoint(this.deeplcustomBuf)
    PreferencesUtil.setLibretranslateEndpoint(this.libretranslateBuf)
    PreferencesUtil.setMtranserverEndpoint(this.mtranserverBuf)
    PreferencesUtil.setMymemoryEmail(this.mymemoryEmailBuf)
    // Change 7: persist secrets for every service the user actually edited
    // (per-service dirty set) — replaces the single-service write. Services
    // the user never touched are skipped, which keeps a not-yet-loaded store
    // from being overwritten with empty buffers.
    const secretWrites: Array<Promise<void>> = []
    for (const svc of this.services) {
      if (this.secretDirtyIds[svc.id] === true) {
        secretWrites.push(TranslateSecretStore.setSecret(svc.id, this.secretBufs[svc.id] ?? ''))
      }
    }
    Promise.all<void>(secretWrites).then((): void => {
      // Secrets persisted — re-evaluate the candidate badges before closing.
      this.badgeRevision++
      this.showToast(this.resByName('translate_config_saved'))
      this.controller.close()
    }).catch((): void => {
      this.showToast(this.resByName('translate_config_saved'))
      this.controller.close()
    })
  }

  // ---------- shared visual builders ----------

  /** US5 feature-toggle block pinned at the top of the dialog content. */
  @Builder
  private EnableToggleBlock() {
    Column() {
      Row() {
        Column() {
          Text(this.resByName('translate_config_enable_label'))
            .fontSize(13)
            .fontWeight(FontWeight.Medium)
            .fontColor(this.fontPrimary)
          Text(this.resByName('translate_config_enable_desc'))
            .fontSize(10)
            .fontColor(this.fontSecondary)
            .lineHeight(14)
            .margin({ top: 2 })
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)

        Toggle({ type: ToggleType.Switch, isOn: this.translateEnabled })
          .selectedColor(this.brandPrimary)
          .onChange((isOn: boolean) => {
            this.onTranslateToggleChanged(isOn)
          })
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      Divider()
        .color(this.dividerColor)
        .strokeWidth(1)
        .margin({ top: 12 })
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }

  @Builder
  private FieldLabel(text: string) {
    Text(text)
      .fontSize(13)
      .fontWeight(FontWeight.Medium)
      .fontColor(this.fontPrimary)
      .width('100%')
      .margin({ bottom: 6 })
  }

  @Builder
  private HintText(text: string) {
    Text(text)
      .fontSize(10)
      .fontColor(this.fontTertiary)
      .width('100%')
      .lineHeight(15)
      .margin({ top: 5 })
  }

  // NOTE: trigger rows read @State directly inside the @Builder body —
  // by-value @Builder params never refresh after first render, which left
  // the label/caret frozen after a selection.

  /** Bordered dropdown trigger row for the default service. */
  @Builder
  private ServiceTrigger() {
    Row() {
      Text(this.currentServiceName())
        .fontSize(12)
        .fontColor(this.fontPrimary)
        .layoutWeight(1)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
      Text(this.serviceOpen ? '▴' : '▾')
        .fontSize(10)
        .fontColor(this.fontTertiary)
        .margin({ left: 6 })
    }
    .width('100%')
    .height(36)
    .padding({ left: 11, right: 11 })
    .backgroundColor(this.inputBackground)
    .borderRadius(6)
    .border({ width: 1, color: this.dividerColor })
    .onClick(() => {
      this.toggleServiceOpen()
    })
  }

  /** Change 7: bordered dropdown trigger row for the config-area target. */
  @Builder
  private ConfigTargetTrigger() {
    Row() {
      Text(this.configTargetName())
        .fontSize(12)
        .fontColor(this.fontPrimary)
        .layoutWeight(1)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
      Text(this.configTargetOpen ? '▴' : '▾')
        .fontSize(10)
        .fontColor(this.fontTertiary)
        .margin({ left: 6 })
    }
    .width('100%')
    .height(36)
    .padding({ left: 11, right: 11 })
    .backgroundColor(this.inputBackground)
    .borderRadius(6)
    .border({ width: 1, color: this.dividerColor })
    .onClick(() => {
      this.toggleConfigTargetOpen()
    })
  }

  /** Bordered dropdown trigger row for the source language. */
  @Builder
  private SourceTrigger() {
    Row() {
      Text(translateLangName(this.sourceLang, this.preferZh))
        .fontSize(12)
        .fontColor(this.fontPrimary)
        .layoutWeight(1)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
      Text(this.sourceOpen ? '▴' : '▾')
        .fontSize(10)
        .fontColor(this.fontTertiary)
        .margin({ left: 6 })
    }
    .width('100%')
    .height(36)
    .padding({ left: 11, right: 11 })
    .backgroundColor(this.inputBackground)
    .borderRadius(6)
    .border({ width: 1, color: this.dividerColor })
    .onClick(() => {
      this.toggleSourceOpen()
    })
  }

  /** Bordered dropdown trigger row for the target language. */
  @Builder
  private TargetTrigger() {
    Row() {
      Text(translateLangName(this.targetLang, this.preferZh))
        .fontSize(12)
        .fontColor(this.fontPrimary)
        .layoutWeight(1)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
      Text(this.targetOpen ? '▴' : '▾')
        .fontSize(10)
        .fontColor(this.fontTertiary)
        .margin({ left: 6 })
    }
    .width('100%')
    .height(36)
    .padding({ left: 11, right: 11 })
    .backgroundColor(this.inputBackground)
    .borderRadius(6)
    .border({ width: 1, color: this.dividerColor })
    .onClick(() => {
      this.toggleTargetOpen()
    })
  }

  /** Collapsible group header for the candidate list (change 7). */
  @Builder
  private CandidateGroupHeader(group: TranslateServiceGroupSpec) {
    Row() {
      // Reads @State directly inside the builder body so the caret and the
      // collapse state refresh after a toggle (by-value params would freeze).
      Text(this.candidateGroupCollapsed[group.category] ? '▸' : '▾')
        .fontSize(9)
        .fontColor(this.fontTertiary)
        .margin({ right: 5 })
      Text(this.resByName(group.labelKey))
        .fontSize(11)
        .fontWeight(FontWeight.Medium)
        .fontColor(this.fontSecondary)
        .layoutWeight(1)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
      Text(`${this.candidateCountOfCategory(group.category)}`)
        .fontSize(10)
        .fontColor(this.fontTertiary)
    }
    .width('100%')
    .alignItems(VerticalAlign.Center)
    .padding({ top: 8, bottom: 4 })
    .onClick(() => {
      this.toggleCandidateGroup(group.category)
    })
  }

  @Builder
  private CandidateRow(svc: TranslateServiceDef) {
    Row({ space: 8 }) {
      // Check square reads state directly so it refreshes on toggle.
      Stack() {
        if (this.isCandidate(svc.id)) {
          Text('✓')
            .fontSize(10)
            .fontWeight(FontWeight.Bold)
            .fontColor(Color.White)
        }
      }
      .width(16)
      .height(16)
      .borderRadius(4)
      .backgroundColor(this.isCandidate(svc.id) ? this.brandPrimary : Color.Transparent)
      .border({ width: 1.5, color: this.isCandidate(svc.id) ? this.brandPrimary : this.dividerColor })
      Text(this.serviceName(svc))
        .fontSize(11)
        .fontColor(this.fontPrimary)
        .layoutWeight(1)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
      // Change 7: six-state config status badge at the row tail.
      Text(this.badgeText(this.badgeStatusFor(svc)))
        .fontSize(9)
        .fontColor(this.badgeColor(this.badgeStatusFor(svc)))
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
    }
    .width('100%')
    .alignItems(VerticalAlign.Center)
    .padding({ top: 6, bottom: 6 })
    .borderRadius(6)
    .onClick(() => {
      this.toggleCandidate(svc.id)
    })
  }

  /**
   * Grouped service list shared by the default-service dropdown and the
   * config-area dropdown (change 7 parameterization: selected id + selection
   * callback). By-value params are safe here: the panel only lives while its
   * dropdown is open, dropdowns are mutually exclusive, and any selection
   * collapses the panel — the selected id cannot change while it is mounted.
   */
  @Builder
  private ServiceDropdownPanel(selectedId: string, onSelect: (id: string) => void) {
    Column() {
      ForEach(TRANSLATE_SERVICE_GROUPS, (group: TranslateServiceGroupSpec) => {
        Column() {
          Text(this.resByName(group.labelKey))
            .fontSize(10)
            .fontWeight(FontWeight.Medium)
            .fontColor(this.fontTertiary)
            .width('100%')
            .margin({ top: 6, bottom: 2 })
          ForEach(this.servicesOfCategory(group.category), (svc: TranslateServiceDef) => {
            Row() {
              Text(this.serviceName(svc))
                .fontSize(11)
                .fontColor(svc.id === selectedId ? this.brandPrimary : this.fontPrimary)
                .layoutWeight(1)
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
              if (svc.id === selectedId) {
                Text('✓')
                  .fontSize(11)
                  .fontColor(this.brandPrimary)
              }
            }
            .width('100%')
            .alignItems(VerticalAlign.Center)
            .padding({ top: 7, bottom: 7 })
            .borderRadius(6)
            .onClick(() => {
              onSelect(svc.id)
            })
          }, (svc: TranslateServiceDef) => svc.id)
        }
        .width('100%')
        .alignItems(HorizontalAlign.Start)
      }, (group: TranslateServiceGroupSpec) => group.category)
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }

  @Builder
  private LangRow(lang: TranslateLangOption, selected: boolean, action: () => void) {
    Row() {
      Text(translateLangName(lang.code, this.preferZh))
        .fontSize(11)
        .fontColor(selected ? this.brandPrimary : this.fontPrimary)
        .layoutWeight(1)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
      if (selected) {
        Text('✓')
          .fontSize(11)
          .fontColor(this.brandPrimary)
      }
    }
    .width('100%')
    .alignItems(VerticalAlign.Center)
    .padding({ top: 7, bottom: 7 })
    .borderRadius(6)
    .onClick(() => {
      action()
    })
  }

  @Builder
  private SourceLangPanel() {
    Column() {
      ForEach(TRANSLATE_LANGUAGES, (lang: TranslateLangOption) => {
        this.LangRow(lang, lang.code === this.sourceLang, (): void => {
          this.selectSourceLang(lang.code)
        })
      }, (lang: TranslateLangOption) => lang.code)
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }

  @Builder
  private TargetLangPanel() {
    Column() {
      ForEach(TRANSLATE_LANGUAGES, (lang: TranslateLangOption) => {
        if (lang.code !== 'auto') {
          this.LangRow(lang, lang.code === this.targetLang, (): void => {
            this.selectTargetLang(lang.code)
          })
        }
      }, (lang: TranslateLangOption) => lang.code)
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }

  /** Labelled text field with optional hint line under the input. */
  @Builder
  private TextInputField(label: string, text: string, placeholder: string, hint: string,
    onChange: (v: string) => void) {
    Column() {
      this.FieldLabel(label)
      TextInput({ text: text, placeholder: placeholder })
        .fontSize(12)
        .height(38)
        .padding({ left: 11, right: 11 })
        .backgroundColor(this.inputBackground)
        .borderRadius(6)
        .border({ width: 1, color: this.dividerColor })
        .onChange((v: string) => {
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
          .fontSize(13)
          .fontWeight(FontWeight.Bold)
          .fontColor(this.llmReady ? COLOR_OK : COLOR_DANGER)
        Text(this.llmReady
          ? this.resByName('translate_service_llm_reuse_hint')
          : this.resByName('translate_error_llm_not_configured'))
          .fontSize(10)
          .lineHeight(15)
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

  /** Dynamic settings area for the config-area target service (change 7). */
  @Builder
  private ServiceDynamicArea() {
    Column() {
      if (this.hasSecretField()) {
        this.TextInputField(
          this.secretRequired()
            ? this.resByName('translate_config_secret') + ' *'
            : this.resByName('translate_config_secret'),
          this.secretBufs[this.configTargetId] ?? '',
          this.secretPlaceholderText(),
          this.formatHint(),
          (v: string): void => {
            this.secretBufs[this.configTargetId] = v
            this.secretDirtyIds[this.configTargetId] = true
            this.badgeRevision++
          }
        )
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

  // ---------- root ----------

  build() {
    Column() {
      Row() {
        Row() {
          Text('译')
            .fontSize(15)
            .fontWeight(FontWeight.Bold)
            .fontColor(Color.White)
        }
        .width(32)
        .height(32)
        .borderRadius(9)
        .backgroundColor(this.brandPrimary)
        .justifyContent(FlexAlign.Center)
        .alignItems(VerticalAlign.Center)

        Column() {
          Text(this.resByName('settings_translate_title'))
            .fontSize(14)
            .fontWeight(FontWeight.Bold)
            .fontColor(this.fontPrimary)
          Text(this.resByName('settings_translate_subtitle'))
            .fontSize(10)
            .fontColor(this.fontSecondary)
            .margin({ top: 2 })
        }
        .alignItems(HorizontalAlign.Start)
        .margin({ left: 10 })
        .layoutWeight(1)

        Row() {
          Text('✕')
            .fontSize(13)
            .fontColor(this.fontSecondary)
        }
        .width(28)
        .height(28)
        .borderRadius(14)
        .backgroundColor(this.componentBackground)
        .justifyContent(FlexAlign.Center)
        .alignItems(VerticalAlign.Center)
        .onClick(() => {
          this.controller.close()
        })
      }
      .width('100%')
      .padding({ left: 16, right: 12, top: 10, bottom: 10 })
      .backgroundColor(this.cardBackground)
      .alignItems(VerticalAlign.Center)

      Scroll() {
        Column() {
          // US5: enable-translation toggle (persisted instantly, config below
          // stays visible and editable regardless of the switch state)
          this.EnableToggleBlock()

          // default service (grouped dropdown)
          Column() {
            this.FieldLabel(this.resByName('translate_config_default_service'))
            this.ServiceTrigger()
            if (this.serviceOpen) {
              Scroll() {
                this.ServiceDropdownPanel(this.currentServiceId, (id: string): void => {
                  this.selectService(id)
                })
              }
              .constraintSize({ maxHeight: 260 })
              .width('100%')
              .margin({ top: 6 })
              .padding({ left: 8, right: 8 })
              .backgroundColor(this.componentBackground)
              .borderRadius(6)
              .border({ width: 1, color: this.dividerColor })
              .scrollBar(BarState.Auto)
              .edgeEffect(EdgeEffect.None)
            }
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)

          // source / target languages
          Row({ space: 10 }) {
            Column() {
              this.FieldLabel(this.resByName('translate_config_source_lang'))
              this.SourceTrigger()
              if (this.sourceOpen) {
                Scroll() {
                  this.SourceLangPanel()
                }
                .constraintSize({ maxHeight: 220 })
                .width('100%')
                .margin({ top: 6 })
                .padding({ left: 8, right: 8 })
                .backgroundColor(this.componentBackground)
                .borderRadius(6)
                .border({ width: 1, color: this.dividerColor })
                .scrollBar(BarState.Auto)
                .edgeEffect(EdgeEffect.None)
              }
            }
            .layoutWeight(1)
            .alignItems(HorizontalAlign.Start)

            Column() {
              this.FieldLabel(this.resByName('translate_config_target_lang'))
              this.TargetTrigger()
              if (this.targetOpen) {
                Scroll() {
                  this.TargetLangPanel()
                }
                .constraintSize({ maxHeight: 220 })
                .width('100%')
                .margin({ top: 6 })
                .padding({ left: 8, right: 8 })
                .backgroundColor(this.componentBackground)
                .borderRadius(6)
                .border({ width: 1, color: this.dividerColor })
                .scrollBar(BarState.Auto)
                .edgeEffect(EdgeEffect.None)
              }
            }
            .layoutWeight(1)
            .alignItems(HorizontalAlign.Start)
          }
          .width('100%')
          .margin({ top: 14 })
          .alignItems(VerticalAlign.Top)

          // fallback candidate services (max 2), grouped & collapsible (change 7)
          Column() {
            this.FieldLabel(this.resByName('translate_config_candidates'))
            Scroll() {
              Column() {
                ForEach(TRANSLATE_SERVICE_GROUPS, (group: TranslateServiceGroupSpec) => {
                  Column() {
                    this.CandidateGroupHeader(group)
                    if (!this.candidateGroupCollapsed[group.category]) {
                      ForEach(this.candidatesOfCategory(group.category), (svc: TranslateServiceDef) => {
                        this.CandidateRow(svc)
                      }, (svc: TranslateServiceDef) => svc.id)
                    }
                  }
                  .width('100%')
                  .alignItems(HorizontalAlign.Start)
                }, (group: TranslateServiceGroupSpec) => group.category)
              }
              .width('100%')
              .alignItems(HorizontalAlign.Start)
            }
            .width('100%')
            .constraintSize({ maxHeight: 180 })
            .padding({ left: 8, right: 8, top: 2, bottom: 2 })
            .backgroundColor(this.componentBackground)
            .borderRadius(6)
            .border({ width: 1, color: this.dividerColor })
            .scrollBar(BarState.Auto)
            .edgeEffect(EdgeEffect.None)
            this.HintText(this.resByName('translate_config_candidates_hint'))
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)
          .margin({ top: 14 })

          // service configuration area (change 7): independent target
          // selector + dynamic form; inserted between candidates and save.
          Column() {
            this.FieldLabel(this.resByName('translate_config_section_label'))
            this.ConfigTargetTrigger()
            if (this.configTargetOpen) {
              Scroll() {
                this.ServiceDropdownPanel(this.configTargetId, (id: string): void => {
                  this.selectConfigTarget(id)
                })
              }
              .constraintSize({ maxHeight: 260 })
              .width('100%')
              .margin({ top: 6 })
              .padding({ left: 8, right: 8 })
              .backgroundColor(this.componentBackground)
              .borderRadius(6)
              .border({ width: 1, color: this.dividerColor })
              .scrollBar(BarState.Auto)
              .edgeEffect(EdgeEffect.None)
            }
            this.ServiceDynamicArea()
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)
          .margin({ top: 14 })

          // save
          Text(this.resByName('translate_config_save'))
            .fontSize(13)
            .fontWeight(FontWeight.Medium)
            .fontColor(Color.White)
            .width('100%')
            .textAlign(TextAlign.Center)
            .padding({ top: 11, bottom: 11 })
            .borderRadius(8)
            .backgroundColor(this.brandPrimary)
            .margin({ top: 20 })
            .onClick(() => {
              this.save()
            })
        }
        .width('100%')
        .alignItems(HorizontalAlign.Start)
        .padding({ left: 16, right: 16, top: 16, bottom: 24 })
      }
      .layoutWeight(1)
      .width('100%')
      .backgroundColor(this.pageBackground)
      .scrollBar(BarState.Auto)
      .edgeEffect(EdgeEffect.None)
      .align(Alignment.Top)
    }
    .width('90%')
    .constraintSize({ maxWidth: 560, minWidth: 300 })
    .height('86%')
    .backgroundColor(this.pageBackground)
    .borderRadius(14)
    .clip(true)
    .onAppear(() => {
      this.ensureSecretStore()
    })
  }
}
