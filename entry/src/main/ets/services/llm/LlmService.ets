import { http } from '@kit.NetworkKit'
import { util } from '@kit.ArkTS'
import { BusinessError } from '@kit.BasicServicesKit'
import { common } from '@kit.AbilityKit'
import { hilog } from '@kit.PerformanceAnalysisKit'
import { localChatModel } from '@kit.DataAugmentationKit'
import { PreferencesUtil } from '../../utils/PreferencesUtil'
import { Sha256Compat } from '../../utils/Sha256Compat'
import { SecretStore } from '../SecretStore'

const DOMAIN: number = 0xA000
const TAG: string = 'LlmService'
const CONNECT_TIMEOUT: number = 15000
const READ_TIMEOUT: number = 120000
/** localChatModel caps a single question at 4500 UTF-8 bytes (端侧性能限制). */
const LOCAL_CHAT_MAX_BYTES: number = 4400

export interface LlmMessage {
  role: string
  content: string
}

/** One round of the multi-round summary conversation. */
export interface RoundPrompt {
  title: string
  prompt: string
}

export interface LlmUsage {
  promptTokens: number
  completionTokens: number
  /** true when the provider did not report usage and the value is a heuristic. */
  estimated: boolean
}

/** Cooperative cancellation handle for streaming requests. */
export interface CancelRef {
  cancelled: boolean
}

export interface ChatOptions {
  /** Override the endpoint base URL (connectivity-test ladder). */
  urlOverride?: string
  /** Override the endpoint model (cross-endpoint fallback). */
  modelOverride?: string
  /** Omit max_tokens entirely (some reasoning models reject the field). */
  omitMaxTokens?: boolean
  /** Task kind for per-task model routing: summary|followup|mindmap|reviewFill|reviewSummary. */
  taskKind?: string
  /** Ask the provider for strict JSON output where the format supports it. */
  jsonMode?: boolean
  /** Streaming cancellation; checked between chunks. */
  cancelRef?: CancelRef
  /** Receives token usage (exact when the provider reports it, else estimated). */
  onUsage?: (usage: LlmUsage) => void
}

/**
 * Streaming filter that removes <think>…</think> reasoning blocks from model
 * output. Chunk-safe: a tag split across two deltas is still recognized
 * because ambiguous tails are held back until resolved.
 */
export class ThinkFilter {
  private buffer: string = ''
  private inside: boolean = false

  /** Feed one raw delta; returns the clean text that may be emitted now. */
  push(chunk: string): string {
    this.buffer += chunk
    let out: string = ''
    while (true) {
      if (!this.inside) {
        const start: number = this.buffer.indexOf('<think>')
        if (start >= 0) {
          out += this.buffer.substring(0, start)
          this.buffer = this.buffer.substring(start + '<think>'.length)
          this.inside = true
          continue
        }
        const hold: number = ThinkFilter.partialSuffixLen(this.buffer, '<think>')
        out += this.buffer.substring(0, this.buffer.length - hold)
        this.buffer = this.buffer.substring(this.buffer.length - hold)
        return out
      }
      const end: number = this.buffer.indexOf('</think>')
      if (end >= 0) {
        this.buffer = this.buffer.substring(end + '</think>'.length)
        this.inside = false
        continue
      }
      const hold2: number = ThinkFilter.partialSuffixLen(this.buffer, '</think>')
      this.buffer = this.buffer.substring(this.buffer.length - hold2)
      return out
    }
  }

  /** At end of stream, release anything held back that is not a real tag. */
  flush(): string {
    if (this.inside) {
      // Unterminated think block — drop the remainder.
      this.buffer = ''
      return ''
    }
    const rest: string = this.buffer
    this.buffer = ''
    return rest
  }

  /** Length of the longest suffix of text that is a prefix of tag. */
  private static partialSuffixLen(text: string, tag: string): number {
    const max: number = Math.min(text.length, tag.length - 1)
    for (let l: number = max; l > 0; l--) {
      if (text.substring(text.length - l) === tag.substring(0, l)) return l
    }
    return 0
  }
}

/** Endpoint resolved once per call: format + url + keys + model + display name. */
class ResolvedEp {
  format: string = 'openai'
  url: string = ''
  keys: Array<string> = []
  model: string = ''
  name: string = ''
}

export class LlmService {
  private static failedKeys: Map<string, number> = new Map()
  private static localQuestionCounter: number = 0

  /** AI source line embedded above generated note content. */
  static sourceLine(): string {
    const model: string = PreferencesUtil.getAiModel()
    return `AI 来源：${model} · ${new Date().toLocaleString()}`
  }

  static noteBlock(heading: string, answer: string, sourceId: string = ''): string {
    const body: string = heading + '\n' + LlmService.sourceLine() + '\n\n' + answer
    const fields: Record<string, Object> = {
      'sourceId': sourceId, 'model': PreferencesUtil.getAiModel(), 'time': Date.now(),
      'length': body.length, 'digest': Sha256Compat.hashSmallStringSync(body)
    }
    return '<!--AI-META:' + JSON.stringify(fields) + '-->\n' + body
  }

  /** Replace only intact summaries. User text can follow the generated
   * block without any delimiter, or be edited inside it. */
  static stripAiSummaries(content: string, history: string[] = []): string {
    const marker: string = '<!--AI-META:'
    const heading: string = '## AI 总结\n'
    let result: string = ''
    let cursor: number = 0
    let start: number = content.indexOf(marker)
    while (start >= 0) {
      const lineEnd: number = content.indexOf('\n', start)
      let end: number = -1
      if (lineEnd > start && content.substring(lineEnd - 3, lineEnd) === '-->' &&
        content.startsWith(heading, lineEnd + 1)) {
        try {
          const meta: Record<string, Object> =
            JSON.parse(content.substring(start + marker.length, lineEnd - 3)) as Record<string, Object>
          const length: Object = meta['length']
          const from: number = lineEnd + 1
          if (typeof length === 'number' && Number.isSafeInteger(length) &&
            length >= heading.length && length <= content.length - from) {
            const body: string = content.substring(from, from + length)
            if (Sha256Compat.hashSmallStringSync(body) === meta['digest']) end = from + length
          } else if (length === undefined && meta['digest'] === undefined &&
            content.startsWith('AI 来源：', from + heading.length)) {
            const sourceEnd: number = content.indexOf('\n', from + heading.length)
            if (sourceEnd > 0 && content.charAt(sourceEnd + 1) === '\n') {
              for (let i: number = 0; i < history.length; i++) {
                if (history[i] && content.startsWith(history[i], sourceEnd + 2)) {
                  end = sourceEnd + 2 + history[i].length
                  break
                }
              }
            }
          }
        } catch (_invalidMetadata) {
          // Unknown or manually edited metadata belongs to the user.
        }
      }
      if (end > start) {
        result += content.substring(cursor, start)
        cursor = end
      }
      start = content.indexOf(marker, end > start ? end : start + marker.length)
    }
    return (result + content.substring(cursor)).trim()
  }

  static activeEndpoint(): Record<string, string> | null {
    return LlmService.endpointById(PreferencesUtil.getActiveAiEndpointId())
  }

  /** Registry endpoint by id; falls back to the first enabled one. */
  private static endpointById(activeId: string, requireEnabled: boolean = true): Record<string, string> | null {
    const raw: string = PreferencesUtil.getAiEndpoints()
    if (raw.length === 0) return null
    try {
      const arr: Array<Object> = JSON.parse(raw) as Array<Object>
      let firstEnabled: Record<string, string> | null = null
      for (let i: number = 0; i < arr.length; i++) {
        const item: Record<string, Object> = arr[i] as Record<string, Object>
        const id: string = (item['id'] as string) ?? ''
        const enabled: string = (item['enabled'] as string) ?? '1'
        if (requireEnabled && enabled !== '1') continue
        const cfg: Record<string, string> = LlmService.toCfg(item)
        if (id === activeId && id.length > 0) return cfg
        if (firstEnabled === null) firstEnabled = cfg
      }
      return firstEnabled
    } catch (_e) {
      return null
    }
  }

  private static toCfg(item: Record<string, Object>): Record<string, string> {
    const cfg: Record<string, string> = {}
    cfg['id'] = (item['id'] as string) ?? ''
    cfg['format'] = (item['format'] as string) ?? 'openai'
    cfg['url'] = (item['url'] as string) ?? ''
    cfg['keys'] = (item['keys'] as string) ?? ''
    cfg['model'] = (item['model'] as string) ?? ''
    cfg['name'] = (item['name'] as string) ?? ''
    return cfg
  }

  /** Routing rule for one task kind from the aiTaskModelMap preference. */
  private static taskRule(taskKind: string): Record<string, string> | null {
    const raw: string = PreferencesUtil.getAiTaskModelMap()
    if (raw.length === 0) return null
    try {
      const map: Record<string, Object> = JSON.parse(raw) as Record<string, Object>
      const entry: Object | undefined = map[taskKind]
      if (entry === undefined || entry === null) return null
      const rec: Record<string, Object> = entry as Record<string, Object>
      return {
        'endpointId': (rec['endpointId'] as string) ?? '',
        'model': (rec['model'] as string) ?? ''
      }
    } catch (_e) {
      return null
    }
  }

