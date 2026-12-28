import { FoldInsets, LayoutMetrics } from '../utils/LayoutMetrics'
import { PreferencesUtil } from '../utils/PreferencesUtil'
import { LlmService, RoundPrompt } from '../services/llm/LlmService'
import { SecretStore } from '../services/SecretStore'
import { AiHistoryPanel } from './AiHistoryDialog'
import { pasteboard } from '@kit.BasicServicesKit'
import { common } from '@kit.AbilityKit'

/** Task kinds exposed in the per-task model routing table. */
interface AiTaskKind {
  key: string
  label: string
}

const AI_TASK_KINDS: Array<AiTaskKind> = [
  { key: 'summary', label: '文献总结' },
  { key: 'followup', label: '追问问答' },
  { key: 'mindmap', label: '思维导图' },
  { key: 'reviewFill', label: '综述填表' },
  { key: 'reviewSummary', label: '综述汇总' }
]

/** One AI provider endpoint record (persisted as JSON in preferences). */
interface AiEndpointRec {
  id: string
  name: string
  url: string
  keys: string
  model: string
  format: string
  enabled: boolean
}

const AI_FORMAT_LABELS: Record<string, string> = {
  'openai': 'OpenAI 兼容',
  'gemini': 'Gemini',
  'anthropic': 'Anthropic',
  'ollama': 'Ollama',
  'local': '端侧模型'
}
const AI_PRESETS: Record<string, string> = {
  '智谱 GLM': 'https://open.bigmodel.cn/api/paas/v4',
  'DeepSeek': 'https://api.deepseek.com',
  'OpenRouter': 'https://openrouter.ai/api/v1',
  'Ollama 本地': 'http://127.0.0.1:11434'
}
const AI_PRESET_NAMES: string[] = Object.keys(AI_PRESETS)
const AI_FORMAT_KEYS: string[] = Object.keys(AI_FORMAT_LABELS)
const AI_SUMMARY_MODES: string[] = ['single', 'multiConcat', 'multiSum']
const AI_SUMMARY_LABELS: string[] = ['单次对话', '多轮拼接', '多轮总结']
/** One row of the recent AI activity log (dashboard list). */
interface AiActivityRow {
  kind: string
  title: string
  ok: boolean
  model: string
  ts: number
}

const COLOR_FETCH: string = '#667eea'
const COLOR_TEST: string = '#2196f3'
const COLOR_DANGER: string = '#f44336'
const COLOR_OK: string = '#4caf50'
const COLOR_NEUTRAL: string = '#888888'

@Component
export struct AiConfigDialog {
  @Prop parentBack: boolean = false
  @StorageProp('foldInsets') fold: FoldInsets = new FoldInsets()
  @StorageProp('layoutMetrics') ui: LayoutMetrics = new LayoutMetrics()
  @Watch('onTabChange')
  @State currentTab: number = 0
  @State panelWidth: number = 0
  @State detailOpen: boolean = false
  private readonly contentScroll: Scroller = new Scroller()
  @State activities: Array<AiActivityRow> = []
  @State endpoints: Array<AiEndpointRec> = []
  @State activeId: string = ''
  @State selectedId: string = ''
  @State models: Array<string> = []
  @State modelsOpen: boolean = false
  @State fetchingModels: boolean = false
  private probeId: number = 0
  @State testing: boolean = false
  @State testReport: string = ''
  @State testOk: boolean = false
  @State routeStrategy: string = 'roundRobin'
  @State maxSwitchIndex: number = 2
  @State genTempEnabled: boolean = false
  @State tempValue: number = 0.7
  @State maxTokensBuf: string = ''
  @State summaryMode: string = 'single'
  @State roundPrompts: Array<RoundPrompt> = []
  @State editingRound: number = -1
  @State roundTitleBuf: string = ''
  @State roundPromptBuf: string = ''
  @State tableBuf: string = ''
  @State fillBuf: string = ''
  @State reviewSumBuf: string = ''
  @State reviewParallel: number = 3
  @State summaryPromptBuf: string = ''
  @State mindmapPromptBuf: string = ''
  @State skipExisting: boolean = false
  /** taskKind -> endpointId ('' = follow the active endpoint). */
  @State taskRouteIds: Record<string, string> = {}
  // History shares the detail pane. Keep the last editor and its drafts intact.
  @Watch('onTabChange')
  @State historyOpen: boolean = false
  // US5 toggle: mirrors AppStorage('aiEnabled'); flipping the switch persists
  // immediately and gates every AI entry (Index buttons + LLM translation).
  @StorageLink('aiEnabled') aiEnabled: boolean = false

  @StorageLink('themeBrandPrimary') brandPrimary: string = ''
  @StorageLink('themeFontPrimary') fontPrimary: string = ''
  @StorageLink('themeFontSecondary') fontSecondary: string = ''
  @StorageLink('themeFontTertiary') fontTertiary: string = ''
  @StorageLink('themeFontAccent') fontAccent: string = ''
  @StorageLink('themeCardBackground') cardBackground: string = ''
  @StorageLink('themePageBackground') pageBackground: string = ''
  @StorageLink('themeComponentBackground') componentBackground: string = ''
  @StorageLink('themeInputBackground') inputBackground: string = ''
  @StorageLink('themeButtonSecondaryBg') buttonSecondaryBg: string = ''
  @StorageLink('themeAccentBackgroundLight') accentBackgroundLight: string = ''
  @StorageLink('themeAccentBackground') accentBackground: string = ''
  @StorageLink('themeDividerColor') dividerColor: string = ''
  @StorageLink('themeTransparent') transparent: string = ''
  @StorageLink('themeRowHover') rowHover: string = ''

  // A settings section change and a system back have different destinations.
  // Only the host knows where to go after the local draft check succeeds.
  registerLeave: (handler: ((back: boolean, leave: () => void) => void) | null) => void = () => {}
  onRequestClose?: () => void
  controller?: CustomDialogController
  private disposed: boolean = false

  aboutToDisappear(): void {
    this.disposed = true
    this.probeId++
    this.registerLeave(null)
  }

  private hasPromptDraft(): boolean {
    const round = this.roundPrompts[this.editingRound]
    return this.summaryPromptBuf.trim() !== PreferencesUtil.getAiSummaryPrompt().trim() ||
      this.mindmapPromptBuf.trim() !== PreferencesUtil.getAiMindmapPrompt().trim() ||
      this.tableBuf.trim() !== PreferencesUtil.getAiReviewTableTemplate().trim() ||
      this.fillBuf.trim() !== PreferencesUtil.getAiReviewFillPrompt().trim() ||
      this.reviewSumBuf.trim() !== PreferencesUtil.getAiReviewSummaryPrompt().trim() ||
      (!!round && (this.roundTitleBuf !== round.title || this.roundPromptBuf !== round.prompt))
  }

  private requestClose(back: boolean, leave?: () => void): void {
    if (this.disposed) return
    if (back && !this.splitPanel() && this.detailOpen) {
      this.detailOpen = false
      this.historyOpen = false
      return
    }
    const done = (): void => {
      if (this.disposed) return
      if (leave) leave()
      else if (this.onRequestClose) this.onRequestClose()
      else this.controller?.close()
    }
    if (!this.hasPromptDraft()) {
      done()
      return
    }
    this.getUIContext().showAlertDialog({
      title: '放弃未保存的提示词？',
      message: '离开后，未保存的提示词修改将丢失。',
      primaryButton: { value: '继续编辑', action: () => { if (!this.disposed) this.openSection(3) } },
      secondaryButton: { value: '放弃修改', action: done }
    })
  }

  aboutToAppear(): void {
    this.disposed = false
    this.registerLeave((back: boolean, leave: () => void): void => this.requestClose(back, leave))
    this.loadEndpoints()
    this.activeId = PreferencesUtil.getActiveAiEndpointId()
    if (this.selectedId.length === 0 && this.endpoints.length > 0) {
      this.selectedId = this.activeId.length > 0 ? this.activeId : this.endpoints[0].id
    }
    this.routeStrategy = PreferencesUtil.getAiRouteStrategy()
    const ms: number = PreferencesUtil.getAiMaxSwitch()
    this.maxSwitchIndex = ms >= 1 && ms <= 5 ? ms - 1 : 2
    const temp: number = PreferencesUtil.getAiTemperature()
    this.genTempEnabled = temp >= 0
    this.tempValue = temp >= 0 ? temp : 0.7
    const mt: number = PreferencesUtil.getAiMaxTokensOverride()
    this.maxTokensBuf = mt > 0 ? mt.toString() : ''
    this.summaryPromptBuf = PreferencesUtil.getAiSummaryPrompt()
    this.mindmapPromptBuf = PreferencesUtil.getAiMindmapPrompt()
    this.summaryMode = PreferencesUtil.getAiSummaryMode()
    this.roundPrompts = LlmService.getRoundPrompts()
    this.tableBuf = PreferencesUtil.getAiReviewTableTemplate()
    this.fillBuf = PreferencesUtil.getAiReviewFillPrompt()
    this.reviewSumBuf = PreferencesUtil.getAiReviewSummaryPrompt()
    this.reviewParallel = PreferencesUtil.getAiReviewParallel()
    this.skipExisting = PreferencesUtil.getAiSkipExistingSummary()
    this.loadTaskRoutes()
    this.loadActivities()
    // If key migration is still in flight, reload the registry once it lands —
    // saving an empty-key view would otherwise wipe the stored keys.
    if (!SecretStore.isLoaded()) {
      const ctx: common.UIAbilityContext | undefined =
        AppStorage.get<common.UIAbilityContext>('abilityContext')
      if (ctx !== undefined) {
        SecretStore.init(ctx).then((): void => {
          if (!this.disposed) this.loadEndpoints()
        })
      }
    }
  }

  private loadTaskRoutes(): void {
    const routes: Record<string, string> = {}
    try {
      const raw: string = PreferencesUtil.getAiTaskModelMap()
      if (raw.length > 0) {
        const parsed: Record<string, Object> = JSON.parse(raw) as Record<string, Object>
        for (let i: number = 0; i < AI_TASK_KINDS.length; i++) {
          const kind: string = AI_TASK_KINDS[i].key
          const entry: Object | undefined = parsed[kind]
          if (entry !== undefined && entry !== null) {
            routes[kind] = ((entry as Record<string, Object>)['endpointId'] as string) ?? ''
          }
        }
      }
    } catch (_e) {
    }
    this.taskRouteIds = routes
  }

  private saveTaskRoutes(): void {
    const out: Record<string, Object> = {}
    for (let i: number = 0; i < AI_TASK_KINDS.length; i++) {
      const kind: string = AI_TASK_KINDS[i].key
      const endpointId: string = this.taskRouteIds[kind] ?? ''
      if (endpointId.length === 0) continue
      const rule: Record<string, string> = { 'endpointId': endpointId, 'model': '' }
      out[kind] = rule
    }
    PreferencesUtil.setAiTaskModelMap(JSON.stringify(out))
  }

