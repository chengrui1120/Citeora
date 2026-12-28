import { common } from '@kit.AbilityKit'
import { hilog } from '@kit.PerformanceAnalysisKit'
import {
  TranslateTask,
  TranslateServiceDef,
  TranslateExecContext,
  TranslateHttpSpec,
  TranslateHttpResponse,
  sanitizeTranslateRaw
} from './TranslateTypes'
import { TranslateHttp } from './TranslateHttp'
import { TranslateSecretStore } from './TranslateSecretStore'
import { TranslateServiceRegistry } from './TranslateServiceRegistry'
import { PreferencesUtil } from '../../utils/PreferencesUtil'
import { I18nUtil } from '../../utils/I18nUtil'

const DOMAIN: number = 0xA000
const TAG: string = 'TranslateManager'

/** Options for a translate() call; every field falls back to stored prefs. */
export interface TranslateOptions {
  service?: string
  sourceLang?: string
  targetLang?: string
  onPartial?: (text: string) => void
  onService?: (id: string) => void
  isCurrent?: () => boolean
  force?: boolean
  probe?: boolean
  secretOverride?: string
  endpointOverride?: string
  emailOverride?: string
}

interface TranslateCacheEntry {
  key: string
  result: string
}

/**
 * Static translation task manager.
 *
 * Flow: sanitize raw -> cache lookup (key=raw+service+langfrom+langto,
 * 50-entry FIFO) -> build task -> secret precheck -> run main service ->
 * fall back through candidate services -> reject with the last error when all
 * fail -> write cache on success.
 */
export class TranslateManager {
  private static context: common.Context | null = null
  private static cache: Array<TranslateCacheEntry> = []
  private static readonly CACHE_LIMIT: number = 50
  private static generation: number = 0

  static clearCache(): void {
    TranslateManager.generation++
    TranslateManager.cache = []
  }

  /** Idempotent init; also loads the secret store. */
  static init(context: common.Context): Promise<void> {
    TranslateManager.context = context
    return TranslateSecretStore.init(context)
  }

  /** True once the secret store is loaded. */
  static isReady(): boolean {
    return TranslateSecretStore.isLoaded()
  }

  static getAllServices(): Array<TranslateServiceDef> {
    return TranslateServiceRegistry.getAllServices()
  }

  static getServiceById(id: string): TranslateServiceDef | null {
    return TranslateServiceRegistry.getServiceById(id)
  }

  /**
   * In-memory cache lookup without touching the network. Takes the same
   * defaults as translate(); returns null on miss. Lets the UI render a
   * repeat translation instantly (FR-011).
   */
  static getCachedResult(raw: string, service?: string,
    sourceLang?: string, targetLang?: string): string | null {
    const clean: string = sanitizeTranslateRaw(raw).trim()
    if (clean.length === 0) {
      return null
    }
    const serviceId: string = (service ?? '').length > 0
      ? (service as string)
      : PreferencesUtil.getTranslateService()
    const from: string = (sourceLang ?? '').length > 0
      ? (sourceLang as string)
      : PreferencesUtil.getTranslateSourceLang()
    const to: string = (targetLang ?? '').length > 0
      ? (targetLang as string)
      : PreferencesUtil.getTranslateTargetLang()
    return TranslateManager.cacheGet(TranslateManager.cacheKey(clean, serviceId, from, to))
  }

  private static str(res: Resource): string {
    if (TranslateManager.context === null) {
      return ''
    }
    return I18nUtil.getString(TranslateManager.context, res.id)
  }

  private static cacheKey(raw: string, service: string, langfrom: string, langto: string): string {
    return `${raw}\u0000${service}\u0000${langfrom}\u0000${langto}`
  }

  private static cacheGet(key: string): string | null {
    for (const entry of TranslateManager.cache) {
      if (entry.key === key) {
        return entry.result
      }
    }
    return null
  }

  private static cachePut(key: string, result: string): void {
    for (const entry of TranslateManager.cache) {
      if (entry.key === key) {
        entry.result = result
        return
      }
    }
    const entry: TranslateCacheEntry = { key: key, result: result }
    TranslateManager.cache.push(entry)
    while (TranslateManager.cache.length > TranslateManager.CACHE_LIMIT) {
      TranslateManager.cache.shift()
    }
  }