  /** Active endpoint, overridden by the per-task routing rule when present. */
  private static endpointForTask(taskKind: string): Record<string, string> | null {
    if (taskKind.length === 0) return LlmService.activeEndpoint()
    const rule: Record<string, string> | null = LlmService.taskRule(taskKind)
    if (rule === null || rule['endpointId'].length === 0) return LlmService.activeEndpoint()
    const cfg: Record<string, string> | null = LlmService.endpointById(rule['endpointId'], false)
    if (cfg === null) return LlmService.activeEndpoint()
    if (rule['model'].length > 0) cfg['model'] = rule['model']
    return cfg
  }

  /** Resolve the endpoint a call should use (task routing + legacy prefs). */
  static resolveEndpoint(taskKind: string = '', urlOverride: string = '',
    modelOverride: string = ''): ResolvedEp | null {
    const cfg: Record<string, string> | null = LlmService.endpointForTask(taskKind)
    const ep: ResolvedEp = new ResolvedEp()
    if (cfg !== null) {
      ep.format = cfg['format'].length > 0 ? cfg['format'] : 'openai'
      ep.url = urlOverride.length > 0 ? urlOverride : cfg['url']
      ep.model = modelOverride.length > 0 ? modelOverride : cfg['model']
      ep.name = cfg['name']
      ep.keys = LlmService.splitKeys(cfg['keys'])
      if (ep.keys.length === 0 && cfg['id'].length > 0) {
        // Key material lives in the asset store, not in the prefs registry.
        ep.keys = LlmService.splitKeys(SecretStore.getEndpointKeys(cfg['id']))
      }
      if (ep.keys.length === 0) ep.keys = LlmService.legacyKeys()
    } else {
      ep.format = PreferencesUtil.getAiFormat()
      ep.url = urlOverride.length > 0 ? urlOverride : PreferencesUtil.getAiEndpointUrl()
      ep.model = modelOverride.length > 0 ? modelOverride : PreferencesUtil.getAiModel()
      ep.keys = LlmService.legacyKeys()
    }
    ep.url = ep.url.replace(new RegExp('/+$'), '')
    if (ep.format === 'local') return ep
    if (ep.url.length === 0) return null
    return ep
  }

  private static splitKeys(raw: string): Array<string> {
    const keys: Array<string> = []
    const parts: Array<string> = raw.split(',')
    for (let i: number = 0; i < parts.length; i++) {
      const k: string = parts[i].trim()
      if (k.length > 0) keys.push(k)
    }
    return keys
  }

  private static legacyKeys(): Array<string> {
    return LlmService.splitKeys(SecretStore.getLegacyKeys())
  }

  /** Kept for compatibility with existing callers that expect the old helpers. */
  private static resolveFormat(): string {
    const ep: ResolvedEp | null = LlmService.resolveEndpoint()
    if (ep !== null) return ep.format
    return PreferencesUtil.getAiFormat()
  }

  private static resolveKeys(): Array<string> {
    const ep: ResolvedEp | null = LlmService.resolveEndpoint()
    if (ep !== null && ep.keys.length > 0) return ep.keys
    return LlmService.legacyKeys()
  }

  /**
   * Unified temperature resolution: the user setting applies to every format.
   * -1 (unset) omits the field everywhere; anthropic clamps to its 0-1 range.
   */
  static resolveTemperature(format: string): number {
    const temp: number = PreferencesUtil.getAiTemperature()
    if (temp < 0) return -1
    const clamped: number = Math.min(2, Math.max(0, temp))
    return format === 'anthropic' ? Math.min(1, clamped) : clamped
  }

  /** Derive the real chat endpoint URL from a base URL + format (for live preview). */
  static previewUrl(format: string, root: string): string {
    const clean: string = root.replace(new RegExp('/+$'), '')
    if (format === 'gemini') {
      return clean + '/models/{模型}:generateContent'
    }
    if (format === 'anthropic') {
      return clean + '/v1/messages'
    }
    if (format === 'ollama') {
      return clean + '/api/chat'
    }
    if (format === 'local') {
      return '系统端侧问答模型（无需服务地址）'
    }
    // openai: identical normalization to the actual request path
    return LlmService.normalizeChatCompletionsUrl(clean)
  }

  /** Port of reference normalizeChatCompletionsUrl (manual parsing, no regex). */
  static normalizeChatCompletionsUrl(apiUrl: string): string {
    let raw: string = apiUrl.trim()
    while (raw.length > 0 && raw.charAt(raw.length - 1) === '/') {
      raw = raw.substring(0, raw.length - 1)
    }
    if (raw.length === 0) return raw
    if (raw.toLowerCase().endsWith('/chat/completions')) return raw
    // versioned ending like /v1, /v2beta -> append /chat/completions
    const lastSlash: number = raw.lastIndexOf('/')
    const lastSeg: string = lastSlash >= 0 ? raw.substring(lastSlash + 1) : raw
    if (lastSeg.length >= 2 && lastSeg.charAt(0) === 'v') {
      let digits: boolean = false
      let ok: boolean = true
      for (let i: number = 1; i < lastSeg.length; i++) {
        const ch: string = lastSeg.charAt(i)
        if (ch >= '0' && ch <= '9') { digits = true; continue }
        ok = false
        break
      }
      if (digits && ok) {
        return raw + '/chat/completions'
      }
    }
    // any /vN/ deeper in the path: cut after it
    const idx: number = raw.toLowerCase().lastIndexOf('/v1/')
    if (idx >= 0) {
      return raw.substring(0, idx + 4) + 'chat/completions'
    }
    return raw + '/v1/chat/completions'
  }

  static isConfigured(): boolean {
    const ep: ResolvedEp | null = LlmService.resolveEndpoint()
    if (ep === null) return false
    if (ep.format === 'local') return true
    return ep.url.length > 0 && ep.model.length > 0 && ep.keys.length > 0
  }

  private static buildBody(messages: Array<LlmMessage>, maxTokens: number,
    omitMaxTokens: boolean, jsonMode: boolean, model: string): string {
    // Mirror the reference provider: assemble a typed payload object and
    // serialize once — manual concatenation produced invalid message arrays.
    const tokens: number = PreferencesUtil.getAiMaxTokensOverride()
    const effTokens: number = tokens > 0 ? tokens : maxTokens
    const payload: Record<string, Object> = {}
    payload['model'] = model
    const arr: Array<Object> = []
    for (let i: number = 0; i < messages.length; i++) {
      const m: Record<string, Object> = {}
      m['role'] = messages[i].role
      m['content'] = messages[i].content
      arr.push(m)
    }
    payload['messages'] = arr
    if (!omitMaxTokens) payload['max_tokens'] = effTokens
    const temp: number = LlmService.resolveTemperature('openai')
    if (temp >= 0) payload['temperature'] = temp
    if (jsonMode) {
      const rf: Record<string, string> = { 'type': 'json_object' }
      payload['response_format'] = rf
    }
    return JSON.stringify(payload)
  }