  private taskRouteOptions(): Array<string> {
    const options: Array<string> = ['默认（跟随当前端点）']
    for (let i: number = 0; i < this.endpoints.length; i++) {
      const ep: AiEndpointRec = this.endpoints[i]
      const model: string = ep.model.length > 0 ? ep.model : '未选模型'
      options.push(`${ep.name.length > 0 ? ep.name : '未命名'} · ${model}`)
    }
    return options
  }

  private taskRouteSelectOptions(): Array<SelectOption> {
    const labels: Array<string> = this.taskRouteOptions()
    const out: Array<SelectOption> = []
    for (let i: number = 0; i < labels.length; i++) {
      const opt: SelectOption = { value: labels[i] }
      out.push(opt)
    }
    return out
  }

  private taskRouteIndex(kind: string): number {
    const endpointId: string = this.taskRouteIds[kind] ?? ''
    if (endpointId.length === 0) return 0
    for (let i: number = 0; i < this.endpoints.length; i++) {
      if (this.endpoints[i].id === endpointId) return i + 1
    }
    return 0
  }

  private setTaskRoute(kind: string, optionIndex: number): void {
    if (this.disposed || !Number.isInteger(optionIndex) || optionIndex < 0 || optionIndex > this.endpoints.length) return
    const arr: Record<string, string> = {}
    const keys: Array<string> = Object.keys(this.taskRouteIds)
    for (let i: number = 0; i < keys.length; i++) {
      arr[keys[i]] = this.taskRouteIds[keys[i]]
    }
    if (optionIndex === 0) {
      arr[kind] = ''
    } else {
      arr[kind] = this.endpoints[optionIndex - 1].id
    }
    this.taskRouteIds = arr
    this.saveTaskRoutes()
  }

  private onTabChange(): void {
    if (this.splitPanel() || this.detailOpen) {
      this.contentScroll.scrollTo({ xOffset: 0, yOffset: 0 })
    }
    if (!this.historyOpen && this.currentTab === 0) {
      this.loadActivities()
    }
  }

  private loadActivities(): void {
    const rows: Array<AiActivityRow> = []
    try {
      const raw: string = PreferencesUtil.getAiActivities()
      const parsed: Array<Object> = JSON.parse(raw) as Array<Object>
      for (let i: number = 0; i < parsed.length; i++) {
        const item: Record<string, Object> = parsed[i] as Record<string, Object>
        const row: AiActivityRow = {
          kind: (item['k'] as string) ?? 'summary',
          title: (item['t'] as string) ?? '',
          ok: ((item['s'] as string) ?? '1') === '1',
          model: (item['m'] as string) ?? '',
          ts: (item['ts'] as number) ?? 0
        }
        rows.push(row)
      }
    } catch (_e) {
    }
    this.activities = rows
  }

  private activityIcon(kind: string): string {
    if (kind === 'mindmap') {
      return '🧠'
    }
    if (kind === 'followup') {
      return '💬'
    }
    return '📄'
  }

  private activityKindLabel(kind: string): string {
    if (kind === 'mindmap') {
      return '思维导图'
    }
    if (kind === 'followup') {
      return '追问'
    }
    return 'AI 总结'
  }

  private activityTime(ts: number): string {
    if (ts <= 0) {
      return ''
    }
    const d: Date = new Date(ts)
    const pad: (n: number) => string = (n: number): string => {
      return n < 10 ? '0' + n.toString() : n.toString()
    }
    return `${(d.getMonth() + 1).toString()}/${d.getDate().toString()} ${pad(d.getHours())}:${pad(d.getMinutes())}`
  }

  // ---------- persistence ----------

  private loadEndpoints(): void {
    const list: Array<AiEndpointRec> = []
    const raw: string = PreferencesUtil.getAiEndpoints()
    if (raw.length > 0) {
      try {
        const parsed: Array<Object> = JSON.parse(raw) as Array<Object>
        for (let i: number = 0; i < parsed.length; i++) {
          const item: Record<string, Object> = parsed[i] as Record<string, Object>
          const rec: AiEndpointRec = {
            id: (item['id'] as string) ?? '',
            name: (item['name'] as string) ?? '',
            url: (item['url'] as string) ?? '',
            keys: (item['keys'] as string) ?? '',
            model: (item['model'] as string) ?? '',
            format: (item['format'] as string) ?? 'openai',
            enabled: ((item['enabled'] as string) ?? '1') === '1'
          }
          // Key material lives in the asset store once migration has run.
          if (SecretStore.isLoaded() && rec.keys.length === 0 && rec.id.length > 0) {
            rec.keys = SecretStore.getEndpointKeys(rec.id)
          }
          list.push(rec)
        }
      } catch (_e) {
      }
    }
    this.endpoints = list
  }

  private persistEndpoints(): void {
    const secretReady: boolean = SecretStore.isLoaded()
    const arr: Array<Record<string, Object>> = []
    const ids: Array<string> = []
    for (let i: number = 0; i < this.endpoints.length; i++) {
      const ep: AiEndpointRec = this.endpoints[i]
      const rec: Record<string, Object> = {}
      rec['id'] = ep.id
      rec['name'] = ep.name
      rec['url'] = ep.url
      rec['keys'] = secretReady ? '' : ep.keys
      rec['model'] = ep.model
      rec['format'] = ep.format
      rec['enabled'] = ep.enabled ? '1' : '0'
      arr.push(rec)
      ids.push(ep.id)
      if (secretReady) {
        SecretStore.setEndpointKeys(ep.id, ep.keys)
      }
    }
    PreferencesUtil.setAiEndpoints(JSON.stringify(arr))
    if (secretReady) {
      SecretStore.pruneExcept(ids)
    }
  }

  private selectedEndpoint(): AiEndpointRec | null {
    for (let i: number = 0; i < this.endpoints.length; i++) {
      if (this.endpoints[i].id === this.selectedId) {
        return this.endpoints[i]
      }
    }
    return null
  }

  private resetProbe(): void {
    this.probeId++
    this.testReport = ''
    this.testing = false
    this.fetchingModels = false
    this.models = []
    this.modelsOpen = false
  }

  private patchSelected(field: string, v: string): void {
    if (field !== 'name') this.resetProbe()
    const arr: Array<AiEndpointRec> = this.endpoints.slice(0)
    for (let i: number = 0; i < arr.length; i++) {
      if (arr[i].id !== this.selectedId) {
        continue
      }
      if (field === 'name') {
        arr[i].name = v
      } else if (field === 'url') {
        arr[i].url = v.trim()
      } else if (field === 'keys') {
        arr[i].keys = v.trim()
      } else if (field === 'model') {
        arr[i].model = v.trim()
      } else if (field === 'format') {
        arr[i].format = v
      }
    }
    this.endpoints = arr
    this.persistEndpoints()
  }

  private keyCount(ep: AiEndpointRec): number {
    const parts: string[] = ep.keys.split(',')
    let n: number = 0
    for (let i: number = 0; i < parts.length; i++) {
      if (parts[i].trim().length > 0) {
        n++
      }
    }
    return n
  }

  private totalKeys(): number {
    let n: number = 0
    for (let i: number = 0; i < this.endpoints.length; i++) {
      n += this.keyCount(this.endpoints[i])
    }
    return n
  }

  private enabledCount(): number {
    let n: number = 0
    for (let i: number = 0; i < this.endpoints.length; i++) {
      if (this.endpoints[i].enabled) {
        n++
      }
    }
    return n
  }

  private firstKey(ep: AiEndpointRec): string {
    const parts: string[] = ep.keys.split(',')
    for (let i: number = 0; i < parts.length; i++) {
      const k: string = parts[i].trim()
      if (k.length > 0) {
        return k
      }
    }
    return ''
  }

  // ---------- endpoint actions ----------

  private addEndpoint(): void {
    this.resetProbe()
    const rec: AiEndpointRec = {
      id: 'ep' + Date.now().toString(),
      name: '新端点 ' + (this.endpoints.length + 1).toString(),
      url: '',
      keys: '',
      model: '',
      format: 'openai',
      enabled: true
    }
    this.endpoints = this.endpoints.concat([rec])
    this.persistEndpoints()
    this.selectedId = rec.id
    this.testReport = ''
    this.models = []
    this.modelsOpen = false
  }

  private confirmDelete(ep: AiEndpointRec): void {
    this.getUIContext().showAlertDialog({
      message: `删除端点「${ep.name}」？该端点的 Key 与模型配置将一并移除。`,
      primaryButton: { value: '取消', action: () => {} },
      secondaryButton: {
        value: '删除',
        fontColor: COLOR_DANGER,
        action: () => {
          this.deleteEndpoint(ep.id)
        }
      }
    })
  }

  private deleteEndpoint(id: string): void {
    this.resetProbe()
    const arr: Array<AiEndpointRec> = []
    for (let i: number = 0; i < this.endpoints.length; i++) {
      if (this.endpoints[i].id !== id) {
        arr.push(this.endpoints[i])
      }
    }
    this.endpoints = arr
    this.persistEndpoints()
    if (this.selectedId === id) {
      this.selectedId = arr.length > 0 ? arr[0].id : ''
      this.testReport = ''
    }
    if (this.activeId === id) {
      this.activeId = arr.length > 0 ? arr[0].id : ''
      PreferencesUtil.setActiveAiEndpointId(this.activeId)
    }
  }

  private toggleEndpoint(id: string, on: boolean): void {
    this.resetProbe()
    const arr: Array<AiEndpointRec> = this.endpoints.slice(0)
    for (let i: number = 0; i < arr.length; i++) {
      if (arr[i].id === id) {
        arr[i].enabled = on
      }
    }
    this.endpoints = arr
    this.persistEndpoints()
  }

  private moveEndpoint(id: string, delta: number): void {
    const arr: Array<AiEndpointRec> = this.endpoints.slice(0)
    let idx: number = -1
    for (let i: number = 0; i < arr.length; i++) {
      if (arr[i].id === id) {
        idx = i
      }
    }
    const target: number = idx + delta
    if (idx < 0 || target < 0 || target >= arr.length) {
      return
    }
    const tmp: AiEndpointRec = arr[idx]
    arr[idx] = arr[target]
    arr[target] = tmp
    this.endpoints = arr
    this.persistEndpoints()
  }

  private activateEndpoint(id: string): void {
    this.resetProbe()
    this.activeId = id
    PreferencesUtil.setActiveAiEndpointId(id)
    const ep: AiEndpointRec | null = this.selectedEndpoint()
    if (ep !== null) {
      this.toast(`已将「${ep.name}」设为默认端点`)
    }
  }

  private async fetchModels(): Promise<void> {
    const ep: AiEndpointRec | null = this.selectedEndpoint()
    if (ep === null) {
      return
    }
    if (ep.url.length === 0) {
      this.testOk = false
      this.testReport = '✗ 请先填写接口地址再拉取模型'
      return
    }
    this.resetProbe()
    const request = this.probeId
    this.fetchingModels = true
    this.modelsOpen = true
    this.models = []
    try {
      const list: Array<string> = await LlmService.listModelsFor(ep.format, ep.url, this.firstKey(ep))
      if (request !== this.probeId) return
      this.models = list
      this.testOk = list.length > 0
      this.testReport = list.length > 0 ?
        `✓ 拉取到 ${list.length} 个模型，点击列表选择` : '✗ 服务商未返回任何模型'
    } catch (e) {
      if (request !== this.probeId) return
      this.models = []
      this.modelsOpen = false
      this.testOk = false
      this.testReport = '✗ 拉取失败：' + (e as Error).message
    }
    this.fetchingModels = false
  }

