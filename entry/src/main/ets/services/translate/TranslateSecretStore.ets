import { asset } from '@kit.AssetStoreKit'
import { preferences } from '@kit.ArkData'
import { common } from '@kit.AbilityKit'
import { util } from '@kit.ArkTS'
import { hilog } from '@kit.PerformanceAnalysisKit'
import { PreferencesUtil } from '../../utils/PreferencesUtil'

const DOMAIN: number = 0xA000
const TAG: string = 'TranslateSecretStore'
const SECRET_ALIAS: string = 'citeora_translate_secrets'

/**
 * Secure storage for translation service secrets (API keys/tokens),
 * kept in a dedicated Asset Store record fully isolated from the AI keys:
 *   { "services": { "<serviceId>": "<secret>" } }
 *
 * When the asset store is unavailable the in-memory cache is backed by the
 * preferences fallback blob so the feature degrades gracefully.
 */
export class TranslateSecretStore {
  private static loaded: boolean = false
  private static loading: Promise<void> | null = null
  private static serviceSecrets: Map<string, string> = new Map()

  private static strToU8(text: string): Uint8Array {
    const arr: Array<number> = []
    for (let i: number = 0; i < text.length; i++) {
      let code: number = text.charCodeAt(i)
      if (code >= 0xD800 && code <= 0xDBFF && i + 1 < text.length) {
        code = 0x10000 + ((code - 0xD800) << 10) + (text.charCodeAt(++i) - 0xDC00)
      }
      if (code < 0x80) arr.push(code)
      else if (code < 0x800) arr.push(0xC0 | (code >> 6), 0x80 | (code & 0x3F))
      else if (code < 0x10000) {
        arr.push(0xE0 | (code >> 12), 0x80 | ((code >> 6) & 0x3F), 0x80 | (code & 0x3F))
      } else {
        arr.push(0xF0 | (code >> 18), 0x80 | ((code >> 12) & 0x3F),
          0x80 | ((code >> 6) & 0x3F), 0x80 | (code & 0x3F))
      }
    }
    return new Uint8Array(arr)
  }

  private static u8ToStr(bytes: Uint8Array): string {
    try {
      const decoder: util.TextDecoder = util.TextDecoder.create('utf-8')
      return decoder.decodeToString(bytes)
    } catch (_e) {
      return ''
    }
  }

  /** Idempotent load; concurrent callers share one promise. */
  static init(context: common.Context): Promise<void> {
    void context
    if (TranslateSecretStore.loaded) return Promise.resolve()
    if (TranslateSecretStore.loading !== null) return TranslateSecretStore.loading
    TranslateSecretStore.loading = TranslateSecretStore.loadOrCreate()
    return TranslateSecretStore.loading
  }

  /** True once the in-memory secret cache is populated. */
  static isLoaded(): boolean {
    return TranslateSecretStore.loaded
  }

  private static async loadOrCreate(): Promise<void> {
    try {
      const queryAttrs: asset.AssetMap = new Map<asset.Tag, number | Uint8Array | boolean>()
      queryAttrs.set(asset.Tag.ALIAS, TranslateSecretStore.strToU8(SECRET_ALIAS))
      queryAttrs.set(asset.Tag.RETURN_TYPE, asset.ReturnType.ALL)
      const results: Array<asset.AssetMap> = await asset.query(queryAttrs)
      if (results.length > 0) {
        const secret: Uint8Array | undefined = results[0].get(asset.Tag.SECRET) as Uint8Array | undefined
        if (secret !== undefined) {
          TranslateSecretStore.absorbJson(TranslateSecretStore.u8ToStr(secret))
          TranslateSecretStore.loaded = true
          return
        }
      }
    } catch (_queryError) {
      // Asset record absent or asset store unavailable — fall back to preferences.
    }
    // Preferences fallback keeps translation usable when the asset store fails.
    const fallback: string = PreferencesUtil.getTranslateSecretFallback()
    if (fallback.length > 0) {
      TranslateSecretStore.absorbJson(fallback)
    }
    TranslateSecretStore.loaded = true
  }

  private static absorbJson(json: string): void {
    if (json.length === 0) return
    try {
      const parsed: Record<string, Object> = JSON.parse(json) as Record<string, Object>
      const services: Record<string, Object> | undefined = parsed['services'] as Record<string, Object>
      if (services !== undefined && services !== null) {
        const keys: Array<string> = Object.keys(services)
        for (let i: number = 0; i < keys.length; i++) {
          TranslateSecretStore.serviceSecrets.set(keys[i], (services[keys[i]] as string) ?? '')
        }
      }
    } catch (e) {
      hilog.error(DOMAIN, TAG, `absorb secrets failed: ${(e as Error).message}`)
    }
  }

  private static serialize(values: Map<string, string>): string {
    const services: Record<string, string> = {}
    values.forEach((value: string, key: string): void => {
      services[key] = value
    })
    const payload: Record<string, Object> = { 'services': services }
    return JSON.stringify(payload)
  }

  private static async writeAsset(json: string): Promise<void> {
    const query: asset.AssetMap = new Map<asset.Tag, number | Uint8Array | boolean>()
    query.set(asset.Tag.ALIAS, TranslateSecretStore.strToU8(SECRET_ALIAS))
    const attrs: asset.AssetMap = new Map<asset.Tag, number | Uint8Array | boolean>()
    attrs.set(asset.Tag.SECRET, TranslateSecretStore.strToU8(json))
    try {
      await asset.update(query, attrs)
    } catch (_updateError) {
      attrs.set(asset.Tag.ALIAS, TranslateSecretStore.strToU8(SECRET_ALIAS))
      try {
        await asset.add(attrs)
      } catch (_) {
        throw new Error('Unable to store translation keys')
      }
    }
  }

  /** Secret registered for one service ('' when none). */
  static getSecret(serviceId: string): string {
    return TranslateSecretStore.serviceSecrets.get(serviceId) ?? ''
  }

  private static saving: boolean = false

  // All services share ONE record. Serialize it once, preserve unedited entries,
  // and publish the new map only after both storage operations have succeeded.
  static async saveDraft(changes: Record<string, string>,
    preferencesDraft: Record<string, preferences.ValueType>): Promise<void> {
    if (TranslateSecretStore.saving) throw new Error('Translation settings are being saved')
    TranslateSecretStore.saving = true
    try {
      const ids = Object.keys(changes)
      if (ids.length === 0) {
        await PreferencesUtil.saveTranslationPreferences(preferencesDraft)
        return
      }
      if (!TranslateSecretStore.loaded) throw new Error('Translation keys are not loaded')
      const next = new Map<string, string>()
      TranslateSecretStore.serviceSecrets.forEach((value: string, key: string): void => {
        next.set(key, value)
      })
      for (const id of ids) next.set(id, changes[id])
      const payload = TranslateSecretStore.serialize(next)
      await TranslateSecretStore.writeAsset(payload)
      try {
        preferencesDraft['translateSecretFallback'] = payload
        await PreferencesUtil.saveTranslationPreferences(preferencesDraft)
      } catch (_e) {
        await TranslateSecretStore.writeAsset(TranslateSecretStore.serialize(TranslateSecretStore.serviceSecrets))
        throw new Error('Failed to store translation settings')
      }
      TranslateSecretStore.serviceSecrets = next
    } finally {
      TranslateSecretStore.saving = false
    }
  }

  static async setSecret(serviceId: string, secret: string): Promise<void> {
    if (serviceId.length === 0) return
    const changes: Record<string, string> = {}
    changes[serviceId] = secret
    await TranslateSecretStore.saveDraft(changes, {})
  }
}