  /**
   * Format-aware chat: openai-compatible | gemini | anthropic | ollama | local.
   * Key rotation with failure cooldown, 429/5xx backoff, cross-endpoint
   * fallback; throws readable errors.
   */
  static async chat(messages: Array<LlmMessage>, maxTokens: number = 2048,
    opts?: ChatOptions): Promise<string> {
    const options: ChatOptions = opts ?? {}
    const ep: ResolvedEp | null = LlmService.resolveEndpoint(
      options.taskKind ?? '', options.urlOverride ?? '', options.modelOverride ?? '')
    if (ep === null) {
      throw new Error('未配置 AI 服务，请先在设置中完成 AI 服务配置')
    }
    if (ep.format === 'local') {
      return await LlmService.chatViaLocalModel(messages, options, false, (_d: string): void => {})
    }
    if (ep.keys.length === 0) {
      throw new Error('未配置 API Key，请先在设置中完成 AI 服务配置')
    }
    let lastError: string = 'request not attempted'
    const maxSwitch: number = PreferencesUtil.getAiMaxSwitch()
    for (let attempt: number = 0; attempt < Math.min(maxSwitch, ep.keys.length); attempt++) {
      const base: number = PreferencesUtil.getAiKeyCursor()
      let key: string = ep.keys[base % ep.keys.length]
      for (let scan: number = 0; scan < ep.keys.length; scan++) {
        const cand: string = ep.keys[(base + scan) % ep.keys.length]
        const failedAt: number = LlmService.failedKeys.get(cand) ?? 0
        if (Date.now() - failedAt > 300000) {
          key = cand
          PreferencesUtil.setAiKeyCursor((base + scan + 1) % ep.keys.length)
          break
        }
      }
      const req: http.HttpRequest = http.createHttp()
      try {
        const target: LlmTarget = LlmService.buildChatRequest(ep, key, messages, maxTokens, options)
        const response: http.HttpResponse = await req.request(target.url, {
          method: http.RequestMethod.POST,
          header: target.headers,
          extraData: target.body,
          expectDataType: http.HttpDataType.STRING,
          connectTimeout: CONNECT_TIMEOUT,
          readTimeout: READ_TIMEOUT
        })
        const status: number = response.responseCode
        const text: string = response.result as string
        if (status === 429 || status >= 500) {
          // Rate limited / transient: back off before trying the next key so a
          // burst does not burn the whole key pool into cooldown.
          lastError = `HTTP ${status}: ${text.substring(0, 200)}`
          if (status === 429) LlmService.failedKeys.set(key, Date.now())
          hilog.warn(DOMAIN, TAG, `chat retryable: ${lastError}`)
          await LlmService.backoffDelay(attempt, response.header)
          continue
        }
        if (status !== 200) {
          lastError = `HTTP ${status}: ${text.substring(0, 200)}`
          LlmService.failedKeys.set(key, Date.now())
          hilog.warn(DOMAIN, TAG, `chat failed: ${lastError}`)
          hilog.warn(DOMAIN, TAG, `request body: ${target.body.substring(0, 500)}`)
          continue
        }
        LlmService.failedKeys.delete(key)
        const extraUsage: Array<LlmUsage> = []
        const content: string = await LlmService.continueIfTruncated(ep, options, text, messages, maxTokens, extraUsage)
        LlmService.emitUsage(ep.format, text, messages, content, options, extraUsage)
        return content
      } catch (e) {
        lastError = (e as Error).message
        LlmService.failedKeys.set(key, Date.now())
        hilog.error(DOMAIN, TAG, `chat exception: ${lastError}`)
      } finally {
        try {
          req.destroy()
        } catch (_e) {
        }
      }
    }
    // Cross-endpoint routing: fall through the other ENABLED endpoints
    const others: Array<Record<string, string>> = LlmService.otherEnabledEndpoints()
    for (let oi: number = 0; oi < others.length; oi++) {
      const cfg: Record<string, string> = others[oi]
      // Key material lives in the asset store after migration; merge it back.
      let epKeys: Array<string> = LlmService.splitKeys(cfg['keys'])
      if (epKeys.length === 0 && cfg['id'].length > 0) {
        epKeys = LlmService.splitKeys(SecretStore.getEndpointKeys(cfg['id']))
      }
      const firstKey: string = epKeys.length > 0 ? epKeys[0] : ''
      if (cfg['format'] !== 'local' &&
        (firstKey.length === 0 || cfg['url'].length === 0 || cfg['model'].length === 0)) continue
      const fbEp: ResolvedEp = new ResolvedEp()
      fbEp.format = cfg['format']
      fbEp.url = cfg['url']
      fbEp.model = cfg['model']
      fbEp.name = cfg['name']
      fbEp.keys = epKeys
      if (fbEp.format === 'local') {
        try {
          return await LlmService.chatViaLocalModel(messages, options, false, (_d: string): void => {})
        } catch (e) {
          lastError = `${(e as Error).message} @ ${cfg['name']}`
        }
        continue
      }
      const req: http.HttpRequest = http.createHttp()
      try {
        const target: LlmTarget = LlmService.buildChatRequest(fbEp, firstKey, messages, maxTokens, options)
        const response: http.HttpResponse = await req.request(target.url, {
          method: http.RequestMethod.POST,
          header: target.headers,
          extraData: target.body,
          expectDataType: http.HttpDataType.STRING,
          connectTimeout: CONNECT_TIMEOUT,
          readTimeout: READ_TIMEOUT
        })
        const status: number = response.responseCode
        const text: string = response.result as string
        if (status !== 200) {
          lastError = `HTTP ${status} @ ${cfg['name']}: ${text.substring(0, 200)}`
          hilog.warn(DOMAIN, TAG, `endpoint fallback failed: ${lastError}`)
          continue
        }
        const extraUsage: Array<LlmUsage> = []
        const content: string = await LlmService.continueIfTruncated(fbEp, options, text, messages, maxTokens, extraUsage)
        LlmService.emitUsage(fbEp.format, text, messages, content, options, extraUsage)
        return content
      } catch (e) {
        lastError = `${(e as Error).message} @ ${cfg['name']}`
      } finally {
        try {
          req.destroy()
        } catch (_e) {
        }
      }
    }
    throw new Error(lastError)
  }

  /** Other enabled endpoints (excluding the active one), registry order. */
  private static otherEnabledEndpoints(): Array<Record<string, string>> {
    const out: Array<Record<string, string>> = []
    const raw: string = PreferencesUtil.getAiEndpoints()
    if (raw.length === 0) return out
    try {
      const arr: Array<Object> = JSON.parse(raw) as Array<Object>
      const activeId: string = PreferencesUtil.getActiveAiEndpointId()
      for (let i: number = 0; i < arr.length; i++) {
        const item: Record<string, Object> = arr[i] as Record<string, Object>
        const id: string = (item['id'] as string) ?? ''
        if (id === activeId) continue
        if (((item['enabled'] as string) ?? '1') !== '1') continue
        out.push(LlmService.toCfg(item))
      }
    } catch (_e) {
    }
    return out
  }

  /** Honor Retry-After when present, else exponential 1s→2s→4s… capped 8s. */
  private static async backoffDelay(attempt: number, header: Object): Promise<void> {
    let delayMs: number = Math.min(8000, 1000 * Math.pow(2, attempt))
    try {
      const h: Record<string, string> = header as Record<string, string>
      const ra: string = (h['retry-after'] ?? h['Retry-After'] ?? '').toString()
      const secs: number = parseInt(ra, 10)
      if (!isNaN(secs) && secs > 0) delayMs = Math.min(secs * 1000, 15000)
    } catch (_e) {
    }
    await new Promise<void>((resolve: () => void): void => {
      setTimeout((): void => { resolve() }, delayMs)
    })
  }

  /** First key not in cooldown; falls back to keys[0] when all are cooling. */
  private static pickHealthyKey(keys: Array<string>): string {
    for (let i: number = 0; i < keys.length; i++) {
      const failedAt: number = LlmService.failedKeys.get(keys[i]) ?? 0
      if (Date.now() - failedAt > 300000) return keys[i]
    }
    return keys.length > 0 ? keys[0] : ''
  }

  private static buildChatRequest(ep: ResolvedEp, key: string,
    messages: Array<LlmMessage>, maxTokens: number, options: ChatOptions): LlmTarget {
    const root: string = LlmService.normalizeChatCompletionsUrl(ep.url)
    const model: string = ep.model
    const target: LlmTarget = new LlmTarget()
    const omit: boolean = options.omitMaxTokens ?? false
    const jsonMode: boolean = options.jsonMode ?? false
    if (ep.format === 'gemini') {
      target.url = `${root}/models/${model}:generateContent?key=${key}`
      target.headers['Content-Type'] = 'application/json'
      let contents: string = ''
      let system: string = ''
      for (let i: number = 0; i < messages.length; i++) {
        if (messages[i].role === 'system') {
          system = messages[i].content
          continue
        }
        if (contents.length > 0) contents += ','
        contents += `{"role":"${messages[i].role === 'assistant' ? 'model' : 'user'}","parts":[{"text":${JSON.stringify(messages[i].content)}}]}`
      }
      let body: string = `{"contents":[${contents}]`
      if (system.length > 0) body += `,"systemInstruction":{"parts":[{"text":${JSON.stringify(system)}}]}`
      const temp: number = LlmService.resolveTemperature('gemini')
      let genCfg: string = `{"maxOutputTokens":${maxTokens}`
      if (temp >= 0) genCfg += `,"temperature":${temp}`
      if (jsonMode) genCfg += `,"responseMimeType":"application/json"`
      genCfg += '}'
      body += `,"generationConfig":${genCfg}`
      target.body = body
    } else if (ep.format === 'anthropic') {
      target.url = `${root}/v1/messages`
      target.headers['Content-Type'] = 'application/json'
      target.headers['x-api-key'] = key
      target.headers['anthropic-version'] = '2023-06-01'
      let msgs: string = ''
      let system: string = ''
      for (let i: number = 0; i < messages.length; i++) {
        if (messages[i].role === 'system') {
          system = messages[i].content
          continue
        }
        if (msgs.length > 0) msgs += ','
        msgs += `{"role":"${messages[i].role}","content":${JSON.stringify(messages[i].content)}}`
      }
      let body: string = `{"model":"${model}","max_tokens":${maxTokens},"messages":[${msgs}]`
      if (system.length > 0) body += `,"system":${JSON.stringify(system)}`
      const temp: number = LlmService.resolveTemperature('anthropic')
      if (temp >= 0) body += `,"temperature":${temp}`
      target.body = body + '}'
    } else if (ep.format === 'ollama') {
      target.url = `${root}/api/chat`
      target.headers['Content-Type'] = 'application/json'
      let msgs: string = ''
      for (let i: number = 0; i < messages.length; i++) {
        if (msgs.length > 0) msgs += ','
        msgs += `{"role":"${messages[i].role}","content":${JSON.stringify(messages[i].content)}}`
      }
      const temp: number = LlmService.resolveTemperature('ollama')
      let opts: string = ''
      if (temp >= 0) opts = `,"options":{"temperature":${temp}}`
      const jsonField: string = jsonMode ? ',"format":"json"' : ''
      target.body = `{"model":"${model}","messages":[${msgs}],"stream":false${opts}${jsonField}}`
    } else {
      target.url = root
      target.headers['Content-Type'] = 'application/json'
      target.headers['Authorization'] = 'Bearer ' + key
      if (root.indexOf('openrouter') >= 0) {
        // OpenRouter recommends attribution headers; some gateways require them
        target.headers['HTTP-Referer'] = 'https://citeora.cn'
        target.headers['X-Title'] = 'Citeora'
      }
      target.body = LlmService.buildBody(messages, maxTokens, omit, jsonMode, model)
    }
    return target
  }