  private async testSelected(): Promise<void> {
    const ep: AiEndpointRec | null = this.selectedEndpoint()
    if (ep === null) {
      return
    }
    // The on-device format has no url/key/model fields by design.
    const isLocal: boolean = ep.format === 'local'
    if (!isLocal && (ep.url.length === 0 || this.firstKey(ep).length === 0 || ep.model.length === 0)) {
      this.testOk = false
      this.testReport = '✗ 地址、Key 与模型都填写后才能测试'
      return
    }
    // testConnection() probes the active endpoint — activate this one first.
    if (!ep.enabled) {
      this.testOk = false
      this.testReport = '请先启用该接口，再测试连接'
      return
    }
    this.activateEndpoint(ep.id)
    const request = this.probeId
    this.testing = true
    this.testReport = '… 正在连接（自动尝试地址与参数适配）'
    try {
      const err: string = await LlmService.testConnection()
      if (request !== this.probeId) return
      this.testOk = err.length === 0
      this.testReport = err.length === 0 ? '✓ 连接成功，模型可正常对话' : '✗ 连接失败 ' + err
      // testConnection may auto-correct the persisted URL — reload to reflect it.
      this.loadEndpoints()
    } catch (e) {
      if (request !== this.probeId) return
      this.testOk = false
      this.testReport = '✗ 连接失败 ' + (e as Error).message
    }
    this.testing = false
  }

  private async testOverview(): Promise<void> {
    this.resetProbe()
    const request = this.probeId
    this.testing = true
    this.testReport = '… 正在连接'
    try {
      const err: string = await LlmService.testConnection()
      if (request !== this.probeId) return
      this.testOk = err.length === 0
      this.testReport = err.length === 0 ? '✓ 连接成功，模型可正常对话' : '✗ 连接失败 ' + err
      this.loadEndpoints()
    } catch (e) {
      if (request !== this.probeId) return
      this.testOk = false
      this.testReport = '✗ 连接失败 ' + (e as Error).message
    }
    this.testing = false
  }