  /**
   * Translate one raw text. Resolves with the translation; rejects with a
   * readable Error when every (main + fallback) service failed.
   */
  static async translate(raw: string, options?: TranslateOptions): Promise<string> {
    const opts: TranslateOptions = options ?? {}
    const clean: string = sanitizeTranslateRaw(raw).trim()
    if (clean.length === 0) {
      throw new Error('没有可翻译的内容')
    }
    const serviceId: string = (opts.service ?? '').length > 0
      ? (opts.service as string)
      : PreferencesUtil.getTranslateService()
    const sourceLang: string = (opts.sourceLang ?? '').length > 0
      ? (opts.sourceLang as string)
      : PreferencesUtil.getTranslateSourceLang()
    const targetLang: string = (opts.targetLang ?? '').length > 0
      ? (opts.targetLang as string)
      : PreferencesUtil.getTranslateTargetLang()

    const def: TranslateServiceDef | null = TranslateServiceRegistry.getServiceById(serviceId)
    if (def === null) {
      throw new Error(`未知的翻译服务: ${serviceId}`)
    }

    const generation: number = TranslateManager.generation
    const current = (): boolean => generation === TranslateManager.generation && (opts.isCurrent?.() ?? true)
    // A configuration test must exercise that specific draft, even when the
    // sample text is cached or another provider could translate it.
    const candidates: Array<string> = opts.probe ? [] : PreferencesUtil.getTranslateFallbackServiceIds()
    const task: TranslateTask = new TranslateTask()
    task.id = `${new Date().getTime()}-${Math.floor(Math.random() * 1000000)}`
    task.raw = clean
    task.service = serviceId
    task.candidateServices = candidates
    task.langfrom = sourceLang
    task.langto = targetLang

    // Main service first, then fallback candidates in order.
    let lastError: Error = new Error('没有可用的翻译服务')
    const chain: Array<string> = [serviceId]
    for (const candidate of candidates) {
      if (candidate !== serviceId && chain.indexOf(candidate) < 0) {
        chain.push(candidate)
      }
    }

    for (const id of chain) {
      if (!current()) throw new Error('Translation cancelled')
      const runDef: TranslateServiceDef | null = TranslateServiceRegistry.getServiceById(id)
      if (runDef === null) {
        continue
      }
      opts.onService?.(id)
      // Never present a fallback result as a cached success of the primary.
      const key: string = TranslateManager.cacheKey(clean, id, sourceLang, targetLang)
      const cached: string | null = opts.probe || opts.force ? null : TranslateManager.cacheGet(key)
      if (cached !== null) return cached
      let running: boolean = true
      const ctx: TranslateExecContext = {
        endpointOverride: opts.probe ? opts.endpointOverride : undefined,
        emailOverride: opts.probe ? opts.emailOverride : undefined,
        getSecret: (id: string): string => {
          if (opts.probe && opts.secretOverride !== undefined && id === serviceId) return opts.secretOverride
          return TranslateSecretStore.getSecret(id)
        },
        http: (spec: TranslateHttpSpec): Promise<TranslateHttpResponse> => {
          if (!running || !current()) return Promise.reject(new Error('Translation cancelled'))
          return TranslateHttp.request(spec)
        },
        onPartial: (text: string): void => {
          if (running && current()) opts.onPartial?.(text)
        }
      }
      task.service = id
      task.status = 'processing'
      task.result = ''
      task.error = ''
      try {
        // Secret precheck: services that need a key fail fast with a
        // readable, localized message instead of an obscure 401.
        if (runDef.requiresSecret && ctx.getSecret(id).trim().length === 0) {
          const msg: string = TranslateManager.str($r('app.string.translate_error_no_secret'))
          throw new Error(msg.length > 0 ? msg : `API key for ${id} is not configured`)
        }
        await runDef.translate(task, ctx)
        if (!current()) throw new Error('Translation cancelled')
        if (task.result.trim().length === 0) {
          // An empty translation counts as a failure so fallback services
          // get a chance, matching the plugin's behavior.
          throw new Error('翻译结果为空')
        }
        task.status = 'success'
        if (!opts.probe) TranslateManager.cachePut(key, task.result)
        return task.result
      } catch (e) {
        const err: Error = e as Error
        task.status = 'fail'
        task.error = err.message
        lastError = err
        if (!current()) throw err
        hilog.warn(DOMAIN, TAG, `service ${id} failed`)
      } finally {
        running = false
      }
    }
    throw lastError
  }
}