  private static parseChatResponse(format: string, body: string): string {
    const parsed: Record<string, Object> = JSON.parse(body) as Record<string, Object>
    if (format === 'gemini') {
      const candidates: Array<Object> = parsed['candidates'] as Array<Object>
      if (candidates === undefined || candidates.length === 0) throw new Error('响应中没有 candidates')
      const first: Record<string, Object> = candidates[0] as Record<string, Object>
      const content: Record<string, Object> = first['content'] as Record<string, Object>
      const parts: Array<Object> = content['parts'] as Array<Object>
      let out: string = ''
      for (let i: number = 0; i < parts.length; i++) {
        const part: Record<string, Object> = parts[i] as Record<string, Object>
        out += (part['text'] as string) ?? ''
      }
      return LlmService.clean(out)
    }
    if (format === 'anthropic') {
      const blocks: Array<Object> = parsed['content'] as Array<Object>
      let out: string = ''
      for (let i: number = 0; i < blocks.length; i++) {
        const block: Record<string, Object> = blocks[i] as Record<string, Object>
        if ((block['type'] as string) === 'text') {
          out += (block['text'] as string) ?? ''
        }
      }
      return LlmService.clean(out)
    }
    if (format === 'ollama') {
      const message: Record<string, Object> = parsed['message'] as Record<string, Object>
      return LlmService.clean((message['content'] as string) ?? '')
    }
    const choices: Array<Object> = parsed['choices'] as Array<Object>
    if (choices === undefined || choices.length === 0) {
      throw new Error('响应中没有 choices')
    }
    const first: Record<string, Object> = choices[0] as Record<string, Object>
    const message: Record<string, Object> = first['message'] as Record<string, Object>
    return LlmService.clean((message['content'] as string) ?? '')
  }

  private static clean(text: string): string {
    return text.replace(new RegExp('<think>[\\s\\S]*?</think>', 'g'), '').trim()
  }

  /** Exact provider usage when reported; null otherwise. */
  private static extractUsage(format: string, body: string): LlmUsage | null {
    try {
      const parsed: Record<string, Object> = JSON.parse(body) as Record<string, Object>
      if (format === 'openai') {
        const usage: Record<string, Object> | undefined = parsed['usage'] as Record<string, Object>
        if (usage !== undefined && usage !== null) {
          return LlmService.usageOf(usage['prompt_tokens'], usage['completion_tokens'], false)
        }
      } else if (format === 'anthropic') {
        const usage: Record<string, Object> | undefined = parsed['usage'] as Record<string, Object>
        if (usage !== undefined && usage !== null) {
          return LlmService.usageOf(usage['input_tokens'], usage['output_tokens'], false)
        }
      } else if (format === 'gemini') {
        const usage: Record<string, Object> | undefined = parsed['usageMetadata'] as Record<string, Object>
        if (usage !== undefined && usage !== null) {
          return LlmService.usageOf(usage['promptTokenCount'], usage['candidatesTokenCount'], false)
        }
      } else if (format === 'ollama') {
        return LlmService.usageOf(parsed['prompt_eval_count'], parsed['eval_count'], false)
      }
    } catch (_e) {
    }
    return null
  }

  private static usageOf(prompt: Object | undefined, completion: Object | undefined,
    estimated: boolean): LlmUsage {
    const p: number = typeof prompt === 'number' ? prompt as number : 0
    const c: number = typeof completion === 'number' ? completion as number : 0
    const usage: LlmUsage = { promptTokens: p, completionTokens: c, estimated: estimated }
    return usage
  }

  /** Heuristic when the provider does not report usage (~2 chars per token). */
  private static estimateUsage(messages: Array<LlmMessage>, completion: string): LlmUsage {
    let promptChars: number = 0
    for (let i: number = 0; i < messages.length; i++) {
      promptChars += messages[i].content.length
    }
    return LlmService.usageOf(Math.ceil(promptChars / 2), Math.ceil(completion.length / 2), true)
  }

  /**
   * Report usage to the caller. `extraUsage` carries the usage of automatic
   * continuation rounds so a continued answer is not under-counted.
   */
  private static emitUsage(format: string, body: string, messages: Array<LlmMessage>,
    content: string, options: ChatOptions, extraUsage: Array<LlmUsage> = []): void {
    if (options.onUsage === undefined || options.onUsage === null) return
    let prompt: number = 0
    let completion: number = 0
    let exact: boolean = false
    const first: LlmUsage | null = LlmService.extractUsage(format, body)
    if (first !== null) {
      prompt += first.promptTokens
      completion += first.completionTokens
      exact = true
    }
    for (let i: number = 0; i < extraUsage.length; i++) {
      prompt += extraUsage[i].promptTokens
      completion += extraUsage[i].completionTokens
      if (!extraUsage[i].estimated) exact = true
    }
    if (!exact) {
      options.onUsage(LlmService.estimateUsage(messages, content))
    } else {
      const merged: LlmUsage = { promptTokens: prompt, completionTokens: completion, estimated: false }
      options.onUsage(merged)
    }
  }

  // ---------- 端侧问答模型（localChatModel，仅鸿蒙 PC/2in1） ----------

  /** Flatten a message array into one localChatModel question string. */
  private static localQuestion(messages: Array<LlmMessage>): string {
    let text: string = ''
    for (let i: number = 0; i < messages.length; i++) {
      const m: LlmMessage = messages[i]
      if (m.role === 'system') {
        text += '[指令] ' + m.content + '\n\n'
      } else if (m.role === 'assistant') {
        text += '[此前回答] ' + m.content + '\n\n'
      } else {
        text += m.content + '\n\n'
      }
    }
    return text.trim()
  }

  private static utf8Length(text: string): number {
    let bytes: number = 0
    for (let i: number = 0; i < text.length; i++) {
      const code: number = text.charCodeAt(i)
      if (code < 0x80) bytes += 1
      else if (code < 0x800) bytes += 2
      else if (code >= 0xD800 && code <= 0xDBFF) { bytes += 4; i++ }
      else bytes += 3
    }
    return bytes
  }

  /** Byte width of the UTF-8 encoding of the char at index i (-1 pair = 2). */
  private static charWidth(text: string, i: number): number {
    const code: number = text.charCodeAt(i)
    if (code >= 0xD800 && code <= 0xDBFF) return 4
    if (code < 0x80) return 1
    if (code < 0x800) return 2
    return 3
  }

  /** Largest char index whose byte prefix stays within byteLimit. */
  private static charIndexForBytes(text: string, byteLimit: number): number {
    let bytes: number = 0
    let i: number = 0
    while (i < text.length) {
      const w: number = LlmService.charWidth(text, i)
      if (bytes + w > byteLimit) break
      bytes += w
      i += w === 4 ? 2 : 1
    }
    return i
  }

  /**
   * Truncate to maxBytes keeping BOTH ends: the head carries the system
   * instructions, the tail carries the actual question. Tail-only truncation
   * would discard exactly the part the model must answer.
   */
  private static truncateMiddleUtf8(text: string, maxBytes: number): string {
    const total: number = LlmService.utf8Length(text)
    if (total <= maxBytes) return text
    const note: string = '\n…（中段内容过长已截断）\n'
    const budget: number = maxBytes - LlmService.utf8Length(note)
    if (budget <= 200) return text.substring(0, 100)
    const headBytes: number = Math.floor(budget * 0.3)
    const tailBytes: number = budget - headBytes
    const headEnd: number = LlmService.charIndexForBytes(text, headBytes)
    const tailStart: number = LlmService.charIndexForBytes(text, total - tailBytes)
    return text.substring(0, headEnd) + note + text.substring(tailStart)
  }

  private static nextLocalQuestionId(): number {
    LlmService.localQuestionCounter = (LlmService.localQuestionCounter + 1) % 65536
    return LlmService.localQuestionCounter
  }

  private static localErrorCode(e: Object): number {
    try {
      const rec: Record<string, Object> = e as Record<string, Object>
      const v: Object | undefined = rec['code']
      if (typeof v === 'number') return v as number
      if (typeof v === 'string') {
        const parsed: number = parseInt(v as string, 10)
        if (!isNaN(parsed)) return parsed
      }
    } catch (_e) {
    }
    return 0
  }

