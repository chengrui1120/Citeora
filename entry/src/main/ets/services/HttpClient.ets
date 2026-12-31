import { http } from '@kit.NetworkKit'
import { BusinessError } from '@kit.BasicServicesKit'
import { hilog } from '@kit.PerformanceAnalysisKit'

const DOMAIN: number = 0xA000
const TAG: string = 'HttpClient'

/** Thrown for non-2xx responses (after retries). status is 0 for transport-level failures. */
export class HttpTextResult {
  status: number = 0
  body: string = ''
  headers: Record<string, string> = {}
}

export class HttpError extends Error {
  readonly status: number
  readonly url: string

  constructor(status: number, url: string, message: string) {
    super(message)
    this.status = status
    this.url = url
  }
}

export interface HttpRequestSpec {
  url: string
  method?: http.RequestMethod
  headers?: Record<string, string>
  /** Request payload for POST/PUT (sent as extraData). */
  body?: string
  connectTimeout?: number
  readTimeout?: number
  /** Extra attempts after the first failure; only transient failures are retried. */
  maxRetries?: number
  retryDelayMs?: number
  /** Log tag of the calling service, for diagnostics. */
  tag?: string
}

export class HttpClient {
  static readonly CONNECT_TIMEOUT_MS: number = 15000
  static readonly READ_TIMEOUT_MS: number = 15000
  /** RSS feeds can be slow; feeds are refreshed in the background. */
  static readonly RSS_CONNECT_TIMEOUT_MS: number = 30000
  static readonly RSS_READ_TIMEOUT_MS: number = 30000

  private static readonly DEFAULT_RETRY_DELAY_MS: number = 800
  private static readonly MAX_RETRIES: number = 2
  private static readonly DEFAULT_USER_AGENT: string = 'Citeora/2.5.3 (+https://citeora.cn)'

  private static activeRequests: Set<http.HttpRequest> = new Set<http.HttpRequest>()

  /** Destroy every in-flight request (e.g. user cancelled an import). */
  static cancelAll(): void {
    HttpClient.activeRequests.forEach((req: http.HttpRequest): void => {
      try {
        req.destroy()
      } catch (_e) {
      }
    })
    HttpClient.activeRequests.clear()
    hilog.info(DOMAIN, TAG, `cancelAll: destroyed in-flight requests`)
  }

  /**
   * GET/POST and return the response body as a string. Non-2xx and transport
   * errors throw HttpError. Only 429/5xx and transport failures are retried,
   * with exponential backoff; 4xx (bad request, not found, forbidden) fail fast.
   */
  /** Response of getConditionalText: status, body and lowercase response
   * headers so callers can harvest validators (etag / last-modified). */
  static async getConditionalText(spec: HttpRequestSpec): Promise<HttpTextResult> {
    const connectTimeout: number = spec.connectTimeout ?? HttpClient.CONNECT_TIMEOUT_MS
    const readTimeout: number = spec.readTimeout ?? HttpClient.READ_TIMEOUT_MS
    const logTag: string = spec.tag ?? TAG
    const retries: number = spec.maxRetries ?? 1

    let lastError: HttpError = new HttpError(0, spec.url, 'request not attempted')
    for (let attempt: number = 0; attempt <= retries; attempt++) {
      const req: http.HttpRequest = http.createHttp()
      HttpClient.activeRequests.add(req)
      let retryable: boolean = false
      try {
        const reqOptions: http.HttpRequestOptions = {
          method: http.RequestMethod.GET,
          expectDataType: http.HttpDataType.STRING,
          // The caller owns the validators and the corresponding body.
          usingCache: false,
          connectTimeout: connectTimeout,
          readTimeout: readTimeout,
          header: HttpClient.buildHeaders(spec.headers),
          extraData: spec.body
        }
        const response: http.HttpResponse = await req.request(spec.url, reqOptions)
        const status: number = response.responseCode
        const result: HttpTextResult = new HttpTextResult()
        result.status = status
        try {
          const respHeaders: Record<string, string> = response.header as Record<string, string>
          if (respHeaders) {
            for (const key of Object.keys(respHeaders)) {
              result.headers[key.toLowerCase()] = respHeaders[key]
            }
          }
        } catch (_headerError) {
        }
        result.body = response.result as string
        if (status === 304 || (status >= 200 && status < 300)) {
          // 304 Not Modified is a first-class outcome here, not an error.
          return result
        }
        retryable = status === 429 || status >= 500
        lastError = new HttpError(status, spec.url, `HTTP ${status}`)
      } catch (e) {
        const err: BusinessError = e as BusinessError
        lastError = new HttpError(0, spec.url, err.message ?? 'network error')
        retryable = true
      } finally {
        HttpClient.activeRequests.delete(req)
        try {
          req.destroy()
        } catch (_e) {
        }
      }
      if (!retryable) break
      if (attempt < retries) {
        await new Promise<void>((resolve: () => void): void => {
          setTimeout((): void => { resolve() }, spec.retryDelayMs ?? HttpClient.DEFAULT_RETRY_DELAY_MS)
        })
      }
    }
    throw lastError
  }