  private copyConfig(): void {
    const ep: AiEndpointRec | null = this.selectedEndpoint()
    if (ep === null) {
      return
    }
    const lines: string[] = [
      '端点：' + ep.name,
      '格式：' + (AI_FORMAT_LABELS[ep.format] ?? ep.format),
      '地址：' + LlmService.previewUrl(ep.format, ep.url),
      '模型：' + ep.model,
      'Key 数：' + this.keyCount(ep).toString()
    ]
    const data: pasteboard.PasteData =
      pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, lines.join('\n'))
    pasteboard.getSystemPasteboard().setData(data).then(() => {
      this.toast('已复制端点配置')
    }).catch(() => {
      this.toast('复制失败')
    })
  }

  private toast(msg: string): void {
    if (this.disposed) return
    try {
      this.getUIContext().getPromptAction().showToast({ message: msg })
    } catch (_e) {
    }
  }

  /** US5: switch flip -> write back to AppStorage (via @StorageLink) + persist. */
  private onAiToggleChanged(isOn: boolean): void {
    this.aiEnabled = isOn
    PreferencesUtil.setAiEnabled(isOn)
  }

  // ---------- params ----------

  private setTempEnabled(on: boolean): void {
    this.genTempEnabled = on
    if (on) {
      PreferencesUtil.setAiTemperature(this.tempValue)
    } else {
      PreferencesUtil.setAiTemperature(-1)
    }
  }

  private applyTempValue(v: number): void {
    let t: number = v
    if (t < 0) {
      t = 0
    }
    if (t > 2) {
      t = 2
    }
    this.tempValue = t
    if (this.genTempEnabled) {
      PreferencesUtil.setAiTemperature(t)
    }
  }

  private applyMaxTokens(v: string): void {
    this.maxTokensBuf = v
    const n: number = parseFloat(v)
    if (isNaN(n) || n <= 0) {
      PreferencesUtil.setAiMaxTokensOverride(0)
      return
    }
    PreferencesUtil.setAiMaxTokensOverride(Math.floor(n))
  }

  // ---------- prompts ----------

  private saveSummaryPrompt(): void {
    PreferencesUtil.setAiSummaryPrompt(this.summaryPromptBuf.trim())
    this.toast('总结提示词已保存')
  }

  private resetSummaryPrompt(): void {
    this.summaryPromptBuf = LlmService.builtinSummaryPrompt()
    PreferencesUtil.setAiSummaryPrompt(this.summaryPromptBuf)
    this.toast('已恢复内置七段模板')
  }

  private saveMindmapPrompt(): void {
    PreferencesUtil.setAiMindmapPrompt(this.mindmapPromptBuf.trim())
    this.toast('思维导图提示词已保存')
  }

  private resetMindmapPrompt(): void {
    this.mindmapPromptBuf = LlmService.builtinMindmapPrompt()
    PreferencesUtil.setAiMindmapPrompt(this.mindmapPromptBuf)
    this.toast('已恢复内置大纲模板')
  }

  private persistRoundPrompts(): void {
    const arr: Array<Record<string, Object>> = []
    for (let i: number = 0; i < this.roundPrompts.length; i++) {
      const rec: Record<string, Object> = {}
      rec['title'] = this.roundPrompts[i].title
      rec['prompt'] = this.roundPrompts[i].prompt
      arr.push(rec)
    }
    PreferencesUtil.setAiRoundPrompts(JSON.stringify(arr))
  }

  private addRound(): void {
    if (this.editingRound >= 0) {
      this.toast('请先保存或取消当前轮次的编辑')
      return
    }
    const rec: RoundPrompt = { title: '新提示词 ' + (this.roundPrompts.length + 1).toString(), prompt: '' }
    this.roundPrompts = this.roundPrompts.concat([rec])
    this.editingRound = this.roundPrompts.length - 1
    this.roundTitleBuf = rec.title
    this.roundPromptBuf = ''
  }

  private cancelRound(): void {
    if (this.editingRound >= 0 && !this.roundPrompts[this.editingRound].prompt) {
      this.roundPrompts = this.roundPrompts.filter((_round: RoundPrompt, index: number) => index !== this.editingRound)
    }
    this.editingRound = -1
  }

  private startEditRound(idx: number): void {
    if (this.editingRound >= 0) {
      this.toast('请先保存或取消当前轮次的编辑')
      return
    }
    this.editingRound = idx
    this.roundTitleBuf = this.roundPrompts[idx].title
    this.roundPromptBuf = this.roundPrompts[idx].prompt
  }

  private saveRoundEdit(): void {
    if (this.editingRound < 0 || this.editingRound >= this.roundPrompts.length) {
      return
    }
    const arr: Array<RoundPrompt> = this.roundPrompts.slice(0)
    if (this.roundTitleBuf.trim().length === 0 || this.roundPromptBuf.trim().length === 0) {
      this.toast('标题与内容都不能为空')
      return
    }
    arr[this.editingRound] = { title: this.roundTitleBuf.trim(), prompt: this.roundPromptBuf.trim() }
    this.roundPrompts = arr
    this.persistRoundPrompts()
    this.editingRound = -1
    this.toast('提示词已保存')
  }

  private deleteRound(idx: number): void {
    if (this.editingRound >= 0) {
      this.toast('请先保存或取消当前轮次的编辑')
      return
    }
    const arr: Array<RoundPrompt> = []
    for (let i: number = 0; i < this.roundPrompts.length; i++) {
      if (i !== idx) {
        arr.push(this.roundPrompts[i])
      }
    }
    this.roundPrompts = arr
    if (this.editingRound === idx) {
      this.editingRound = -1
    }
    this.persistRoundPrompts()
  }

  private resetRoundPrompts(): void {
    this.roundPrompts = LlmService.builtinRoundPrompts()
    this.persistRoundPrompts()
    this.editingRound = -1
    this.toast('已恢复内置四轮提示词')
  }

  private saveReviewTemplates(): void {
    PreferencesUtil.setAiReviewTableTemplate(this.tableBuf.trim())
    PreferencesUtil.setAiReviewFillPrompt(this.fillBuf.trim())
    PreferencesUtil.setAiReviewSummaryPrompt(this.reviewSumBuf.trim())
    this.toast('综述模板已保存')
  }

  private resetReviewTemplates(): void {
    this.tableBuf = LlmService.builtinReviewTableTemplate()
    this.fillBuf = LlmService.builtinReviewFillPrompt()
    this.reviewSumBuf = LlmService.builtinReviewSummaryPrompt()
    PreferencesUtil.setAiReviewTableTemplate(this.tableBuf)
    PreferencesUtil.setAiReviewFillPrompt(this.fillBuf)
    PreferencesUtil.setAiReviewSummaryPrompt(this.reviewSumBuf)
    this.toast('已恢复内置综述模板')
  }

  private setReviewParallel(delta: number): void {
    let n: number = this.reviewParallel + delta
    if (n < 1) {
      n = 1
    }
    if (n > 10) {
      n = 10
    }
    this.reviewParallel = n
    PreferencesUtil.setAiReviewParallel(n)
  }

  // ---------- shared visual builders ----------

  /** Outlined action button in the reference palette (white bg + colored border + colored text). */
  @Builder
  private OutlinedBtn(label: string, color: string, enabled: boolean, action: () => void) {
    Text(label)
      .fontSize(this.ui.caption)
      .fontWeight(FontWeight.Medium)
      .fontColor(enabled ? color : this.fontTertiary)
      .padding({ left: this.panelWidth < 400 ? 6 : 12, right: this.panelWidth < 400 ? 6 : 12, top: 6, bottom: 6 })
      .borderRadius(6)
      .backgroundColor(enabled ? this.cardBackground : this.componentBackground)
      .border({ width: 1.5, color: enabled ? color : this.dividerColor })
      .flexShrink(1).maxLines(2).textAlign(TextAlign.Center)
      .onClick(() => {
        if (enabled) {
          action()
        }
      })
  }

  /** Animated green pill switch mirroring the reference endpoint enable toggle. */
  @Builder
  private SwitchPill(on: boolean, action: () => void) {
    Stack({ alignContent: Alignment.Start }) {
      Row()
        .width(40)
        .height(22)
        .borderRadius(11)
        .backgroundColor(on ? COLOR_OK : '#9e9e9e')
      Column()
        .width(18)
        .height(18)
        .borderRadius(9)
        .backgroundColor('#ffffff')
        .margin({ left: 2 })
        .offset({ x: on ? 18 : 0 })
        .animation({ duration: 200, curve: Curve.EaseInOut })
        .shadow({ radius: 3, color: '#4D000000', offsetX: 0, offsetY: 1 })
    }
    .width(40)
    .height(22)
    .onClick(() => {
      action()
    })
  }

  /**
   * Temperature switch bound directly to component state.
   *
   * Passing genTempEnabled through SwitchPill's plain boolean parameter can
   * leave the custom builder displaying the previous value until its parent
   * page is rebuilt. Reading @State here keeps the track and thumb in the
   * same reactive update as the label and slider.
   */
  @Builder
  private TemperatureSwitchPill() {
    Stack({ alignContent: Alignment.Start }) {
      Row()
        .width(40)
        .height(22)
        .borderRadius(11)
        .backgroundColor(this.genTempEnabled ? COLOR_OK : '#9e9e9e')
      Column()
        .width(18)
        .height(18)
        .borderRadius(9)
        .backgroundColor('#ffffff')
        .margin({ left: 2 })
        .offset({ x: this.genTempEnabled ? 18 : 0 })
        .shadow({ radius: 3, color: '#4D000000', offsetX: 0, offsetY: 1 })
    }
    .width(40)
    .height(22)
    .onClick(() => {
      this.setTempEnabled(!this.genTempEnabled)
    })
  }

  /** Section title in reference style: accent text over a 2px accent underline. */
  @Builder
  private SectionTitle(title: string) {
    Column() {
      Text(title)
        .fontSize(this.ui.title)
        .fontWeight(FontWeight.Bold)
        .fontColor(this.brandPrimary)
      Row()
        .width('100%')
        .height(2)
        .backgroundColor(this.brandPrimary)
        .margin({ top: 6 })
    }
    .alignItems(HorizontalAlign.Start)
    .margin({ bottom: 6 })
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

  /** Field input styled like the reference: padded, bordered, rounded. */
  @Builder
  private FieldInput(text: string, placeholder: string, onChange: (v: string) => void) {
    TextInput({ text: text, placeholder: placeholder })
      .fontSize(this.ui.caption)
      .height(this.ui.control)
      .padding({ left: 11, right: 11 })
      .backgroundColor(this.inputBackground)
      .borderRadius(6)
      .border({ width: 1, color: this.dividerColor })
      .onChange((v: string) => {
        onChange(v)
      })
  }

  /** Monospace status block mirroring the reference connection-test <pre>. */
  @Builder
  private StatusBlock(text: string, ok: boolean, busy: boolean) {
    Text(text)
      .fontSize(this.ui.caption)
      .fontFamily('monospace')
      .fontColor(busy ? this.fontSecondary : (ok ? COLOR_OK : COLOR_DANGER))
      .textAlign(TextAlign.Start)
      .width('100%')
      .constraintSize({ minHeight: 48 })
      .padding({ left: 10, right: 10, top: 9, bottom: 9 })
      .backgroundColor(this.componentBackground)
      .borderRadius(6)
      .border({ width: 1, color: this.dividerColor })
  }

  @Builder
  private SettingChoice(label: string, options: string[], selected: number, fallback: string,
    choose: (index: number) => void) {
    Select(options.map((item: string): SelectOption => ({ value: item })))
      .menuAlign(this.ui.selectAlignment).avoidance(this.ui.selectAvoidance)
      .selected(selected).value(options[selected] ?? fallback)
      .width('100%').constraintSize({ minHeight: this.ui.control })
      .font({ size: this.ui.secondary }).fontColor(this.fontPrimary)
      .backgroundColor(this.inputBackground).borderRadius(10).margin({ bottom: 12 })
      .accessibilityText(label).focusable(true)
      .onSelect((index: number) => {
        if (this.disposed || !Number.isInteger(index) || index < 0 || index >= options.length) return
        choose(index)
      })
  }

  @Builder
  private PresetChoice(ep: AiEndpointRec) {
    this.SettingChoice('常用服务商', AI_PRESET_NAMES,
      AI_PRESET_NAMES.findIndex((name: string) => AI_PRESETS[name] === ep.url), '选择服务商', (index: number) => {
        if (this.selectedId === ep.id) this.applyPreset(AI_PRESET_NAMES[index])
      })
  }

  @Builder
  private FormatChoice(ep: AiEndpointRec) {
    this.SettingChoice('接口格式', AI_FORMAT_KEYS.map((key: string) => AI_FORMAT_LABELS[key]),
      AI_FORMAT_KEYS.indexOf(ep.format), ep.format || '选择接口格式', (index: number) => {
        if (this.selectedId === ep.id) this.patchSelected('format', AI_FORMAT_KEYS[index])
      })
  }

  @Builder
  private RouteChoices() {
    this.FieldLabel('路由策略')
    this.SettingChoice('路由策略', ['多 Key 轮询', '主备故障转移'], this.routeStrategy === 'failover' ? 1 : 0,
      '选择策略', (index: number) => {
        this.routeStrategy = index === 1 ? 'failover' : 'roundRobin'
        PreferencesUtil.setAiRouteStrategy(this.routeStrategy)
      })
    this.FieldLabel('失败最大切换次数')
    this.SettingChoice('失败最大切换次数', ['1', '2', '3', '4', '5'], this.maxSwitchIndex, '选择次数',
      (index: number) => {
        this.maxSwitchIndex = index
        PreferencesUtil.setAiMaxSwitch(index + 1)
      })
  }

  @Builder
  private SummaryChoice() {
    this.SettingChoice('总结模式', AI_SUMMARY_LABELS, AI_SUMMARY_MODES.indexOf(this.summaryMode),
      '选择总结模式', (index: number) => {
        this.summaryMode = AI_SUMMARY_MODES[index]
        PreferencesUtil.setAiSummaryMode(this.summaryMode)
      })
  }

  private splitPanel(): boolean {
    return this.panelWidth >= (this.fold.expanded ? 664 : 712)
  }

  private navTitle(index: number): string {
    const labels: string[] = ['概览', '模型与接口', '生成参数', '提示词管理', '任务分配', '会话历史']
    return labels[index]
  }

  private openSection(index: number): void {
    if (this.disposed) return
    const history = index === 5
    if (this.historyOpen !== history || (!history && this.currentTab !== index)) this.resetProbe()
    if (!history) this.currentTab = index
    this.historyOpen = history
    this.detailOpen = true
  }

  private sectionSelected(index: number): boolean {
    return (this.historyOpen ? 5 : this.currentTab) === index
  }

  @Builder
  private EnableSwitch() {
    Row({ space: 8 }) {
      Column({ space: 4 }) {
        Text($r('app.string.ai_config_enable_label')).fontSize(this.ui.body)
          .fontWeight(FontWeight.Medium).fontColor(this.fontPrimary)
        Text($r('app.string.ai_config_enable_desc')).fontSize(this.ui.caption).fontColor(this.fontSecondary)
      }.alignItems(HorizontalAlign.Start).layoutWeight(1)
      Toggle({ type: ToggleType.Switch, isOn: this.aiEnabled }).selectedColor(this.brandPrimary)
        .onChange((isOn: boolean): void => this.onAiToggleChanged(isOn))
    }.width('100%').padding(12).backgroundColor(this.cardBackground).borderRadius(12)
  }

  @Builder
  private NavItem(index: number, caption: string) {
    Row({ space: 10 }) {
      Column({ space: 3 }) {
        Text(this.navTitle(index)).fontSize(this.ui.body).fontWeight(FontWeight.Medium).fontColor(this.fontPrimary)
        Text(caption).fontSize(this.ui.caption).fontColor(this.fontSecondary)
      }.alignItems(HorizontalAlign.Start).layoutWeight(1)
      SymbolGlyph($r('sys.symbol.chevron_right')).fontSize(13).fontColor([this.fontSecondary])
    }.width('100%').constraintSize({ minHeight: this.ui.control })
    .padding({ left: 12, right: 12, top: 10, bottom: 10 }).borderRadius(10)
    .backgroundColor(this.cardBackground).focusable(true).onClick(() => this.openSection(index))
  }

  @Builder
  private Navigation() {
    Scroll() {
      Column({ space: 6 }) {
        this.EnableSwitch()
        this.NavItem(0, '使用情况与连接测试')
        this.NavItem(1, '服务地址、密钥与故障转移')
        this.NavItem(4, '为各项任务指定模型接口')
        this.NavItem(2, '温度、输出长度与质量控制')
        this.NavItem(3, '总结、思维导图与综述模板')
        this.NavItem(5, '查看以往的提问与回答')
      }.width('100%').padding(this.ui.gutter)
    }.width('100%').layoutWeight(1).align(Alignment.Top).scrollBar(BarState.Auto)
  }

  @Builder
  private SectionTabs() {
    Row({ space: 4 }) {
      ForEach([0, 1, 4, 2, 3, 5], (index: number) => {
        Button(this.navTitle(index), { type: ButtonType.Normal })
          .layoutWeight(1).height(this.ui.control).padding({ left: 2, right: 2 }).borderRadius(9)
          .labelStyle({ maxLines: 2, minFontSize: 12, maxFontSize: this.ui.secondary })
          .fontColor(this.sectionSelected(index) ? this.brandPrimary : this.fontPrimary)
          .backgroundColor(this.sectionSelected(index) ? this.accentBackgroundLight : Color.Transparent)
          .accessibilitySelected(this.sectionSelected(index))
          .onClick(() => this.openSection(index))
      }, (index: number) => String(index))
    }.width('100%').padding({ left: this.ui.gutter, right: this.ui.gutter, top: 4, bottom: 4 })
    .backgroundColor(this.cardBackground)
  }

  @Builder
  private TaskPage() {
    Column() {
      this.SectionTitle('任务分配')
      this.HintText('为不同任务选择模型接口。未单独指定时，使用当前启用的接口。')
      ForEach(AI_TASK_KINDS, (tk: AiTaskKind) => {
        Row() {
          Text(tk.label)
            .fontSize(this.ui.caption)
            .fontColor(this.fontSecondary)
            .layoutWeight(1)
          Select(this.taskRouteSelectOptions())
            .menuAlign(this.ui.selectAlignment).avoidance(this.ui.selectAvoidance)
            .selected(this.taskRouteIndex(tk.key))
            .value(this.taskRouteOptions()[this.taskRouteIndex(tk.key)])
            .font({ size: this.ui.secondary })
            .accessibilityText(tk.label).focusable(true)
            .width('60%').constraintSize({ maxWidth: 260, minHeight: this.ui.control })
            .onSelect((index: number): void => {
              this.setTaskRoute(tk.key, index)
            })
        }
        .width('100%')
        .padding({ top: 5, bottom: 5 })
        .alignItems(VerticalAlign.Center)
      }, (tk: AiTaskKind) => tk.key)
    }.width('100%').padding(14).backgroundColor(this.cardBackground).borderRadius(12)
    .alignItems(HorizontalAlign.Start)
  }

  // ---------- overview page ----------

  private overviewActive(): AiEndpointRec | null {
    for (let i: number = 0; i < this.endpoints.length; i++) {
      if (this.endpoints[i].id === this.activeId && this.endpoints[i].enabled) {
        return this.endpoints[i]
      }
    }
    for (let i: number = 0; i < this.endpoints.length; i++) {
      if (this.endpoints[i].enabled) {
        return this.endpoints[i]
      }
    }
    return null
  }

  @Builder
  private StatCard(icon: string, value: string, label: string, color: string) {
    Column() {
      Text(icon)
        .fontSize(this.ui.title)
      Text(value)
        .fontSize(this.ui.heading)
        .fontWeight(FontWeight.Bold)
        .fontColor(color)
        .margin({ top: 4 })
      Text(label)
        .fontSize(this.ui.caption)
        .fontColor(this.fontSecondary)
        .margin({ top: 2 })
    }
    .layoutWeight(1)
    .padding({ top: 12, bottom: 12 })
    .backgroundColor(this.cardBackground)
    .borderRadius(12)
    .alignItems(HorizontalAlign.Center)
  }

  @Builder
  private InfoRow(icon: string, label: string, value: string) {
    Row() {
      Text(icon)
        .fontSize(this.ui.secondary)
        .width(22)
      Text(label)
        .fontSize(this.ui.caption)
        .fontColor(this.fontSecondary)
        .layoutWeight(1)
      Text(value)
        .fontSize(this.ui.caption)
        .fontWeight(FontWeight.Medium)
        .fontColor(this.fontPrimary)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .constraintSize({ maxWidth: '62%' })
    }
    .width('100%')
    .padding({ top: 9, bottom: 9 })
    .alignItems(VerticalAlign.Center)
  }

  @Builder
  private OverviewPage() {
    if (this.endpoints.length === 0) {
      Column() {
        Text('🔌')
          .fontSize(38)
          .margin({ bottom: 10 })
        Text('尚未配置 AI 服务')
          .fontSize(this.ui.title)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.fontPrimary)
        this.HintText('在「模型与接口」中新增端点并填写地址、密钥与模型，即可在文献菜单中使用 AI 总结、思维导图与追问对话。')
        this.OutlinedBtn('去配置接口 →', this.brandPrimary, true, () => {
          this.openSection(1)
        })
      }
      .width('100%')
      .padding({ top: 36, bottom: 36, left: 24, right: 24 })
      .backgroundColor(this.cardBackground)
      .borderRadius(12)
      .alignItems(HorizontalAlign.Center)
    } else {
      Column() {
        // stat cards
        Row({ space: 10 }) {
          this.StatCard('🔌', this.endpoints.length.toString(), '端点总数', this.fontPrimary)
          this.StatCard('✅', this.enabledCount().toString(), '已启用', COLOR_OK)
          this.StatCard('🔑', this.totalKeys().toString(), 'Key 总数', COLOR_FETCH)
        }
        .width('100%')
        .margin({ bottom: 12 })

        // active endpoint card with status dot
        Column() {
          Row() {
            Column()
              .width(8)
              .height(8)
              .borderRadius(4)
              .backgroundColor(this.overviewActive() !== null ? COLOR_OK : COLOR_DANGER)
            Text('当前使用的端点')
              .fontSize(this.ui.caption)
              .fontWeight(FontWeight.Medium)
              .fontColor(this.fontPrimary)
              .margin({ left: 7 })
            Blank()
            Text('● 运行中')
              .fontSize(this.ui.caption)
              .fontColor(this.overviewActive() !== null ? COLOR_OK : COLOR_DANGER)
          }
          .width('100%')
          .margin({ bottom: 4 })

          Divider().color(this.dividerColor).margin({ top: 4, bottom: 2 })

          if (this.overviewActive() !== null) {
            this.InfoRow('🏷', '端点', this.overviewName())
            this.InfoRow('🧩', '接口格式', this.overviewFormat())
            this.InfoRow('🌐', '请求地址', this.overviewUrl())
            this.InfoRow('🔑', '可用 Key', this.overviewKeys())
          } else {
            Text('所有端点均已停用，请在「接口配置」中至少启用一个。')
              .fontSize(this.ui.caption)
              .fontColor(COLOR_DANGER)
              .width('100%')
              .padding({ top: 8, bottom: 4 })
          }
        }
        .width('100%')
        .padding({ left: 14, right: 14, top: 12, bottom: 8 })
        .backgroundColor(this.cardBackground)
        .borderRadius(12)
        .margin({ bottom: 12 })
        .alignItems(HorizontalAlign.Start)

        // config summary
        Column() {
          this.InfoRow('🎛', 'Temperature', this.genTempEnabled ? this.tempValue.toFixed(1) : '默认')
          this.InfoRow('📏', 'Max Tokens', this.maxTokensBuf.length > 0 ? this.maxTokensBuf : '2048（默认）')
          this.InfoRow('🔀', '路由策略', this.routeStrategy === 'failover' ? '主备故障转移' : '多 Key 轮询')
          this.InfoRow('🔁', '失败最大切换', `${(this.maxSwitchIndex + 1).toString()} 次`)
          this.InfoRow('📝', '总结提示词', this.promptTabLabel())
        }
        .width('100%')
        .padding({ left: 14, right: 14, top: 6, bottom: 6 })
        .backgroundColor(this.cardBackground)
        .borderRadius(12)
        .margin({ bottom: 12 })
        .alignItems(HorizontalAlign.Start)

        // recent AI activities (reference dashboard list)
        Column() {
          Row() {
            Text('🕐')
              .fontSize(this.ui.secondary)
            Text('最近 AI 活动')
              .fontSize(this.ui.caption)
              .fontWeight(FontWeight.Medium)
              .fontColor(this.fontPrimary)
              .margin({ left: 6 })
            Blank()
            Text('查看全部')
              .fontSize(this.ui.caption)
              .fontColor(this.brandPrimary)
              .padding({ left: 6, right: 6, top: 3, bottom: 3 })
              .onClick(() => {
                this.openSection(5)
              })
            Text(`共 ${this.activities.length.toString()} 条`)
              .fontSize(this.ui.caption)
              .fontColor(this.fontTertiary)
              .margin({ left: 6 })
          }
          .width('100%')
          .margin({ bottom: 2 })

          if (this.activities.length === 0) {
            Text('暂无记录：在文献上右键执行 AI 总结、思维导图或追问后，这里会显示最近 12 条动态。')
              .fontSize(this.ui.caption)
              .fontColor(this.fontTertiary)
              .width('100%')
              .padding({ top: 8, bottom: 8 })
          } else {
            ForEach(this.activities, (act: AiActivityRow) => {
              Row() {
                Text(this.activityIcon(act.kind))
                  .fontSize(this.ui.secondary)
                  .width(24)
                Column() {
                  Text(act.title.length > 0 ? act.title : '（无标题）')
                    .fontSize(this.ui.caption)
                    .fontColor(this.fontPrimary)
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                  Text(`${this.activityKindLabel(act.kind)} · ${act.model}`)
                    .fontSize(this.ui.caption)
                    .fontColor(this.fontTertiary)
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .margin({ top: 2 })
                }
                .layoutWeight(1)
                .alignItems(HorizontalAlign.Start)
                .margin({ left: 4 })

                Column() {
                  Column()
                    .width(6)
                    .height(6)
                    .borderRadius(3)
                    .backgroundColor(act.ok ? COLOR_OK : COLOR_DANGER)
                  Text(this.activityTime(act.ts))
                    .fontSize(this.ui.caption)
                    .fontColor(this.fontTertiary)
                    .margin({ top: 3 })
                }
                .alignItems(HorizontalAlign.Center)
              }
              .width('100%')
              .padding({ top: 7, bottom: 7 })
              .alignItems(VerticalAlign.Center)
            }, (act: AiActivityRow) => `${act.ts.toString()}-${act.kind}-${act.title}-${act.ok ? '1' : '0'}`)
          }
        }
        .width('100%')
        .padding({ left: 14, right: 14, top: 12, bottom: 8 })
        .backgroundColor(this.cardBackground)
        .borderRadius(12)
        .margin({ bottom: 12 })
        .alignItems(HorizontalAlign.Start)

        // actions
        Row({ space: 8 }) {
          this.OutlinedBtn(this.testing ? '⏳ 测试中…' : '⚡ 测试连接', COLOR_TEST, !this.testing, () => {
            this.testOverview()
          })
          this.OutlinedBtn('🔌 管理端点', this.brandPrimary, true, () => {
            this.openSection(1)
          })
          this.OutlinedBtn('📝 提示词', COLOR_NEUTRAL, true, () => {
            this.openSection(3)
          })
        }
        .width('100%')
        .margin({ bottom: 10 })
        .alignItems(VerticalAlign.Center)

        if (this.testReport.length > 0) {
          this.StatusBlock(this.testReport, this.testOk, this.testing)
        }

        this.HintText('提示：在文献列表右键即可 AI 总结 / 批量总结 / 生成思维导图；总结窗口底部可继续追问，回答会自动写入该文献的笔记。')
      }
      .width('100%')
      .alignItems(HorizontalAlign.Start)
    }
  }

  private promptTabLabel(): string {
    return PreferencesUtil.getAiSummaryPrompt().length > 0 ? '自定义' : '内置七段学术模板'
  }

  private overviewName(): string {
    const ep: AiEndpointRec | null = this.overviewActive()
    return ep === null ? '—' : `${ep.name.length > 0 ? ep.name : '未命名'} · ${ep.model.length > 0 ? ep.model : '未选模型'}`
  }

  private overviewFormat(): string {
    const ep: AiEndpointRec | null = this.overviewActive()
    return ep === null ? '—' : (AI_FORMAT_LABELS[ep.format] ?? ep.format)
  }

  private overviewUrl(): string {
    const ep: AiEndpointRec | null = this.overviewActive()
    return ep === null ? '—' : LlmService.previewUrl(ep.format, ep.url)
  }

  private overviewKeys(): string {
    const ep: AiEndpointRec | null = this.overviewActive()
    if (ep === null) return '—'
    if (ep.format === 'local') return '系统托管（无需 API Key）'
    return `${this.keyCount(ep)} 个（失败自动冷却 5 分钟）`
  }

  // ---------- api page ----------

  @Builder
  private ApiPage() {
    Column() {
      // section header: accent title + underline + add button (reference style)
      Row() {
        Column() {
          this.SectionTitle('接口端点')
          Text('管理多个模型服务商，失败自动切换，密钥轮询冷却')
            .fontSize(this.ui.caption)
            .fontColor(this.fontTertiary)
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)

        this.OutlinedBtn('＋ 新增端点', this.brandPrimary, true, () => {
          this.addEndpoint()
        })
      }
      .width('100%')
      .alignItems(VerticalAlign.Bottom)
      .margin({ bottom: 12 })

      if (this.endpoints.length === 0) {
        Column() {
          Text('暂无端点')
            .fontSize(this.ui.secondary)
            .fontWeight(FontWeight.Medium)
            .fontColor(this.fontSecondary)
            .margin({ bottom: 4 })
          Text('点击右上角「＋ 新增端点」，或从常用服务商预设一键填入地址。')
            .fontSize(this.ui.caption)
            .fontColor(this.fontTertiary)
        }
        .width('100%')
        .padding({ top: 24, bottom: 24 })
        .backgroundColor(this.cardBackground)
        .borderRadius(12)
        .alignItems(HorizontalAlign.Center)
      }

      ForEach(this.endpoints, (ep: AiEndpointRec) => {
        Column() {
          Column({ space: 6 }) {
            Row() {
              this.SwitchPill(ep.enabled, () => {
                this.toggleEndpoint(ep.id, !ep.enabled)
              })

              Column() {
                Row({ space: 6 }) {
                  Text(ep.name.length > 0 ? ep.name : '未命名端点')
                    .fontSize(this.ui.secondary)
                    .fontWeight(FontWeight.Bold).layoutWeight(1)
                    .fontColor(this.fontPrimary)
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                  if (ep.id === this.activeId) {
                    Text('使用中')
                      .fontSize(this.ui.caption)
                      .fontWeight(FontWeight.Medium)
                      .fontColor(this.brandPrimary)
                      .backgroundColor(this.accentBackgroundLight)
                      .borderRadius(8)
                      .padding({ left: 6, right: 6, top: 2, bottom: 2 })
                  }
                }
                .width('100%')

                Text(this.endpointSubtitle(ep))
                  .fontSize(this.ui.caption)
                  .fontColor(this.fontSecondary)
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  .margin({ top: 3 })
              }
              .layoutWeight(1)
              .alignItems(HorizontalAlign.Start)
              .margin({ left: 10 })
            }.width('100%')
            Row({ space: 5 }) {
              Text('↑')
                .fontSize(this.ui.caption)
                .fontColor(COLOR_NEUTRAL)
                .width(this.ui.control)
                .height(this.ui.control)
                .textAlign(TextAlign.Center)
                .borderRadius(12)
                .backgroundColor(this.cardBackground)
                .border({ width: 1, color: this.dividerColor })
                .onClick(() => {
                  this.moveEndpoint(ep.id, -1)
                })
              Text('↓')
                .fontSize(this.ui.caption)
                .fontColor(COLOR_NEUTRAL)
                .width(this.ui.control)
                .height(this.ui.control)
                .textAlign(TextAlign.Center)
                .borderRadius(12)
                .backgroundColor(this.cardBackground)
                .border({ width: 1, color: this.dividerColor })
                .onClick(() => {
                  this.moveEndpoint(ep.id, 1)
                })
              this.OutlinedBtn(this.selectedId === ep.id ? '收起' : '详情', this.brandPrimary, true, () => {
                this.resetProbe()
                if (this.selectedId === ep.id) {
                  this.selectedId = ''
                } else {
                  this.selectedId = ep.id
                  this.models = []
                  this.modelsOpen = false
                  this.testReport = ''
                }
              })
              Text('删除')
                .fontSize(this.ui.caption)
                .fontWeight(FontWeight.Medium)
                .fontColor(COLOR_DANGER)
                .padding({ left: 10, right: 10, top: 6, bottom: 6 })
                .borderRadius(6)
                .backgroundColor(this.cardBackground)
                .border({ width: 1.5, color: COLOR_DANGER })
                .onClick(() => {
                  this.confirmDelete(ep)
                })
            }
            .alignItems(VerticalAlign.Center).width('100%').justifyContent(FlexAlign.End)
          }
          .width('100%')
          .padding(10)
          .backgroundColor(ep.enabled ? '#144CAF50' : '#14808080')
          .borderRadius({ topLeft: 11, topRight: 11 })
          .alignItems(HorizontalAlign.Start)
          .onClick(() => {
            if (this.selectedId !== ep.id) {
              this.resetProbe()
              this.selectedId = ep.id
              this.models = []
              this.modelsOpen = false
              this.testReport = ''
            }
          })

          // expanded details
          if (this.selectedId === ep.id) {
            Column() {
              // name
              this.FieldLabel('名称')
              Column() {
                this.FieldInput(ep.name, '如：智谱 GLM / 实验室中转', (v: string) => {
                  this.patchSelected('name', v)
                })
              }
              .width('100%')
              .margin({ bottom: 12 })

              this.FieldLabel('常用服务商（选择后填入地址与格式）')
              this.PresetChoice(ep)

              // url
              this.FieldLabel('接口地址')
              this.FieldInput(ep.url, 'https://…（一般填到 /v1 即可）', (v: string) => {
                this.patchSelected('url', v)
              })
              Row() {
                Text('必填')
                  .fontSize(this.ui.caption)
                  .fontColor(COLOR_DANGER)
                Text(`实际请求 ${LlmService.previewUrl(ep.format, ep.url.length > 0 ? ep.url : '…')}`)
                  .fontSize(this.ui.caption)
                  .fontColor(this.fontTertiary)
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  .layoutWeight(1)
                  .margin({ left: 8 })
              }
              .width('100%')
              .margin({ top: 5, bottom: 12 })

              this.FieldLabel('接口格式')
              this.FormatChoice(ep)

              if (this.selectedEndpoint() !== null && this.selectedEndpoint()!.format === 'local') {
                this.HintText('端侧模型直连系统「本地AI模型管理」（Qwen2.5-7B-Instruct），无需地址与 Key。' +
                  '仅鸿蒙 PC/2in1 支持，且应用需已通过端侧模型白名单申请；首次调用会拉起模型管理下载模型。')
              }

              // keys
              Row() {
                Text('API Key')
                  .fontSize(this.ui.secondary)
                  .fontWeight(FontWeight.Medium)
                  .fontColor(this.fontPrimary)
                Text('必填')
                  .fontSize(this.ui.caption)
                  .fontColor(COLOR_DANGER)
                  .backgroundColor('#14F44336')
                  .borderRadius(7)
                  .padding({ left: 6, right: 6, top: 2, bottom: 2 })
                  .margin({ left: 6 })
                Blank()
                Text(`${this.keyCount(ep)} 个 Key`)
                  .fontSize(this.ui.caption)
                  .fontColor(this.brandPrimary)
                  .backgroundColor(this.accentBackgroundLight)
                  .borderRadius(9)
                  .padding({ left: 7, right: 7, top: 2, bottom: 2 })
              }
              .width('100%')
              .margin({ bottom: 6 })

              TextInput({ text: ep.keys, placeholder: 'sk-…（多个用英文逗号分隔）' })
                .fontSize(this.ui.caption)
                .height(this.ui.control)
                .padding({ left: 11, right: 11 })
                .backgroundColor(this.inputBackground)
                .borderRadius(6)
                .border({ width: 1, color: this.dividerColor })
                .type(this.selectedKeyVisible(ep.id) ? InputType.Normal : InputType.Password)
                .showPasswordIcon(true)
                .onChange((v: string) => {
                  this.patchSelected('keys', v)
                })
              Column() {
                this.HintText('多个 Key 自动轮询，失败 Key 冷却 5 分钟后重新参与；Ollama 本地服务可留空。')
              }
              .width('100%')
              .margin({ bottom: 12 })

              // model
              this.FieldLabel('模型')
              Row({ space: 8 }) {
                TextInput({ text: ep.model, placeholder: '模型 ID，如 glm-4.7' })
                  .fontSize(this.ui.caption)
                  .height(this.ui.control)
                  .padding({ left: 11, right: 11 })
                  .backgroundColor(this.inputBackground)
                  .borderRadius(6)
                  .border({ width: 1, color: this.dividerColor })
                  .layoutWeight(1)
                  .onChange((v: string) => {
                    this.patchSelected('model', v)
                  })
                this.OutlinedBtn(this.fetchingModels ? '⏳ 拉取中…' : '⟳ 拉取模型', COLOR_FETCH, !this.fetchingModels, () => {
                  this.fetchModels()
                })
              }
              .width('100%')
              .alignItems(VerticalAlign.Center)

              if (this.modelsOpen) {
                Column() {
                  if (this.fetchingModels) {
                    Row() {
                      LoadingProgress()
                        .width(14)
                        .height(14)
                        .color(COLOR_FETCH)
                      Text('正在获取模型列表…')
                        .fontSize(this.ui.caption)
                        .fontColor(this.fontSecondary)
                        .margin({ left: 6 })
                    }
                    .width('100%')
                    .padding({ top: 10, bottom: 10 })
                  } else if (this.models.length === 0) {
                    Text('暂无模型，请先确认地址与 Key')
                      .fontSize(this.ui.caption)
                      .fontColor(this.fontTertiary)
                      .width('100%')
                      .padding({ top: 10, bottom: 10 })
                  } else {
                    Scroll() {
                      Column() {
                        ForEach(this.models, (m: string) => {
                          Row() {
                            Text(m)
                              .fontSize(this.ui.caption)
                              .fontColor(m === ep.model ? this.brandPrimary : this.fontPrimary)
                              .fontWeight(m === ep.model ? FontWeight.Medium : FontWeight.Normal)
                              .maxLines(1)
                              .textOverflow({ overflow: TextOverflow.Ellipsis })
                              .layoutWeight(1)
                            if (m === ep.model) {
                              Text('✓')
                                .fontSize(this.ui.caption)
                                .fontColor(this.brandPrimary)
                            }
                          }
                          .width('100%')
                          .padding({ top: 8, bottom: 8 })
                          .borderRadius(6)
                          .onClick(() => {
                            this.patchSelected('model', m)
                            this.modelsOpen = false
                          })
                        })
                      }
                      .width('100%')
                      .alignItems(HorizontalAlign.Start)
                    }
                    .width('100%')
                    .constraintSize({ maxHeight: 200 })
                    .scrollBar(BarState.Auto)
                    .edgeEffect(EdgeEffect.None)
                  }
                }
                .width('100%')
                .margin({ top: 8 })
                .padding({ left: 8, right: 8, top: 4, bottom: 4 })
                .backgroundColor(this.componentBackground)
                .borderRadius(6)
                .border({ width: 1, color: this.dividerColor })
                .alignItems(HorizontalAlign.Start)
              }
              Column() {
                this.HintText('点击「拉取模型」获取服务商模型列表；已自动过滤审核、嵌入等非对话模型。')
              }
              .width('100%')
              .margin({ bottom: 12 })

              // connection test (reference: blue test + gray copy + monospace status)
              this.FieldLabel('连接测试')
              Row({ space: 8 }) {
                this.OutlinedBtn(this.testing ? '⏳ 测试中…' : '⚡ 测试连接', COLOR_TEST, !this.testing, () => {
                  this.testSelected()
                })
                this.OutlinedBtn('⧉ 复制信息', COLOR_NEUTRAL, true, () => {
                  this.copyConfig()
                })
                if (ep.id !== this.activeId) {
                  this.OutlinedBtn('★ 设为默认', COLOR_OK, true, () => {
                    this.activateEndpoint(ep.id)
                  })
                }
              }
              .width('100%')
              .margin({ bottom: 8 })
              .alignItems(VerticalAlign.Center)

              if (this.testReport.length > 0) {
                this.StatusBlock(this.testReport, this.testOk, this.testing)
              }
            }
            .width('100%')
            .padding({ left: 12, right: 12, top: 14, bottom: 14 })
            .backgroundColor(this.cardBackground)
            .borderRadius({ bottomLeft: 11, bottomRight: 11 })
            .alignItems(HorizontalAlign.Start)
          }
        }
        .width('100%')
        .backgroundColor(this.cardBackground)
        .borderRadius(11)
        .margin({ bottom: 12 })
        .border({ width: 1, color: this.dividerColor })
        .clip(true)
        .alignItems(HorizontalAlign.Start)
      }, (ep: AiEndpointRec) => ep.id + ep.name + ep.url + ep.model + ep.format + (ep.enabled ? '1' : '0'))

      // routing controls under the list (reference layout)
      Column() {
        this.SectionTitle('路由与容灾')
        Text('请求失败时在多个 Key 之间自动切换')
          .fontSize(this.ui.caption)
          .fontColor(this.fontTertiary)
          .margin({ bottom: 10 })

        this.RouteChoices()
      }
      .width('100%')
      .padding(14)
      .backgroundColor(this.cardBackground)
      .borderRadius(12)
      .margin({ bottom: 12 })
      .alignItems(HorizontalAlign.Start)
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }

  private endpointSubtitle(ep: AiEndpointRec): string {
    const fmt: string = AI_FORMAT_LABELS[ep.format] ?? ep.format
    const model: string = ep.model.length > 0 ? ep.model : '未选模型'
    return `${fmt} · ${model} · ${this.keyCount(ep)} Key`
  }

  private selectedKeyVisible(id: string): boolean {
    // TextInput's built-in eye icon manages visibility; always mask initially.
    return false
  }

  private applyPreset(preset: string): void {
    this.patchSelected('url', AI_PRESETS[preset])
    if (preset === 'Ollama 本地') {
      this.patchSelected('format', 'ollama')
    } else {
      this.patchSelected('format', 'openai')
    }
    this.toast(`已填入「${preset}」地址`)
  }

  // ---------- params page ----------

  @Builder
  private ParamsPage() {
    Column() {
      Column() {
        this.SectionTitle('Temperature 采样温度')
        Row() {
          Column() {
            Text(this.genTempEnabled ? this.tempValue.toFixed(1) : '默认')
              .fontSize(this.ui.heading)
              .fontWeight(FontWeight.Bold)
              .fontColor(this.genTempEnabled ? this.brandPrimary : this.fontTertiary)
            Text(this.genTempEnabled ? '自定义' : '跟随服务商')
              .fontSize(this.ui.caption)
              .fontColor(this.fontTertiary)
              .margin({ top: 2 })
          }
          .width(70)
          .alignItems(HorizontalAlign.Center)

          Slider({
            value: this.tempValue,
            min: 0,
            max: 2,
            step: 0.1,
            style: SliderStyle.OutSet
          })
            .layoutWeight(1)
            .selectedColor(this.brandPrimary)
            .trackColor(this.buttonSecondaryBg)
            .blockColor(this.cardBackground)
            .enabled(this.genTempEnabled)
            .onChange((value: number) => {
              this.applyTempValue(value)
            })

          Column() {
            this.TemperatureSwitchPill()
          }
          .margin({ left: 10 })
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)
        .margin({ top: 4 })

        this.HintText('0 严谨（适合事实性总结）→ 2 发散（适合头脑风暴）。学术总结建议 0.3-0.7；关闭开关则不发送该字段，使用服务商默认。')
      }
      .width('100%')
      .padding(14)
      .backgroundColor(this.cardBackground)
      .borderRadius(12)
      .margin({ bottom: 12 })
      .alignItems(HorizontalAlign.Start)

      Column() {
        this.SectionTitle('Max Tokens 输出上限')
        this.FieldLabel('单次回答的最大 Token 数')
        Row({ space: 8 }) {
          TextInput({ text: this.maxTokensBuf, placeholder: '留空使用内置默认 2048' })
            .fontSize(this.ui.caption)
            .height(this.ui.control)
            .padding({ left: 11, right: 11 })
            .backgroundColor(this.inputBackground)
            .borderRadius(6)
            .border({ width: 1, color: this.dividerColor })
            .layoutWeight(1)
            .onChange((v: string) => {
              this.applyMaxTokens(v)
            })
          this.OutlinedBtn('恢复默认', COLOR_NEUTRAL, true, () => {
            this.maxTokensBuf = ''
            PreferencesUtil.setAiMaxTokensOverride(0)
          })
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)
        this.HintText('输出被截断时会自动续写补全；部分推理模型不接受 max_tokens，测试连接会自动适配并省略该字段。')
      }
      .width('100%')
      .padding(14)
      .backgroundColor(this.cardBackground)
      .borderRadius(12)
      .margin({ bottom: 12 })
      .alignItems(HorizontalAlign.Start)

      Column() {
        this.SectionTitle('质量机制')
        Row() {
          Column()
            .width(7)
            .height(7)
            .borderRadius(3.5)
            .backgroundColor(COLOR_OK)
          Text('两轮审校：检测到「文献全文」时自动追加第二轮，对照原文核对修正')
            .fontSize(this.ui.caption)
            .fontColor(this.fontSecondary)
            .layoutWeight(1)
            .margin({ left: 7 })
        }
        .width('100%')
        .padding({ top: 6, bottom: 6 })
        Row() {
          Column()
            .width(7)
            .height(7)
            .borderRadius(3.5)
            .backgroundColor(COLOR_OK)
          Text('截断续写：finish_reason=length 时自动携带上下文续写（最多 2 轮）')
            .fontSize(this.ui.caption)
            .fontColor(this.fontSecondary)
            .layoutWeight(1)
            .margin({ left: 7 })
        }
        .width('100%')
        .padding({ top: 6, bottom: 6 })
        Row() {
          Column()
            .width(7)
            .height(7)
            .borderRadius(3.5)
            .backgroundColor(COLOR_OK)
          Text('Key 冷却：失败 Key 5 分钟内不再参与，跨端点自动容灾')
            .fontSize(this.ui.caption)
            .fontColor(this.fontSecondary)
            .layoutWeight(1)
            .margin({ left: 7 })
        }
        .width('100%')
        .padding({ top: 6, bottom: 6 })
        Row() {
          Column() {
            Text('批量时跳过已有总结')
              .fontSize(this.ui.caption)
              .fontColor(this.fontPrimary)
            Text('批量总结时自动跳过笔记中已含 AI 总结的文献，避免重复消耗 token')
              .fontSize(this.ui.caption)
              .fontColor(this.fontTertiary)
              .margin({ top: 2 })
          }
          .layoutWeight(1)
          .alignItems(HorizontalAlign.Start)
          Toggle({ type: ToggleType.Switch, isOn: this.skipExisting })
            .selectedColor(this.brandPrimary)
            .onChange((on: boolean): void => {
              this.skipExisting = on
              PreferencesUtil.setAiSkipExistingSummary(on)
            })
        }
        .width('100%')
        .padding({ top: 6, bottom: 6 })
        .alignItems(VerticalAlign.Center)
      }
      .width('100%')
      .padding(14)
      .backgroundColor(this.cardBackground)
      .borderRadius(12)
      .margin({ bottom: 12 })
      .alignItems(HorizontalAlign.Start)
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }

  // ---------- prompts page ----------

  @Builder
  private InfoBanner(icon: string, text: string) {
    Row() {
      Text(icon)
        .fontSize(this.ui.caption)
      Text(text)
        .fontSize(this.ui.caption)
        .fontColor('#1976d2')
        .layoutWeight(1)
        .margin({ left: 6 })
    }
    .width('100%')
    .padding(10)
    .borderRadius(8)
    .backgroundColor('#142196F3')
    .alignItems(VerticalAlign.Top)
  }

  @Builder
  private RoundCard(rp: RoundPrompt, idx: number) {
    Column() {
      Row() {
        Text((idx + 1).toString())
          .fontSize(this.ui.caption)
          .fontWeight(FontWeight.Bold)
          .fontColor(Color.White)
          .width(20)
          .height(20)
          .borderRadius(10)
          .backgroundColor(COLOR_OK)
          .textAlign(TextAlign.Center)

        Column() {
          Text(rp.title)
            .fontSize(this.ui.caption)
            .fontWeight(FontWeight.Bold)
            .fontColor(this.fontPrimary)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          Text(rp.prompt.replace(new RegExp('\\s+', 'g'), ' '))
            .fontSize(this.ui.caption)
            .fontColor(this.fontTertiary)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .margin({ top: 3 })
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)
        .margin({ left: 9 })

        Text('✎')
          .fontSize(this.ui.secondary)
          .fontColor('#ff9800')
          .width(this.ui.control)
          .height(this.ui.control)
          .textAlign(TextAlign.Center)
          .onClick(() => {
            this.startEditRound(idx)
          })
        Text('🗑')
          .fontSize(this.ui.caption)
          .fontColor(COLOR_NEUTRAL)
          .width(this.ui.control)
          .height(this.ui.control)
          .textAlign(TextAlign.Center)
          .onClick(() => {
            this.deleteRound(idx)
          })
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      if (this.editingRound === idx) {
        Divider().color(this.dividerColor).margin({ top: 10, bottom: 10 })

        Text('标题')
          .fontSize(this.ui.caption)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.fontPrimary)
          .width('100%')
          .margin({ bottom: 5 })
        TextInput({ text: this.roundTitleBuf, placeholder: '如：研究方法与技术' })
          .fontSize(this.ui.caption)
          .height(36)
          .padding({ left: 10, right: 10 })
          .backgroundColor(this.inputBackground)
          .borderRadius(6)
          .border({ width: 1, color: this.dividerColor })
          .onChange((v: string) => {
            this.roundTitleBuf = v
          })
          .margin({ bottom: 10 })

        Text('提示词内容')
          .fontSize(this.ui.caption)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.fontPrimary)
          .width('100%')
          .margin({ bottom: 5 })
        TextArea({ text: this.roundPromptBuf, placeholder: '这一轮要求模型分析什么…' })
          .fontSize(this.ui.caption)
          .height(120)
          .padding(10)
          .backgroundColor(this.inputBackground)
          .borderRadius(6)
          .border({ width: 1, color: this.dividerColor })
          .onChange((v: string) => {
            this.roundPromptBuf = v
          })

        Row({ space: 8 }) {
          this.OutlinedBtn('保存', COLOR_OK, true, () => {
            this.saveRoundEdit()
          })
          this.OutlinedBtn('取消', COLOR_NEUTRAL, true, () => {
            this.cancelRound()
          })
        }
        .margin({ top: 10 })
      }
    }
    .width('100%')
    .padding(12)
    .backgroundColor(this.cardBackground)
    .borderRadius(10)
    .margin({ bottom: 8 })
    .alignItems(HorizontalAlign.Start)
  }

  @Builder
  private PromptsPage() {
    Column() {
      // ---- summary mode ----
      Column() {
        this.SectionTitle('🔄 总结模式')
        Text('多轮模式将按下方多轮提示词逐轮与 AI 对话')
          .fontSize(this.ui.caption)
          .fontColor(this.fontTertiary)
          .margin({ bottom: 10 })
        this.SummaryChoice()
        this.InfoBanner('ℹ',
          '单次对话：一次对话完成总结，使用「单次总结提示词」；' +
          '多轮拼接：按「多轮提示词」逐轮对话后按顺序拼接为笔记；' +
          '多轮总结：逐轮对话后，再由 AI 将各轮内容去重合并为整体总结。更改后立即生效。')
      }
      .width('100%')
      .padding(14)
      .backgroundColor(this.cardBackground)
      .borderRadius(12)
      .margin({ bottom: 12 })
      .alignItems(HorizontalAlign.Start)

      // ---- single summary prompt ----
      Column() {
        this.SectionTitle('📝 单次总结提示词')
        Text('单次对话模式使用；留空使用内置七段学术模板')
          .fontSize(this.ui.caption)
          .fontColor(this.fontTertiary)
          .margin({ bottom: 10 })
        TextArea({ text: this.summaryPromptBuf, placeholder: '留空使用内置七段学术模板' })
          .fontSize(this.ui.caption)
          .height(170)
          .padding(10)
          .backgroundColor(this.inputBackground)
          .borderRadius(8)
          .border({ width: 1, color: this.dividerColor })
          .onChange((v: string) => {
            this.summaryPromptBuf = v
          })
        Row() {
          Text(`${this.summaryPromptBuf.length.toString()} 字`)
            .fontSize(this.ui.caption)
            .fontColor(this.fontTertiary)
          Blank()
          this.OutlinedBtn('💾 保存', this.brandPrimary, true, () => {
            this.saveSummaryPrompt()
          })
          this.OutlinedBtn('↺ 恢复默认', COLOR_NEUTRAL, true, () => {
            this.resetSummaryPrompt()
          })
        }
        .width('100%')
        .margin({ top: 10 })
        .alignItems(VerticalAlign.Center)
      }
      .width('100%')
      .padding(14)
      .backgroundColor(this.cardBackground)
      .borderRadius(12)
      .margin({ bottom: 16 })
      .alignItems(HorizontalAlign.Start)

      // ---- multi-round prompts ----
      Column() {
        Text('🔁 多轮提示词设置')
          .fontSize(this.ui.title)
          .fontWeight(FontWeight.Bold)
          .fontColor('#0e9488')
        Row()
          .width('100%')
          .height(2)
          .backgroundColor('#0e9488')
          .margin({ top: 6 })
        Text('多轮拼接 / 多轮总结模式按此列表逐轮执行')
          .fontSize(this.ui.caption)
          .fontColor(this.fontTertiary)
          .margin({ top: 6, bottom: 12 })

        ForEach(this.roundPrompts, (rp: RoundPrompt, idx: number) => {
          this.RoundCard(rp, idx)
        }, (rp: RoundPrompt) => rp.title + '-' + rp.prompt.length.toString() + '-' +
          (this.roundPrompts.indexOf(rp) === this.editingRound ? 'e' : 'c'))

        Row({ space: 8 }) {
          this.OutlinedBtn('＋ 添加提示词', COLOR_OK, true, () => {
            this.addRound()
          })
          this.OutlinedBtn('🔄 恢复默认', COLOR_NEUTRAL, true, () => {
            this.resetRoundPrompts()
          })
        }
        .width('100%')
        .margin({ top: 4 })
      }
      .width('100%')
      .margin({ bottom: 16 })
      .alignItems(HorizontalAlign.Start)

      // ---- mindmap prompt ----
      Column() {
        this.SectionTitle('🧠 思维导图提示词')
        Text('要求模型输出 Markdown 层级大纲，渲染为可交互导图；留空使用内置模板')
          .fontSize(this.ui.caption)
          .fontColor(this.fontTertiary)
          .margin({ bottom: 10 })
        TextArea({ text: this.mindmapPromptBuf, placeholder: '留空使用内置大纲模板' })
          .fontSize(this.ui.caption)
          .height(120)
          .padding(10)
          .backgroundColor(this.inputBackground)
          .borderRadius(8)
          .border({ width: 1, color: this.dividerColor })
          .onChange((v: string) => {
            this.mindmapPromptBuf = v
          })
        Row() {
          Blank()
          this.OutlinedBtn('💾 保存', this.brandPrimary, true, () => {
            this.saveMindmapPrompt()
          })
          this.OutlinedBtn('↺ 恢复默认', COLOR_NEUTRAL, true, () => {
            this.resetMindmapPrompt()
          })
        }
        .width('100%')
        .margin({ top: 10 })
        .alignItems(VerticalAlign.Center)
      }
      .width('100%')
      .padding(14)
      .backgroundColor(this.cardBackground)
      .borderRadius(12)
      .margin({ bottom: 16 })
      .alignItems(HorizontalAlign.Start)

      // ---- literature review pipeline ----
      Column() {
        Text('📚 文献综述表格设置')
          .fontSize(this.ui.title)
          .fontWeight(FontWeight.Bold)
          .fontColor(this.brandPrimary)
        Row()
          .width('100%')
          .height(2)
          .backgroundColor(this.brandPrimary)
          .margin({ top: 6 })
        Text('在分类右键菜单执行「AI 文献综述」时使用')
          .fontSize(this.ui.caption)
          .fontColor(this.fontTertiary)
          .margin({ top: 6, bottom: 12 })

        this.InfoBanner('ℹ',
          '综述流程：先逐篇按「表格模板」提取关键信息（并行填表），再由 AI 汇总生成结构化文献综述，引用处标注 [编号]。')

        Text('表格模板（Markdown）')
          .fontSize(this.ui.caption)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.fontPrimary)
          .width('100%')
          .margin({ bottom: 5 })
        TextArea({ text: this.tableBuf, placeholder: '留空使用内置表格模板' })
          .fontSize(this.ui.caption)
          .height(150)
          .padding(10)
          .backgroundColor(this.inputBackground)
          .borderRadius(8)
          .border({ width: 1, color: this.dividerColor })
          .onChange((v: string) => {
            this.tableBuf = v
          })
        Column() {
          this.HintText('逐篇提取时填写的 Markdown 表格；每行「| 项目 | 内容 |」。')
        }
        .width('100%')
        .margin({ bottom: 12 })

        Text('逐篇填表提示词')
          .fontSize(this.ui.caption)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.fontPrimary)
          .width('100%')
          .margin({ bottom: 5 })
        TextArea({ text: this.fillBuf, placeholder: '留空使用内置提取提示词' })
          .fontSize(this.ui.caption)
          .height(130)
          .padding(10)
          .backgroundColor(this.inputBackground)
          .borderRadius(8)
          .border({ width: 1, color: this.dividerColor })
          .onChange((v: string) => {
            this.fillBuf = v
          })
        Column() {
          this.HintText('可用变量 ${tableTemplate}（自动替换为上方表格模板）；论文内容会附在提示词之后。')
        }
        .width('100%')
        .margin({ bottom: 12 })

        Text('汇总综述提示词')
          .fontSize(this.ui.caption)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.fontPrimary)
          .width('100%')
          .margin({ bottom: 5 })
        TextArea({ text: this.reviewSumBuf, placeholder: '留空使用内置综述提示词' })
          .fontSize(this.ui.caption)
          .height(150)
          .padding(10)
          .backgroundColor(this.inputBackground)
          .borderRadius(8)
          .border({ width: 1, color: this.dividerColor })
          .onChange((v: string) => {
            this.reviewSumBuf = v
          })

        Row() {
          Column({ space: 3 }) {
            Text('并行填表任务数').fontSize(this.ui.secondary).fontWeight(FontWeight.Medium).fontColor(this.fontPrimary)
            Text('同时提取的文献篇数').fontSize(this.ui.caption).fontColor(this.fontTertiary)
          }.layoutWeight(1).alignItems(HorizontalAlign.Start)
          Row({ space: 10 }) {
            Text('−')
              .fontSize(this.ui.title)
              .fontColor(this.fontPrimary)
              .width(this.ui.control)
              .height(this.ui.control)
              .textAlign(TextAlign.Center)
              .borderRadius(13)
              .backgroundColor(this.buttonSecondaryBg)
              .onClick(() => {
                this.setReviewParallel(-1)
              })
            Text(this.reviewParallel.toString())
              .fontSize(this.ui.secondary)
              .fontWeight(FontWeight.Bold)
              .fontColor(this.fontPrimary)
              .width(28)
              .textAlign(TextAlign.Center)
            Text('＋')
              .fontSize(this.ui.title)
              .fontColor(this.fontPrimary)
              .width(this.ui.control)
              .height(this.ui.control)
              .textAlign(TextAlign.Center)
              .borderRadius(13)
              .backgroundColor(this.buttonSecondaryBg)
              .onClick(() => {
                this.setReviewParallel(1)
              })
          }
          .alignItems(VerticalAlign.Center)
        }
        .width('100%')
        .margin({ top: 12, bottom: 10 })
        .alignItems(VerticalAlign.Center)

        Row({ space: 8 }) {
          this.OutlinedBtn('💾 保存综述模板', this.brandPrimary, true, () => {
            this.saveReviewTemplates()
          })
          this.OutlinedBtn('↺ 恢复默认', COLOR_NEUTRAL, true, () => {
            this.resetReviewTemplates()
          })
        }
        .width('100%')
        .margin({ top: 4 })
      }
      .width('100%')
      .padding(14)
      .backgroundColor(this.cardBackground)
      .borderRadius(12)
      .margin({ bottom: 12 })
      .alignItems(HorizontalAlign.Start)
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }

  // ---------- root ----------

  @Builder
  private Details() {
    Scroll(this.contentScroll) {
      Column() {
        if (this.splitPanel()) {
          this.EnableSwitch()
          Row().height(12)
        }
        if (this.historyOpen) {
          this.SectionTitle(this.navTitle(5))
          AiHistoryPanel()
        } else if (this.currentTab === 0) {
          this.OverviewPage()
        } else if (this.currentTab === 1) {
          this.ApiPage()
        } else if (this.currentTab === 2) {
          this.ParamsPage()
        } else if (this.currentTab === 4) {
          this.TaskPage()
        } else {
          this.PromptsPage()
        }
      }.width('100%').alignItems(HorizontalAlign.Start)
      .padding(this.fold.expanded || this.panelWidth < 400 ? 10 : 16)
    }.layoutWeight(1).width('100%').backgroundColor(this.pageBackground)
    .scrollBar(BarState.Auto).edgeEffect(EdgeEffect.None).align(Alignment.Top)
  }

  build() {
    Column() {
      if (this.splitPanel()) {
        this.SectionTabs()
      } else if (this.detailOpen && !this.parentBack) {
        Button('‹  所有 AI 设置', { type: ButtonType.Normal }).fontSize(this.ui.secondary)
          .fontColor(this.brandPrimary).backgroundColor(Color.Transparent).height(this.ui.control)
          .accessibilityText('返回 AI 设置').onClick(() => this.requestClose(true))
      }
      if (this.splitPanel() || this.detailOpen) {
        this.Details()
      } else {
        this.Navigation()
      }
    }.width('100%').height('100%').alignItems(HorizontalAlign.Start).backgroundColor(this.pageBackground)
    .onAreaChange((_old: Area, area: Area) => {
      this.panelWidth = Number(area.width)
      if (this.splitPanel()) this.detailOpen = true
    })
  }
}