  /** Map localChatModel error codes to actionable Chinese messages. */
  static mapLocalChatError(e: Object): string {
    const code: number = LlmService.localErrorCode(e)
    if (code === 801) return '当前设备不支持端侧问答模型（仅鸿蒙 PC/2in1 设备支持）'
    if (code === 1021900002) {
      return '端侧问答模型加载失败：请确认已在 设置 > 系统 > 本地AI模型管理 下载默认模型；' +
        '该能力需应用通过端侧模型白名单申请（华为开发者联盟提单）'
    }
    if (code === 1021900001) return '端侧问答模型调用超时，请稍后重试'
    if (code === 1021900003) return '端侧问答模型请求失败，请稍后重试'
    if (code === 1021900004) return '端侧问答模型繁忙，请稍后重试'
    if (code === 1021900005) return '问题内容超出端侧模型限制，请缩短后重试'
    const msg: string = (e as Error).message ?? ''
    return `端侧模型调用失败(${code}): ${msg}`
  }

  /**
   * Chat through the system on-device model (Qwen2.5-7B-Instruct via
   * 本地AI模型管理). Whitelisted enterprise apps on HarmonyOS 6 PC/2in1 only.
   */
  private static async chatViaLocalModel(messages: Array<LlmMessage>, options: ChatOptions,
    stream: boolean, onDelta: (delta: string) => void): Promise<string> {
    // Syscap guard: the local chat model only exists on PC/2in1 devices.
    if (!canIUse('SystemCapability.DataAugmentation.LocalChatModel')) {
      throw new Error('当前设备不支持端侧问答模型（仅鸿蒙 PC/2in1 设备支持）')
    }
    const question: string = LlmService.truncateMiddleUtf8(
      LlmService.localQuestion(messages), LOCAL_CHAT_MAX_BYTES)
    let ready: boolean = false
    try {
      // @SuppressWarnings syscap — PC/2in1 only, guarded by canIUse above
      ready = await localChatModel.init()
    } catch (e) {
      throw new Error(LlmService.mapLocalChatError(e as Object))
    }
    if (!ready) {
      throw new Error('端侧问答模型不可用：请在 设置 > 系统 > 本地AI模型管理 下载默认模型' +
        '（需鸿蒙 PC/2in1 设备，且应用已通过端侧模型能力申请）')
    }
    const info: localChatModel.QuestionInfo = {
      questionId: LlmService.nextLocalQuestionId(),
      content: question
    }
    const config: localChatModel.Config = { isStream: stream }
    const filter: ThinkFilter = new ThinkFilter()
    return await new Promise<string>((resolve: (v: string) => void, reject: (e: Error) => void): void => {
      let acc: string = ''
      try {
        // @SuppressWarnings syscap — PC/2in1 only, guarded by canIUse above
        const task: Promise<void> = localChatModel.chat(info, config,
          async (err: BusinessError, ans: localChatModel.Answer): Promise<void> => {
            if (!canIUse('SystemCapability.DataAugmentation.LocalChatModel')) {
              reject(new Error('当前设备不支持端侧问答模型（仅鸿蒙 PC/2in1 设备支持）'))
              return
            }
            if (err) {
              reject(new Error(LlmService.mapLocalChatError(err as Object)))
              return
            }
            // @SuppressWarnings syscap — PC/2in1 only, guarded by canIUse above
            if (ans !== undefined && ans !== null && ans.content.length > 0) {
              // @SuppressWarnings syscap — PC/2in1 only, guarded by canIUse above
              const piece: string = filter.push(ans.content)
              const cancelled: boolean = (options.cancelRef !== undefined && options.cancelRef !== null) ?
                options.cancelRef.cancelled : false
              if (stream && piece.length > 0 && !cancelled) {
                onDelta(piece)
              }
              acc += piece
            }
            // @SuppressWarnings syscap — PC/2in1 only, guarded by canIUse above
            if (ans !== undefined && ans !== null && ans.isFinished) {
              acc += filter.flush()
              resolve(acc)
            }
          })
        task.catch((e: Error): void => {
          reject(new Error(LlmService.mapLocalChatError(e as Object)))
        })
      } catch (e) {
        reject(new Error(LlmService.mapLocalChatError(e as Object)))
      }
    }).then((content: string): string => {
      if (options.onUsage !== undefined && options.onUsage !== null) {
        options.onUsage(LlmService.estimateUsage(messages, content))
      }
      return content
    })
  }

  // ---------- prompts ----------

  static builtinSummaryPrompt(): string {
    return '你是资深的学术文献精读助手，为研究者生成可直接归档的中文精读笔记。' +
      '严格依据 <Paper> 中的原文，不得编造；原文未提及的维度写「原文未提及」。' +
      '专业术语首次出现保留英文原文；关键数值、指标、公式原样保留，公式用 $...$ 包裹；重要结论标注原文小节号（如 §3.2）。' +
      '\n按以下结构输出 Markdown（总长 600-900 字）：' +
      '\n## 一句话核心结论\n不超过 40 字，点明这篇论文最核心的贡献。' +
      '\n## 研究问题与动机\n解决什么问题（Gap）、为什么重要、现有方法的不足。' +
      '\n## 方法与创新\n核心思路、技术路线、相对已有方法的关键差异。' +
      '\n## 实验与证据\n数据集/设置、对比基线、关键指标与具体数值（逐项列出，不得笼统）。' +
      '\n## 结论、局限与可复现性\n主要结论；局限或威胁有效性的因素；代码/数据是否开源。' +
      '\n## 对后续研究的启示\n可借鉴的方法点、值得追问的问题（2-3 条）。' +
      '\n## 关键术语\n3-6 个术语的英文原文与一句话解释。' +
      '\n每个小节标题独占一行；不要输出结构之外的任何开场白、结束语或免责声明。'
  }

  /** Built-in mindmap outline template. */
  static builtinMindmapPrompt(): string {
    return '你是学术文献助手。只输出一份 Markdown 层级大纲（用 #/##/### 和 - 列表），' +
      '表示这篇文献的思维导图：中心主题为一级标题，分支为二级标题，要点为列表。' +
      '不要输出代码块标记、不要任何解释。'
  }

  /**
   * Input budget: papers longer than this are head-truncated with an explicit
   * notice so the model knows it is seeing a partial text.
   */
  static applyInputBudget(meta: string, budgetChars: number = 30000): string {
    if (meta.length <= budgetChars) return meta
    const head: string = meta.substring(0, budgetChars)
    return head + '\n…（全文过长，以上为截断内容，请基于可见部分回答并注明局限）'
  }

  /** Build the one-shot summary prompt for an article. */
  static buildSummaryMessages(title: string, meta: string): Array<LlmMessage> {
    const custom: string = PreferencesUtil.getAiSummaryPrompt()
    const userPrompt: string = custom.length > 0 ? custom : LlmService.builtinSummaryPrompt()
    const messages: Array<LlmMessage> = []
    messages.push({ role: 'system', content: 'You are a helpful academic assistant. 如果有公式，应该用$内联公式$和$$行间公式$$格式。' })
    messages.push({
      role: 'user',
      content: userPrompt + '\n<Paper>\n标题：' + title + '\n' + LlmService.applyInputBudget(meta) + '\n</Paper>'
    })
    return messages
  }

  /** Built-in four-round deep-reading template (reference multi-round prompts). */
  static builtinRoundPrompts(): Array<RoundPrompt> {
    const rounds: Array<RoundPrompt> = []
    rounds.push({
      title: '研究背景与问题',
      prompt: '请围绕论文的研究背景与问题展开深入分析，具体包括：' +
        '1）研究背景：论文所属领域的发展现状与趋势；' +
        '2）研究问题：论文要解决的核心问题及其重要性；' +
        '3）现有不足：已有方法存在的局限与瓶颈；' +
        '4）研究动机：作者为何选择这一问题切入。'
    })
    rounds.push({
      title: '研究方法与技术',
      prompt: '请围绕论文的研究方法与技术展开深入分析，具体包括：' +
        '1）核心思路：方法的整体框架与关键洞察；' +
        '2）技术路线：主要模块、算法或模型结构（公式用 $...$ 包裹）；' +
        '3）创新点：相对已有方法的关键差异；' +
        '4）实现细节：值得注意的工程或理论处理。'
    })
    rounds.push({
      title: '实验设计与结果',
      prompt: '请围绕论文的实验设计与结果展开深入分析，具体包括：' +
        '1）实验设置：数据集、评价指标与对比基线；' +
        '2）主要结果：关键数值结论（逐项列出，标注小节号）；' +
        '3）消融分析：各组件的贡献；' +
        '4）结果解读：结果支持了哪些结论。'
    })
    rounds.push({
      title: '结论与展望',
      prompt: '请围绕论文的结论与展望展开深入分析，具体包括：' +
        '1）主要研究结论：总结论文的主要发现和贡献；' +
        '2）研究局限性：指出研究存在的不足和局限；' +
        '3）未来研究方向：提出后续研究的建议和展望；' +
        '4）实际应用价值：分析研究成果的应用前景；' +
        '5）个人思考：对论文的看法和启发。'
    })
    return rounds
  }