  static async getText(spec: HttpRequestSpec): Promise<string> {
    const method: http.RequestMethod = spec.method ?? http.RequestMethod.GET
    const connectTimeout: number = spec.connectTimeout ?? HttpClient.CONNECT_TIMEOUT_MS
    const readTimeout: number = spec.readTimeout ?? HttpClient.READ_TIMEOUT_MS
    const maxRetries: number = spec.maxRetries ?? HttpClient.MAX_RETRIES
    const retryDelayMs: number = spec.retryDelayMs ?? HttpClient.DEFAULT_RETRY_DELAY_MS
    const logTag: string = spec.tag ?? TAG

    let lastError: HttpError = new HttpError(0, spec.url, 'request not attempted')
    for (let attempt: number = 0; attempt <= maxRetries; attempt++) {
      const req: http.HttpRequest = http.createHttp()
      HttpClient.activeRequests.add(req)
      let retryable: boolean = false
      try {
        const reqOptions: http.HttpRequestOptions = {
          method: method,
          expectDataType: http.HttpDataType.STRING,
          connectTimeout: connectTimeout,
          readTimeout: readTimeout,
          header: HttpClient.buildHeaders(spec.headers),
          extraData: spec.body
        }
        const response: http.HttpResponse = await req.request(spec.url, reqOptions)
        const status: number = response.responseCode
        if (status >= 200 && status < 300) {
          const body: string = response.result as string
          return body
        }
        retryable = status === 429 || status >= 500
        lastError = new HttpError(status, spec.url, `HTTP ${status}`)
      } catch (e) {
        const err: BusinessError = e as BusinessError
        lastError = new HttpError(0, spec.url, err.message ?? 'network error')
        retryable = true
      } finally {
        HttpClient.activeRequests.delete(req)
        try {
          req.destroy()
        } catch (_e) {
        }
      }
      if (!retryable || attempt === maxRetries) {
        break
      }
      const delay: number = retryDelayMs * Math.pow(2, attempt)
      hilog.warn(DOMAIN, logTag, `getText retry ${attempt + 1}/${maxRetries} for ${spec.url}: ${lastError.message}, waiting ${delay}ms`)
      await HttpClient.sleep(delay)
    }
    throw lastError
  }

  /** GET/POST and parse the body as a JSON object. Throws HttpError or SyntaxError. */
  static async getJson(spec: HttpRequestSpec): Promise<Record<string, Object>> {
    const text: string = await HttpClient.getText(spec)
    return JSON.parse(text) as Record<string, Object>
  }

  private static buildHeaders(extra?: Record<string, string>): Record<string, string> {
    const headers: Record<string, string> = { 'User-Agent': HttpClient.DEFAULT_USER_AGENT }
    if (extra !== undefined) {
      const keys: string[] = Object.keys(extra)
      for (let i: number = 0; i < keys.length; i++) {
        headers[keys[i]] = extra[keys[i]]
      }
    }
    return headers
  }

  private static sleep(ms: number): Promise<void> {
    return new Promise<void>((resolve: (value: void) => void) => {
      setTimeout((): void => {
        resolve()
      }, ms)
    })
  }
}
