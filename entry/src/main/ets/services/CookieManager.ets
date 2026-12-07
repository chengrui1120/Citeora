import { webview } from '@kit.ArkWeb'
import { hilog } from '@kit.PerformanceAnalysisKit'

const DOMAIN: number = 0xA000
const TAG: string = 'CookieManager'

export class CookieManager {
  /** Session-only compatibility cache for native HTTP requests. */
  private static sessionEntries: Array<Record<string, string>> = []

  static async captureCookiesFromUrl(url: string): Promise<void> {
    try {
      const cookieStr: string = await webview.WebCookieManager.fetchCookie(url)
      if (cookieStr.length > 0) {
        const entries: Array<Record<string, string>> = CookieManager.sessionEntries
        const captureDomain: string = CookieManager.extractDomain(url)
        const pairs: string[] = cookieStr.split(';')
        for (let i: number = 0; i < pairs.length; i++) {
          const pair: string = pairs[i].trim()
          if (pair.length === 0) {
            continue
          }
          const eqIdx: number = pair.indexOf('=')
          if (eqIdx < 0) {
            continue
          }
          const name: string = pair.substring(0, eqIdx).trim()
          const value: string = pair.substring(eqIdx + 1).trim()
          let found: boolean = false
          for (let j: number = 0; j < entries.length; j++) {
            if (entries[j]['name'] === name && entries[j]['domain'] === captureDomain) {
              entries[j]['value'] = value
              found = true
              break
            }
          }
          if (!found) {
            const entry: Record<string, string> = {
              'name': name,
              'value': value,
              'domain': captureDomain
            }
            entries.push(entry)
          }
        }
        hilog.info(DOMAIN, TAG, `captureCookiesFromUrl: captured ${pairs.length} cookies from ${url}`)
      }
    } catch (e) {
      hilog.error(DOMAIN, TAG, `captureCookiesFromUrl failed: ${(e as Error).message}`)
    }
  }

  static getCookiesForUrl(url: string): string {
    const domain: string = CookieManager.extractDomain(url)
    const parts: string[] = []
    for (let i: number = 0; i < CookieManager.sessionEntries.length; i++) {
      const entry: Record<string, string> = CookieManager.sessionEntries[i]
      const entryDomain: string = entry['domain'] ?? ''
      if (CookieManager.domainsMatch(domain, entryDomain)) {
        parts.push(entry['name'] + '=' + entry['value'])
      }
    }
    return parts.join('; ')
  }

  static async getSystemCookiesForUrl(url: string): Promise<string> {
    try {
      const cookieStr: string = await webview.WebCookieManager.fetchCookie(url)
      if (cookieStr.length > 0) {
        hilog.info(DOMAIN, TAG, `getSystemCookiesForUrl: got ${cookieStr.length} chars from WebCookieManager for ${url}`)
        return cookieStr
      }
    } catch (e) {
      hilog.error(DOMAIN, TAG, `getSystemCookiesForUrl failed: ${(e as Error).message}`)
    }
    const localCookies: string = CookieManager.getCookiesForUrl(url)
    if (localCookies.length > 0) {
      hilog.info(DOMAIN, TAG, `getSystemCookiesForUrl: fallback to local cookies for ${url}`)
    }
    return localCookies
  }

  static async clearCookies(): Promise<void> {
    try {
      webview.WebCookieManager.clearAllCookiesSync()
    } catch (e) {
      hilog.warn(DOMAIN, TAG, `clearCookies: clearAllCookiesSync failed: ${(e as Error).message}`)
    }
    CookieManager.sessionEntries = []
    hilog.info(DOMAIN, TAG, 'clearCookies: all cookies cleared')
  }

  static hasCookies(): boolean {
    return CookieManager.sessionEntries.length > 0
  }

  static extractDomain(url: string): string {
    let host: string = url
    const protoIdx: number = host.indexOf('://')
    if (protoIdx >= 0) {
      host = host.substring(protoIdx + 3)
    }
    const slashIdx: number = host.indexOf('/')
    if (slashIdx >= 0) {
      host = host.substring(0, slashIdx)
    }
    const colonIdx: number = host.indexOf(':')
    if (colonIdx >= 0) {
      host = host.substring(0, colonIdx)
    }
    return host
  }

  /**
   * Cookies returned by fetchCookie contain only name/value pairs, not their
   * Domain attribute. Treat captured entries as host-only cookies rather than
   * guessing a parent-domain scope that could disclose them to another host.
   */
  private static domainsMatch(requestDomain: string, cookieDomain: string): boolean {
    const cleanCookie: string = cookieDomain.toLowerCase()
    const cleanRequest: string = requestDomain.toLowerCase()
    return cleanCookie.length > 0 && cleanCookie === cleanRequest
  }
}