  /** Effective multi-round prompts: user-customized JSON or built-in. */
  static getRoundPrompts(): Array<RoundPrompt> {
    const raw: string = PreferencesUtil.getAiRoundPrompts()
    if (raw.length > 0) {
      try {
        const parsed: Array<Object> = JSON.parse(raw) as Array<Object>
        const rounds: Array<RoundPrompt> = []
        for (let i: number = 0; i < parsed.length; i++) {
          const item: Record<string, Object> = parsed[i] as Record<string, Object>
          const t: string = (item['title'] as string) ?? ''
          const p: string = (item['prompt'] as string) ?? ''
          if (t.length > 0 && p.length > 0) {
            rounds.push({ title: t, prompt: p })
          }
        }
        if (rounds.length > 0) {
          return rounds
        }
      } catch (_e) {
      }
    }
    return LlmService.builtinRoundPrompts()
  }

  /** Build the prompt for one multi-round conversation turn. */
  static buildRoundMessages(title: string, meta: string, round: RoundPrompt): Array<LlmMessage> {
    const messages: Array<LlmMessage> = []
    messages.push({ role: 'system', content: 'You are a helpful academic assistant. 如果有公式，应该用$内联公式$和$$行间公式$$格式。' })
    messages.push({
      role: 'user',
      content: round.prompt + '\n<Paper>\n标题：' + title + '\n' + LlmService.applyInputBudget(meta) + '\n</Paper>'
    })
    return messages
  }

  /** Prompt that folds all round answers into one overall summary. */
  static buildRoundFoldMessages(roundAnswers: string): Array<LlmMessage> {
    const messages: Array<LlmMessage> = []
    messages.push({
      role: 'system',
      content: 'You are a helpful academic assistant. 如果有公式，应该用$内联公式$和$$行间公式$$格式。'
    })
    messages.push({
      role: 'user',
      content: '以下是对同一篇论文按维度分轮次的分析记录。请在保留关键信息与原文数值的基础上，' +
        '去重合并为一份结构连贯的整体总结（Markdown，使用二级标题分节），不要逐轮罗列：\n' +
        LlmService.applyInputBudget(roundAnswers)
    })
    return messages
  }

  /** Built-in literature-review Markdown table template. */
  static builtinReviewTableTemplate(): string {
    return '| 文献信息项 | 内容 |\n' +
      '| --- | --- |\n' +
      '| 标题 | |\n' +
      '| 作者 | |\n' +
      '| 年份 | |\n' +
      '| 期刊/会议 | |\n' +
      '| 研究领域 | |\n' +
      '| 研究问题 | |\n' +
      '| 核心方法 | |\n' +
      '| 数据集/实验设置 | |\n' +
      '| 主要结果（含数值） | |\n' +
      '| 结论与局限 | |'
  }

  /** Field names of a review table template, in row order. */
  static reviewTemplateFields(tableTemplate: string): Array<string> {
    const fields: Array<string> = []
    const lines: Array<string> = tableTemplate.split('\n')
    for (let i: number = 0; i < lines.length; i++) {
      const line: string = lines[i].trim()
      if (!line.startsWith('|')) continue
      const cells: Array<string> = line.split('|')
      if (cells.length < 3) continue
      const field: string = cells[1].trim()
      if (field.length === 0 || field === '文献信息项' || /^-+$/.test(field)) continue
      fields.push(field)
    }
    return fields
  }

  static builtinReviewFillPrompt(): string {
    return '你是学术文献信息提取助手。请从论文原文中提取信息，只输出一个 JSON 对象，不要输出其他内容。' +
      '格式：{"items": [{"field": "字段名", "value": "提取内容"}]}，字段依次为：${fields}。' +
      '要求：严格依据原文，不得编造；原文未提及的项 value 填「未提及」；数值、术语、方法名保持原文。'
  }

  static builtinReviewSummaryPrompt(): string {
    return '你是文献综述撰写助手。下面给出若干篇文献的信息表，每篇以编号 [n] 标注。请撰写一篇结构化的中文文献综述，' +
      '按以下五部分组织：\n' +
      '## 研究背景与主题\n## 方法分类与对比\n## 实验与结果分析\n## 挑战与局限\n## 未来研究方向\n' +
      '要求：涉及具体文献处标注对应编号（如 [1]、[3]）；对比不同方法的异同；指出共性不足与趋势；' +
      '公式用 $...$ 包裹；不要编造表格中没有的信息。'
  }

  /** Per-paper table extraction messages (${fields}/${tableTemplate} substituted). */
  static buildReviewFillMessages(title: string, meta: string): Array<LlmMessage> {
    const custom: string = PreferencesUtil.getAiReviewFillPrompt()
    const tpl: string = PreferencesUtil.getAiReviewTableTemplate()
    const table: string = tpl.length > 0 ? tpl : LlmService.builtinReviewTableTemplate()
    const fields: Array<string> = LlmService.reviewTemplateFields(table)
    let fieldsText: string = ''
    for (let i: number = 0; i < fields.length; i++) {
      fieldsText += (i > 0 ? '、' : '') + fields[i]
    }
    let prompt: string = (custom.length > 0 ? custom : LlmService.builtinReviewFillPrompt())
      .replace(new RegExp('\\$\\{tableTemplate\\}', 'g'), table)
      .replace(new RegExp('\\$\\{fields\\}', 'g'), fieldsText)
    const messages: Array<LlmMessage> = []
    messages.push({ role: 'system', content: 'You are a helpful academic assistant. You must output strict JSON.' })
    messages.push({
      role: 'user',
      content: prompt + '\n<Paper>\n标题：' + title + '\n' + LlmService.applyInputBudget(meta) + '\n</Paper>'
    })
    return messages
  }

  /** Final review messages over numbered per-paper tables. */
  static buildReviewSummaryMessages(numberedTables: string): Array<LlmMessage> {
    const custom: string = PreferencesUtil.getAiReviewSummaryPrompt()
    const prompt: string = custom.length > 0 ? custom : LlmService.builtinReviewSummaryPrompt()
    const messages: Array<LlmMessage> = []
    messages.push({ role: 'system', content: 'You are a helpful academic assistant. 如果有公式，应该用$内联公式$和$$行间公式$$格式。' })
    messages.push({
      role: 'user',
      content: prompt + '\n\n以下是各文献的信息表：\n' + LlmService.applyInputBudget(numberedTables, 60000)
    })
    return messages
  }

  /**
   * Convert a strict-JSON review fill answer ({"items":[{field,value}]}) back
   * into the Markdown table the rest of the pipeline expects. Falls back to
   * the raw text when parsing fails.
   */
  static parseReviewTableJson(content: string, tableTemplate: string): string {
    let text: string = content.trim()
    const fence: number = text.indexOf('```')
    if (fence >= 0) {
      const start: number = text.indexOf('\n', fence)
      const end: number = text.lastIndexOf('```')
      if (start >= 0 && end > start) text = text.substring(start + 1, end).trim()
    }
    const objStart: number = text.indexOf('{')
    const objEnd: number = text.lastIndexOf('}')
    if (objStart < 0 || objEnd <= objStart) return content
    try {
      const parsed: Record<string, Object> = JSON.parse(text.substring(objStart, objEnd + 1)) as Record<string, Object>
      const items: Array<Object> = parsed['items'] as Array<Object>
      if (items === undefined || items === null || items.length === 0) return content
      const values: Map<string, string> = new Map<string, string>()
      for (let i: number = 0; i < items.length; i++) {
        const item: Record<string, Object> = items[i] as Record<string, Object>
        const field: string = (item['field'] as string) ?? ''
        const value: string = (item['value'] as string) ?? ''
        if (field.length > 0) values.set(field, value)
      }
      const fields: Array<string> = LlmService.reviewTemplateFields(tableTemplate)
      let out: string = '| 文献信息项 | 内容 |\n| --- | --- |\n'
      let filled: number = 0
      for (let i: number = 0; i < fields.length; i++) {
        const value: string = values.get(fields[i]) ?? '未提及'
        if (value !== '未提及') filled++
        out += `| ${fields[i]} | ${value.replace(new RegExp('\\|', 'g'), '/')} |\n`
      }
      return filled > 0 ? out : content
    } catch (_e) {
      return content
    }
  }

  // ---------- model listing / connectivity ----------

