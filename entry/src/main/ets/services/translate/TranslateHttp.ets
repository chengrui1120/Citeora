import { http } from '@kit.NetworkKit'
import { hilog } from '@kit.PerformanceAnalysisKit'
import { TranslateHttpSpec, TranslateHttpResponse } from './TranslateTypes'

const DOMAIN: number = 0xA000
const TAG: string = 'TranslateHttp'

const DEFAULT_CONNECT_TIMEOUT_MS: number = 15000
const DEFAULT_READ_TIMEOUT_MS: number = 30000

/**
 * Thin single-shot HTTP layer for the translation services.
 *
 * Unlike the shared HttpClient, this deliberately does NOT attach a default
 * User-Agent and does NOT retry: bing/deeplx/xftrans require specific UA
 * headers and mymemory/cnki/iciba implement their own pacing. Services own
 * their retry/ratelimit behaviour; this layer only performs one request.
 */
export class TranslateHttp {
  /**
   * Perform one HTTP request.
   * Throws a readable Error on transport failure/timeout/non-2xx parse issues.
   */
  static async request(spec: TranslateHttpSpec): Promise<TranslateHttpResponse> {
    const method: string = (spec.method ?? 'GET').toUpperCase()
    const req: http.HttpRequest = http.createHttp()
    try {
      const header: Record<string, string> = {}
      if (spec.headers !== undefined && spec.headers !== null) {
        const keys: Array<string> = Object.keys(spec.headers)
        for (let i: number = 0; i < keys.length; i++) {
          header[keys[i]] = spec.headers[keys[i]]
        }
      }
      const options: http.HttpRequestOptions = {
        method: method === 'POST' ? http.RequestMethod.POST : http.RequestMethod.GET,
        header: header,
        expectDataType: http.HttpDataType.STRING,
        connectTimeout: spec.connectTimeoutMs ?? DEFAULT_CONNECT_TIMEOUT_MS,
        readTimeout: spec.readTimeoutMs ?? DEFAULT_READ_TIMEOUT_MS
      }
      if (spec.body !== undefined && spec.body !== null && spec.body.length > 0) {
        options.extraData = spec.body
      }
      const resp: http.HttpResponse = await req.request(spec.url, options)
      const status: number = resp.responseCode
      let bodyText: string = ''
      if (resp.result !== undefined && resp.result !== null) {
        if (typeof resp.result === 'string') {
          bodyText = resp.result
        } else {
          try {
            bodyText = JSON.stringify(resp.result)
          } catch (_e) {
            bodyText = String(resp.result)
          }
        }
      }
      const respHeaders: Record<string, string> = {}
      if (resp.header !== undefined && resp.header !== null) {
        const keys: Array<string> = Object.keys(resp.header)
        for (let i: number = 0; i < keys.length; i++) {
          const value: Object = (resp.header as Record<string, Object>)[keys[i]]
          if (typeof value === 'string') {
            respHeaders[keys[i].toLowerCase()] = value
          }
        }
      }
      if (status < 200 || status >= 300) {
        throw new Error(`Request error: ${status} (${spec.url.substring(0, 96)})`)
      }
      return { status: status, body: bodyText, headers: respHeaders }
    } catch (e) {
      const err: Error = e as Error
      hilog.warn(DOMAIN, TAG, `request failed: ${err.message}`)
      if (err.message.startsWith('Request error:')) {
        throw err
      }
      throw new Error(`Network error: ${err.message} (${spec.url.substring(0, 96)})`)
    } finally {
      try {
        req.destroy()
      } catch (_destroyError) {
      }
    }
  }
}
