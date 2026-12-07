import { asset } from '@kit.AssetStoreKit'
import { common } from '@kit.AbilityKit'
import { util } from '@kit.ArkTS'
import { hilog } from '@kit.PerformanceAnalysisKit'
import { PreferencesUtil } from '../utils/PreferencesUtil'

const DOMAIN: number = 0xA000
const TAG: string = 'SecretStore'
const SECRET_ALIAS: string = 'citeora_ai_secrets'

/**
 * API keys live in the system Asset Store (encrypted, hardware-backed where
 * available) instead of the plaintext preferences file.
 *
 * Storage model: one asset record holds a JSON blob
 *   { "endpoints": { endpointId: "key1,key2" }, "legacy": "key1,key2" }
 * where `legacy` covers the pre-registry aiApiKey/aiExtraKeys preferences.
 * The preferences copy of the endpoint registry keeps everything EXCEPT the
 * key material; keys are merged back in memory at load time. If the asset
 * store itself fails, prefs fallback keeps the app usable (keys then remain
 * wherever they already were).
 */
export class SecretStore {
  private static loaded: boolean = false
  private static loading: Promise<void> | null = null
  private static endpointKeys: Map<string, string> = new Map()
  private static legacyKeys: string = ''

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
    if (SecretStore.loaded) return Promise.resolve()
    if (SecretStore.loading !== null) return SecretStore.loading
    SecretStore.loading = SecretStore.loadOrCreate(context)
    return SecretStore.loading
  }

  /** True once the in-memory key cache has been populated (or migration done). */
  static isLoaded(): boolean {
    return SecretStore.loaded
  }

  private static async loadOrCreate(context: common.Context): Promise<void> {
    // Query the single record; on absence, migrate from preferences.
    try {
      const queryAttrs: asset.AssetMap = new Map<asset.Tag, number | Uint8Array | boolean>()
      queryAttrs.set(asset.Tag.ALIAS, SecretStore.strToU8(SECRET_ALIAS))
      queryAttrs.set(asset.Tag.RETURN_TYPE, asset.ReturnType.ALL)
      const results: Array<asset.AssetMap> = await asset.query(queryAttrs)
      if (results.length > 0) {
        const secret: Uint8Array | undefined = results[0].get(asset.Tag.SECRET) as Uint8Array | undefined
        if (secret !== undefined) {
          SecretStore.absorbJson(SecretStore.u8ToStr(secret))
          SecretStore.loaded = true
          return
        }
      }
    } catch (_queryError) {
      // Not found or asset store unavailable — fall through to migration.
    }
    await SecretStore.migrateFromPrefs(context)
    SecretStore.loaded = true
  }

  private static absorbJson(json: string): void {
    if (json.length === 0) return
    try {
      const parsed: Record<string, Object> = JSON.parse(json) as Record<string, Object>
      const endpoints: Record<string, Object> | undefined =
        parsed['endpoints'] as Record<string, Object>
      if (endpoints !== undefined && endpoints !== null) {
        const keys: Array<string> = Object.keys(endpoints)
        for (let i: number = 0; i < keys.length; i++) {
          SecretStore.endpointKeys.set(keys[i], (endpoints[keys[i]] as string) ?? '')
        }
      }
      SecretStore.legacyKeys = (parsed['legacy'] as string) ?? ''
    } catch (e) {
      hilog.error(DOMAIN, TAG, `absorb secrets failed: ${(e as Error).message}`)
    }
  }

  private static serialize(): string {
    const endpoints: Record<string, string> = {}
    SecretStore.endpointKeys.forEach((value: string, key: string): void => {
      endpoints[key] = value
    })
    const payload: Record<string, Object> = {
      'endpoints': endpoints,
      'legacy': SecretStore.legacyKeys
    }
    return JSON.stringify(payload)
  }

  private static async writeAsset(): Promise<void> {
    const json: string = SecretStore.serialize()
    const query: asset.AssetMap = new Map<asset.Tag, number | Uint8Array | boolean>()
    query.set(asset.Tag.ALIAS, SecretStore.strToU8(SECRET_ALIAS))
    const attrs: asset.AssetMap = new Map<asset.Tag, number | Uint8Array | boolean>()
    attrs.set(asset.Tag.ALIAS, SecretStore.strToU8(SECRET_ALIAS))
    attrs.set(asset.Tag.SECRET, SecretStore.strToU8(json))
    try {
      await asset.update(query, attrs)
    } catch (_updateError) {
      try {
        await asset.add(attrs)
      } catch (addError) {
        hilog.error(DOMAIN, TAG, `asset write failed: ${(addError as Error).message}`)
      }
    }
  }

  /**
   * One-time upgrade: pull key material out of the plaintext preferences
   * (endpoint registry `keys` fields + aiApiKey/aiExtraKeys), store it in the
   * asset store, then rewrite the prefs without secrets.
   */
  private static async migrateFromPrefs(context: common.Context): Promise<void> {
    void context
    let migrated: boolean = false
    try {
      const raw: string = PreferencesUtil.getAiEndpoints()
      if (raw.length > 0) {
        const arr: Array<Object> = JSON.parse(raw) as Array<Object>
        const sanitized: Array<Record<string, Object>> = []
        for (let i: number = 0; i < arr.length; i++) {
          const item: Record<string, Object> = arr[i] as Record<string, Object>
          const keys: string = (item['keys'] as string) ?? ''
          const id: string = (item['id'] as string) ?? ''
          if (keys.trim().length > 0 && id.length > 0) {
            SecretStore.endpointKeys.set(id, keys)
            item['keys'] = ''
            migrated = true
          }
          sanitized.push(item)
        }
        if (migrated) {
          PreferencesUtil.setAiEndpoints(JSON.stringify(sanitized))
        }
      }
    } catch (e) {
      hilog.error(DOMAIN, TAG, `endpoint key migration failed: ${(e as Error).message}`)
    }
    try {
      const legacy: string = PreferencesUtil.getAiApiKey()
      if (legacy.trim().length > 0) {
        SecretStore.legacyKeys = legacy.trim()
        PreferencesUtil.setAiApiKey('')
        migrated = true
      }
      const extra: string = PreferencesUtil.getAiExtraKeys()
      if (extra.trim().length > 0) {
        SecretStore.legacyKeys = SecretStore.legacyKeys.length > 0 ?
          SecretStore.legacyKeys + ',' + extra.trim() : extra.trim()
        PreferencesUtil.setAiExtraKeys('')
        migrated = true
      }
    } catch (e) {
      hilog.error(DOMAIN, TAG, `legacy key migration failed: ${(e as Error).message}`)
    }
    if (migrated) {
      await SecretStore.writeAsset()
      hilog.info(DOMAIN, TAG, 'API keys migrated into the asset store')
    }
  }

  /** Keys registered for one endpoint ('' when none). */
  static getEndpointKeys(endpointId: string): string {
    return SecretStore.endpointKeys.get(endpointId) ?? ''
  }

  static setEndpointKeys(endpointId: string, keys: string): void {
    if (endpointId.length === 0) return
    SecretStore.endpointKeys.set(endpointId, keys)
    SecretStore.writeAsset()
  }

  /** Drop endpoint key entries that no longer correspond to a saved endpoint. */
  static pruneExcept(keepIds: Array<string>): void {
    const keep: Set<string> = new Set<string>(keepIds)
    const stale: Array<string> = []
    SecretStore.endpointKeys.forEach((_value: string, key: string): void => {
      if (!keep.has(key)) stale.push(key)
    })
    if (stale.length === 0) return
    for (let i: number = 0; i < stale.length; i++) {
      SecretStore.endpointKeys.delete(stale[i])
    }
    SecretStore.writeAsset()
  }

  /** Legacy (non-registry) keys, migrated or live preferences fallback.
   * Deduplicated so a key present in both places is not rotated twice. */
  static getLegacyKeys(): string {
    const seen: Set<string> = new Set<string>()
    const parts: Array<string> = []
    const push = (raw: string): void => {
      const k: string = raw.trim()
      if (k.length === 0 || seen.has(k)) return
      seen.add(k)
      parts.push(k)
    }
    push(PreferencesUtil.getAiApiKey())
    if (SecretStore.legacyKeys.length > 0) {
      const segs: Array<string> = SecretStore.legacyKeys.split(',')
      for (let i: number = 0; i < segs.length; i++) {
        push(segs[i])
      }
    }
    try {
      const extra: string = PreferencesUtil.getAiExtraKeys()
      if (extra.trim().length > 0) {
        const arr: Array<Object> = JSON.parse(extra) as Array<Object>
        for (let i: number = 0; i < arr.length; i++) {
          push(arr[i] as string)
        }
      }
    } catch (_e) {
    }
    return parts.join(',')
  }
}