  /** Model list per format: openai /models, gemini /models, ollama /api/tags. */
  static async listModels(): Promise<Array<string>> {
    const format: string = LlmService.resolveFormat()
    if (format === 'local') {
      return ['Qwen25-7B-Instruct（系统端侧模型）']
    }
    const ep: ResolvedEp | null = LlmService.resolveEndpoint()
    const root: string = ep !== null ? ep.url : ''
    const key: string = LlmService.resolveKeys().length > 0 ? LlmService.resolveKeys()[0] : ''
    let url: string = root + '/models'
    const req: http.HttpRequest = http.createHttp()
    try {
      const headers: Record<string, string> = {}
      if (format === 'ollama') {
        url = root + '/api/tags'
      }
      if (format === 'gemini') {
        url = `${root}/models?key=${key}`
      } else if (format === 'anthropic') {
        headers['x-api-key'] = key
        headers['anthropic-version'] = '2023-06-01'
      } else {
        headers['Authorization'] = 'Bearer ' + key
        if (format === 'openai' && !root.endsWith('/v1')) {
          url = root + '/v1/models'
        }
      }
      let response: http.HttpResponse
      try {
        response = await req.request(url, {
          method: http.RequestMethod.GET,
          header: headers,
          expectDataType: http.HttpDataType.STRING,
          connectTimeout: CONNECT_TIMEOUT,
          readTimeout: 30000
        })
      } catch (reqError) {
        throw new Error((reqError as Error).message + ' @ ' + url)
      }
      if (response.responseCode !== 200) {
        throw new Error(`HTTP ${response.responseCode} @ ${url}`)
      }
      const parsed: Record<string, Object> = JSON.parse(response.result as string) as Record<string, Object>
      const ids: Array<string> = []
      let arr: Array<Object> = parsed['data'] as Array<Object>
      if (arr === undefined || arr === null) {
        arr = parsed['models'] as Array<Object>
      }
      if (arr !== undefined && arr !== null) {
        for (let i: number = 0; i < arr.length; i++) {
          const item: Record<string, Object> = arr[i] as Record<string, Object>
          let id: string = (item['id'] as string) ?? (item['name'] as string) ?? ''
          if (id.startsWith('models/')) id = id.substring(7)
          const lower: string = id.toLowerCase()
          // Skip non-chat models: safety classifiers, embedders, rerankers
          if (lower.indexOf('safety') >= 0 || lower.indexOf('moderation') >= 0 ||
            lower.indexOf('guard') >= 0 || lower.indexOf('embed') >= 0 ||
            lower.indexOf('rerank') >= 0) {
            continue
          }
          if (id.length > 0) ids.push(id)
        }
      }
      return ids
    } finally {
      try {
        req.destroy()
      } catch (_e) {
      }
    }
  }

  /** Model list for a specific endpoint (used by the settings dialog). */
  static listModelsFor(format: string, root: string, key: string): Promise<Array<string>> {
    if (format === 'local') {
      const local: Array<string> = ['Qwen25-7B-Instruct（系统端侧模型）']
      return Promise.resolve(local)
    }
    // Normalize: strip trailing slash and a mistakenly appended /chat/completions
    let base: string = root.replace(new RegExp('/+$'), '')
    if (base.endsWith('/chat/completions')) {
      base = base.substring(0, base.length - '/chat/completions'.length)
    }
    const candidates: Array<string> = []
    if (format === 'ollama') {
      candidates.push(base + '/api/tags')
    } else if (format === 'gemini') {
      candidates.push(`${base}/models?key=${key}`)
    } else {
      candidates.push(base + '/models')
      if (!base.endsWith('/v1')) {
        candidates.push(base + '/v1/models')
      }
      if (format === 'anthropic') {
        candidates.push(base + '/v1/models')
      }
    }
    const keyHeaders: Record<string, string> = {}
    if (format === 'anthropic') {
      keyHeaders['x-api-key'] = key
      keyHeaders['anthropic-version'] = '2023-06-01'
    } else {
      keyHeaders['Authorization'] = 'Bearer ' + key
    }
    let lastError: string = ''
    const tryNext = (idx: number): Promise<Array<string>> => {
      if (idx >= candidates.length) {
        return Promise.reject(new Error(lastError))
      }
      const url: string = candidates[idx]
      const req: http.HttpRequest = http.createHttp()
      return req.request(url, {
        method: http.RequestMethod.GET,
        header: keyHeaders,
        expectDataType: http.HttpDataType.STRING,
        connectTimeout: CONNECT_TIMEOUT,
        readTimeout: 30000
      }).then((response: http.HttpResponse): Array<string> => {
        try {
          req.destroy()
        } catch (_e) {
        }
        if (response.responseCode !== 200) {
          lastError = `HTTP ${response.responseCode} @ ${url}`
          return []
        }
        const parsed: Record<string, Object> = JSON.parse(response.result as string) as Record<string, Object>
        const ids: Array<string> = []
        let arr: Array<Object> = parsed['data'] as Array<Object>
        if (arr === undefined || arr === null) {
          arr = parsed['models'] as Array<Object>
        }
        if (arr !== undefined && arr !== null) {
          for (let i2: number = 0; i2 < arr.length; i2++) {
            const item: Record<string, Object> = arr[i2] as Record<string, Object>
            let id: string = (item['id'] as string) ?? (item['name'] as string) ?? ''
            if (id.startsWith('models/')) id = id.substring(7)
            if (id.length > 0) ids.push(id)
          }
        }
        if (ids.length === 0) {
          lastError = `no models in response @ ${url}`
          return []
        }
        return ids
      }).catch((e: Error): Array<string> => {
        try {
          req.destroy()
        } catch (_e2) {
        }
        lastError = `${e.message} @ ${url}`
        return []
      }).then((ids: Array<string>): Promise<Array<string>> => {
        if (ids.length > 0) return Promise.resolve(ids)
        return tryNext(idx + 1)
      })
    }
    return tryNext(0)
  }

  /**
   * max_tokens truncation auto-continuation (mirrors reference llmService).
   * Only for openai-compatible responses where finish_reason is observable:
   * on 'length', ask the model to continue from the tail and dedup overlap.
   */
  private static async continueIfTruncated(ep: ResolvedEp, options: ChatOptions, body: string,
    messages: Array<LlmMessage>, maxTokens: number, extraUsage: Array<LlmUsage>): Promise<string> {
    const format: string = ep.format
    let content: string = LlmService.parseChatResponse(format, body)
    if (format !== 'openai') {
      return content
    }
    let finishReason: string = ''
    try {
      const parsed: Record<string, Object> = JSON.parse(body) as Record<string, Object>
      const choices: Array<Object> = parsed['choices'] as Array<Object>
      if (choices !== undefined && choices.length > 0) {
        const first: Record<string, Object> = choices[0] as Record<string, Object>
        finishReason = (first['finish_reason'] as string) ?? ''
      }
    } catch (_e) {
      return content
    }
    let rounds: number = 0
    while (finishReason === 'length' && rounds < 2) {
      rounds++
      const tail: string = content.length > 4000 ? content.substring(content.length - 4000) : content
      const contMessages: Array<LlmMessage> = []
      for (let i: number = 0; i < messages.length; i++) {
        contMessages.push(messages[i])
      }
      contMessages.push({ role: 'assistant', content: tail })
      contMessages.push({
        role: 'user',
        content: '你上面的回答在结尾被截断了。请从中断处直接继续，不要重复任何已有内容，不要加开场白。'
      })
      const text: string = await LlmService.chatOnce(ep, options, contMessages, maxTokens)
      const partUsage: LlmUsage | null = LlmService.extractUsage('openai', text)
      if (partUsage !== null) extraUsage.push(partUsage)
      let delta: string = LlmService.parseChatResponse('openai', text)
      const lookback: number = 4000
      const tailWindow: string = content.substring(Math.max(0, content.length - lookback))
      let cut: number = 0
      for (let l: number = Math.min(tailWindow.length, delta.length); l >= 16; l--) {
        if (tailWindow.substring(tailWindow.length - l) === delta.substring(0, l)) {
          cut = l
          break
        }
      }
      delta = delta.substring(cut)
      try {
        const parsed2: Record<string, Object> = JSON.parse(text) as Record<string, Object>
        const choices2: Array<Object> = parsed2['choices'] as Array<Object>
        if (choices2 !== undefined && choices2.length > 0) {
          const first2: Record<string, Object> = choices2[0] as Record<string, Object>
          finishReason = (first2['finish_reason'] as string) ?? ''
        }
      } catch (_e) {
        finishReason = ''
      }
      content = content + delta
    }
    return content
  }

  /** Single non-retry chat call used by the continuation loop. */
  private static async chatOnce(ep: ResolvedEp, options: ChatOptions,
    messages: Array<LlmMessage>, maxTokens: number): Promise<string> {
    const key: string = LlmService.pickHealthyKey(ep.keys)
    const req: http.HttpRequest = http.createHttp()
    try {
      const target: LlmTarget = LlmService.buildChatRequest(ep, key, messages, maxTokens, options)
      const response: http.HttpResponse = await req.request(target.url, {
        method: http.RequestMethod.POST,
        header: target.headers,
        extraData: target.body,
        expectDataType: http.HttpDataType.STRING,
        connectTimeout: CONNECT_TIMEOUT,
        readTimeout: READ_TIMEOUT
      })
      if (response.responseCode !== 200) {
        throw new Error(`HTTP ${response.responseCode}: ${(response.result as string).substring(0, 200)}`)
      }
      return response.result as string
    } catch (e) {
      // Propagate to the caller (key rotation retries); satisfies the
      // "may throw" lint without changing behavior.
      throw new Error((e as Error).message)
    } finally {
      try {
        req.destroy()
      } catch (_e) {
      }
    }
  }

  /** Mindmap outline prompt: pure markdown hierarchy, no fences. */
  static buildMindmapMessages(title: string, meta: string): Array<LlmMessage> {
    const custom: string = PreferencesUtil.getAiMindmapPrompt()
    const system: string = custom.length > 0 ? custom : LlmService.builtinMindmapPrompt()
    const messages: Array<LlmMessage> = []
    messages.push({ role: 'system', content: system })
    messages.push({ role: 'user', content: `文献：\n<Paper>\n标题：${title}\n${LlmService.applyInputBudget(meta)}\n</Paper>` })
    return messages
  }

  /**
   * Streaming chat (openai-compatible SSE): invokes onDelta for each clean
   * text chunk as it arrives. Other formats fall back to a full request
   * delivered as paced pseudo-streaming chunks; keeps any partial content
   * already received on transport failure (reference behavior).
   */
  static async chatStream(messages: Array<LlmMessage>, maxTokens: number,
    onDelta: (delta: string) => void, opts?: ChatOptions): Promise<string> {
    const options: ChatOptions = opts ?? {}
    const ep: ResolvedEp | null = LlmService.resolveEndpoint(
      options.taskKind ?? '', options.urlOverride ?? '', options.modelOverride ?? '')
    if (ep === null) {
      throw new Error('未配置 AI 服务，请先在设置中完成 AI 服务配置')
    }
    if (ep.format === 'local') {
      return await LlmService.chatViaLocalModel(messages, options, true, onDelta)
    }
    if (ep.format !== 'openai') {
      // Non-SSE formats: one full request, delivered as paced chunks so the
      // UI still renders progressively.
      const full: string = await LlmService.chat(messages, maxTokens, options)
      await LlmService.deliverInChunks(full, onDelta, options.cancelRef)
      return full
    }
    if (ep.keys.length === 0) {
      throw new Error('未配置 API Key')
    }
    const key: string = LlmService.pickHealthyKey(ep.keys)
    let body: string = LlmService.buildBody(messages, maxTokens, options.omitMaxTokens ?? false,
      false, ep.model)
    body = body.substring(0, body.length - 1) + ',"stream":true}'
    const root: string = LlmService.normalizeChatCompletionsUrl(ep.url)
    const req: http.HttpRequest = http.createHttp()
    const filter: ThinkFilter = new ThinkFilter()
    let accumulated: string = ''
    let partialLine: string = ''
    let done: boolean = false
    return new Promise<string>((resolve: (v: string) => void, reject: (e: Error) => void): void => {
      const cancelled = (): boolean => {
        return options.cancelRef !== undefined && options.cancelRef !== null && options.cancelRef.cancelled
      }
      const finishOk = (): void => {
        if (done) return
        done = true
        try {
          req.destroy()
        } catch (_e) {
        }
        accumulated += filter.flush()
        if (options.onUsage !== undefined && options.onUsage !== null) {
          options.onUsage(LlmService.estimateUsage(messages, accumulated))
        }
        if (accumulated.length === 0 && !cancelled()) {
          // nothing streamed — fall back to a normal request
          LlmService.chat(messages, maxTokens, options).then((full: string): void => {
            onDelta(full)
            resolve(full)
          }).catch((e: Error): void => {
            reject(e)
          })
        } else {
          resolve(accumulated)
        }
      }
      req.on('headersReceive', (header: Object): void => {
      })
      req.on('dataReceive', (chunk: ArrayBuffer): void => {
        if (cancelled()) {
          finishOk()
          return
        }
        const text: string = LlmService.decodeText(chunk)
        partialLine += text
        const lines: Array<string> = partialLine.split('\n')
        partialLine = lines[lines.length - 1]
        for (let i: number = 0; i < lines.length - 1; i++) {
          const line: string = lines[i].trim()
          if (line.length === 0 || line.startsWith(':')) continue
          if (!line.startsWith('data:')) continue
          const payload: string = line.substring(5).trim()
          if (payload === '[DONE]') {
            finishOk()
            return
          }
          try {
            const parsed: Record<string, Object> = JSON.parse(payload) as Record<string, Object>
            const choices: Array<Object> = parsed['choices'] as Array<Object>
            if (choices !== undefined && choices.length > 0) {
              const first: Record<string, Object> = choices[0] as Record<string, Object>
              const delta: Record<string, Object> = first['delta'] as Record<string, Object>
              const piece: string = (delta['content'] as string) ?? ''
              if (piece.length > 0) {
                const clean: string = filter.push(piece)
                if (clean.length > 0) {
                  accumulated += clean
                  onDelta(clean)
                }
              }
            }
          } catch (_parseError) {
            // skip malformed chunk
          }
        }
      })
      req.on('dataEnd', (): void => {
        finishOk()
      })
      req.requestInStream(root, {
        method: http.RequestMethod.POST,
        header: {
          'Content-Type': 'application/json',
          'Authorization': 'Bearer ' + key
        },
        extraData: body,
        expectDataType: http.HttpDataType.STRING,
        connectTimeout: CONNECT_TIMEOUT,
        readTimeout: READ_TIMEOUT
      }).catch((e: Error): void => {
        if (!done) {
          done = true
          try {
            req.destroy()
          } catch (_e2) {
          }
          reject(e)
        }
      })
    })
  }

  /** Paced delivery of a complete text (~200 chars per 30ms tick). */
  private static async deliverInChunks(text: string, onDelta: (delta: string) => void,
    cancelRef?: CancelRef): Promise<void> {
    const size: number = 200
    for (let i: number = 0; i < text.length; i += size) {
      if (cancelRef !== undefined && cancelRef !== null && cancelRef.cancelled) return
      onDelta(text.substring(i, Math.min(text.length, i + size)))
      await new Promise<void>((resolve: () => void): void => {
        setTimeout((): void => { resolve() }, 30)
      })
    }
  }

  private static decodeText(chunk: ArrayBuffer): string {
    try {
      const decoder: util.TextDecoder = util.TextDecoder.create('utf-8')
      return decoder.decodeToString(new Uint8Array(chunk))
    } catch (_e) {
      return ''
    }
  }

  /**
   * Minimal connectivity test: a 1-token chat call. Returns error text or ''.
   * For the local on-device format this checks model availability instead.
   */
  static async testConnection(): Promise<string> {
    // A late probe must never update a newly selected or edited endpoint.
    const originalId = PreferencesUtil.getActiveAiEndpointId()
    const originalRegistry = PreferencesUtil.getAiEndpoints()
    const originalUrl = PreferencesUtil.getAiEndpointUrl()
    const current = (): boolean => originalId === PreferencesUtil.getActiveAiEndpointId() &&
      originalRegistry === PreferencesUtil.getAiEndpoints() && originalUrl === PreferencesUtil.getAiEndpointUrl()
    const activeEp: ResolvedEp | null = LlmService.resolveEndpoint()
    if (activeEp !== null && activeEp.format === 'local') {
      if (!canIUse('SystemCapability.DataAugmentation.LocalChatModel')) {
        return '当前设备不支持端侧问答模型（仅鸿蒙 PC/2in1 设备支持）'
      }
      try {
        // @SuppressWarnings syscap — PC/2in1 only, guarded by canIUse above
        const ready: boolean = await localChatModel.init()
        return ready ? '' : '端侧问答模型不可用：请在 设置 > 系统 > 本地AI模型管理 下载默认模型'
      } catch (e) {
        return LlmService.mapLocalChatError(e as Object)
      }
    }
    const root: string = (activeEp !== null ? activeEp.url : PreferencesUtil.getAiEndpointUrl())
      .replace(new RegExp('/+$'), '')
    let base: string = root.replace(new RegExp('/chat/completions$'), '')
    const candidates: Array<string> = [base]
    if (!base.endsWith('/v1')) {
      candidates.push(base + '/v1')
    }
    const messages: Array<LlmMessage> = []
    messages.push({ role: 'user', content: 'ping' })
    let lastError: string = ''
    for (let i: number = 0; i < candidates.length; i++) {
      // Attempt ladder: normal -> generous tokens -> omit max_tokens entirely
      const ladder: Array<boolean> = [false, false, true]
      const ladderTokens: Array<number> = [8, 2048, 8]
      for (let step: number = 0; step < ladder.length; step++) {
        const opts: ChatOptions = {
          urlOverride: candidates[i],
          omitMaxTokens: ladder[step]
        }
        try {
          if (!current()) return '接口设置已变化，请重新测试'
          await LlmService.chat(messages, ladderTokens[step], opts)
          if (!current()) return '接口设置已变化，请重新测试'
          if (candidates[i] !== root) {
            const cfg: Record<string, string> | null = LlmService.activeEndpoint()
            if (cfg !== null) {
              const arr: Array<Object> = JSON.parse(PreferencesUtil.getAiEndpoints() || '[]') as Array<Object>
              for (let k: number = 0; k < arr.length; k++) {
                const item: Record<string, Object> = arr[k] as Record<string, Object>
                if (((item['id'] as string) ?? '') === cfg['id']) {
                  item['url'] = candidates[i]
                }
              }
              PreferencesUtil.setAiEndpoints(JSON.stringify(arr))
            } else {
              PreferencesUtil.setAiEndpointUrl(candidates[i])
            }
          }
          return ''
        } catch (e) {
          lastError = `${(e as Error).message} @ ${candidates[i]}`
        }
      }
    }
    return lastError
  }
}

class LlmTarget {
  url: string = ''
  headers: Record<string, string> = {}
  body: string = ''
}
