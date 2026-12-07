import { http } from '@kit.NetworkKit'
import { rcp } from '@kit.RemoteCommunicationKit'
import { util } from '@kit.ArkTS'
import { hilog } from '@kit.PerformanceAnalysisKit'

const TAG: string = 'WebDavClient'
const DOMAIN: number = 0xA000
/** Identifies the app to WebDAV edges: Jianguoyun's CDN (Wangsu) rejects
 * anonymous-UA clients on large transfers. Keep in step with versionName. */
const USER_AGENT: string = 'Citeora/2.4.19'

export class WebDavResponse {
  status: number = 0
  ok: boolean = false
  bodyText: string = ''
  body: ArrayBuffer = new ArrayBuffer(0)
  errorMessage: string = ''
  /** Response headers (lower-cased names) captured for Range downloads. */
  headers: Record<string, string> = {}
}

export class WebDavEntry {
  name: string = ''
  isCollection: boolean = false
}

export class WebDavListResult {
  status: number = 0
  ok: boolean = false
  entries: Array<WebDavEntry> = []
  errorMessage: string = ''
}

/**
 * Storage operations required by the library sync protocol. WebDAV and the
 * HarmonyOS application cloud directory both implement this contract so the
 * merge/delta/tombstone logic stays provider-independent.
 */
export interface CloudStorageClient {
  getText(path: string): Promise<WebDavResponse | null>
  getBuffer(path: string): Promise<WebDavResponse | null>
  putBuffer(path: string, data: ArrayBuffer): Promise<WebDavResponse>
  putText(path: string, text: string): Promise<WebDavResponse>
  head(path: string): Promise<WebDavResponse | null>
  delete(path: string): Promise<WebDavResponse>
  listCollection(path: string): Promise<WebDavListResult>
  makeCollection(path: string): Promise<WebDavResponse>
}

/**
 * Minimal WebDAV transport. NetworkKit handles ordinary file requests;
 * Remote Communication Kit handles WebDAV-specific MKCOL and PROPFIND.
 */
export class WebDavClient implements CloudStorageClient {
  private readonly server: string
  private readonly user: string
  private readonly password: string

  /** Jianguoyun throttles free accounts (600 requests / 30 min, plus heavier
   * per-file caps) and answers later requests with HTTP 409. Keep a local
   * budget so heavy sync phases back off BEFORE the server starts rejecting. */
  static readonly REQUEST_WINDOW_MS: number = 30 * 60 * 1000
  static readonly REQUEST_BUDGET: number = 280
  private static requestWindowStart: number = 0
  private static requestCount: number = 0

  static noteRequest(): void {
    const now: number = Date.now()
    if (now - WebDavClient.requestWindowStart > WebDavClient.REQUEST_WINDOW_MS) {
      WebDavClient.requestWindowStart = now
      WebDavClient.requestCount = 0
    }
    WebDavClient.requestCount++
  }

  /** True when the local 30-minute budget is (almost) used up. */
  static budgetExhausted(): boolean {
    const now: number = Date.now()
    if (now - WebDavClient.requestWindowStart > WebDavClient.REQUEST_WINDOW_MS) {
      return false
    }
    return WebDavClient.requestCount >= WebDavClient.REQUEST_BUDGET
  }

  constructor(server: string, user: string, password: string) {
    this.server = server
    this.user = user
    this.password = password
  }

  private normalizedBase(): string {
    const base: string = this.server.trim()
    return base.endsWith('/') ? base : base + '/'
  }

  buildUrl(remotePath: string): string {
    const segments: Array<string> = remotePath.split('/')
    let url: string = this.normalizedBase()
    for (let i: number = 0; i < segments.length; i++) {
      const segment: string = segments[i]
      if (segment.length === 0) {
        continue
      }
      if (!url.endsWith('/')) {
        url += '/'
      }
      url += encodeURIComponent(segment)
    }
    return url
  }

  private async basicAuth(): Promise<string> {
    const bytes: Uint8Array = new util.TextEncoder()
      .encodeInto(this.user + ':' + this.password)
    const encoded: string = await new util.Base64Helper().encodeToString(bytes)
    return 'Basic ' + encoded
  }

  private async request(method: http.RequestMethod, path: string,
    expectDataType: http.HttpDataType, body?: ArrayBuffer,
    timeoutMs: number = 30000): Promise<WebDavResponse> {
    WebDavClient.noteRequest()
    const out: WebDavResponse = new WebDavResponse()
    const client: http.HttpRequest = http.createHttp()
    try {
      const header: Record<string, string> = {
        'Authorization': await this.basicAuth(),
        // Some CDN edges (Wangsu in front of Jianguoyun) reject anonymous-UA
        // clients on large transfers with an empty-body 409; identify the app.
        'User-Agent': USER_AGENT
      }
      if (body !== undefined) {
        header['Content-Type'] = 'application/octet-stream'
      }
      const options: http.HttpRequestOptions = {
        method: method,
        header: header,
        expectDataType: expectDataType,
        connectTimeout: 15000,
        readTimeout: timeoutMs,
        // Jianguoyun's edge returns empty-body HTTP 409 for large transfers
        // negotiated over HTTP/3, while the same requests succeed over
        // HTTP/1.1 — pin the classic protocol for WebDAV reliability.
        usingProtocol: http.HttpProtocol.HTTP1_1
      }
      if (body !== undefined) {
        options.extraData = body
      }
      const response: http.HttpResponse = await client.request(this.buildUrl(path), options)
      out.status = response.responseCode
      out.ok = response.responseCode >= 200 && response.responseCode < 300
      if (response.result instanceof ArrayBuffer) {
        out.body = response.result as ArrayBuffer
        // Error bodies arrive as ArrayBuffers (ARRAY_BUFFER mode); decode small
        // ones so the rejection reason (XML text) reaches the logs.
        if (!out.ok && out.body.byteLength > 0 && out.body.byteLength <= 4096) {
          try {
            const decoder: util.TextDecoder = new util.TextDecoder('utf-8')
            out.bodyText = decoder.decodeToString(new Uint8Array(out.body))
          } catch (_decodeError) {
          }
        }
      } else if (typeof response.result === 'string') {
        out.bodyText = response.result as string
      }
      try {
        const respHeaders: Record<string, string> =
          response.header as Record<string, string>
        if (respHeaders) {
          for (const key of Object.keys(respHeaders)) {
            out.headers[key.toLowerCase()] = respHeaders[key]
          }
        }
      } catch (_headerError) {
      }
    } catch (e) {
      out.errorMessage = (e as Error).message
      hilog.warn(DOMAIN, TAG, `${method} ${path} failed: ${(e as Error).message}`)
    } finally {
      client.destroy()
    }
    return out
  }

  /**
   * GET a byte range of a resource (RFC 7233). A successful partial read
   * reports status 206 with `content-range: bytes s-e/total` in the headers.
   * Used to pull large files in small chunks — gentler on rate-limiting
   * edges and friendlier to flaky links than one huge response.
   */
  async getBufferRange(path: string, start: number, end: number,
    timeoutMs: number = 60000): Promise<WebDavResponse> {
    return this.requestWithExtraHeader(http.RequestMethod.GET, path,
      http.HttpDataType.ARRAY_BUFFER, undefined, timeoutMs,
      { 'Range': `bytes=${start}-${end}` })
  }

  private async requestWithExtraHeader(method: http.RequestMethod, path: string,
    expectDataType: http.HttpDataType, body: ArrayBuffer | undefined,
    timeoutMs: number, extra: Record<string, string>): Promise<WebDavResponse> {
    WebDavClient.noteRequest()
    const out: WebDavResponse = new WebDavResponse()
    const client: http.HttpRequest = http.createHttp()
    try {
      const header: Record<string, string> = {
        'Authorization': await this.basicAuth(),
        'User-Agent': USER_AGENT
      }
      for (const key of Object.keys(extra)) {
        header[key] = extra[key]
      }
      if (body !== undefined) {
        header['Content-Type'] = 'application/octet-stream'
      }
      const options: http.HttpRequestOptions = {
        method: method,
        header: header,
        expectDataType: expectDataType,
        connectTimeout: 15000,
        readTimeout: timeoutMs,
        usingProtocol: http.HttpProtocol.HTTP1_1
      }
      if (body !== undefined) {
        options.extraData = body
      }
      const response: http.HttpResponse = await client.request(this.buildUrl(path), options)
      out.status = response.responseCode
      out.ok = response.responseCode >= 200 && response.responseCode < 300
      if (response.result instanceof ArrayBuffer) {
        out.body = response.result as ArrayBuffer
        // Error bodies arrive as ArrayBuffers (ARRAY_BUFFER mode); decode small
        // ones so the rejection reason (XML text) reaches the logs.
        if (!out.ok && out.body.byteLength > 0 && out.body.byteLength <= 4096) {
          try {
            const decoder: util.TextDecoder = new util.TextDecoder('utf-8')
            out.bodyText = decoder.decodeToString(new Uint8Array(out.body))
          } catch (_decodeError) {
          }
        }
      } else if (typeof response.result === 'string') {
        out.bodyText = response.result as string
      }
      try {
        const respHeaders: Record<string, string> =
          response.header as Record<string, string>
        if (respHeaders) {
          for (const key of Object.keys(respHeaders)) {
            out.headers[key.toLowerCase()] = respHeaders[key]
          }
        }
      } catch (_headerError) {
      }
    } catch (e) {
      out.errorMessage = (e as Error).message
      hilog.warn(DOMAIN, TAG, `${method} ${path} failed: ${(e as Error).message}`)
    } finally {
      client.destroy()
    }
    return out
  }

  /** PUT with an optimistic-concurrency precondition. A stale ETag gets
   * HTTP 412 so the caller can re-pull and merge before retrying. */
  async putBufferIfMatch(path: string, data: ArrayBuffer, etag: string): Promise<WebDavResponse> {
    if (etag.length === 0) {
      return this.putBuffer(path, data)
    }
    return this.requestWithExtraHeader(http.RequestMethod.PUT, path,
      http.HttpDataType.ARRAY_BUFFER, data, 600000, { 'If-Match': etag })
  }

  /** Small text resources (the sync manifest). Returns null on HTTP 404. */
  async getText(path: string): Promise<WebDavResponse | null> {
    const response: WebDavResponse = await this.request(http.RequestMethod.GET, path,
      http.HttpDataType.STRING, undefined, 30000)
    if (response.status === 404) {
      return null
    }
    return response
  }

  /** Large binary resources (the library archive). Returns null on HTTP 404. */
  async getBuffer(path: string): Promise<WebDavResponse | null> {
    const response: WebDavResponse = await this.request(http.RequestMethod.GET, path,
      http.HttpDataType.ARRAY_BUFFER, undefined, 600000)
    if (response.status === 404) {
      return null
    }
    return response
  }

  async putBuffer(path: string, data: ArrayBuffer): Promise<WebDavResponse> {
    return this.request(http.RequestMethod.PUT, path,
      http.HttpDataType.ARRAY_BUFFER, data, 600000)
  }

  /** Existence probe without downloading the body. Returns null on 404. */
  async head(path: string): Promise<WebDavResponse | null> {
    const response: WebDavResponse = await this.request(http.RequestMethod.HEAD, path,
      http.HttpDataType.STRING, undefined, 30000)
    if (response.status === 404) {
      return null
    }
    return response
  }

  /** WebDAV DELETE. Returns the response; 404 is reported so callers can
   * treat an already-absent resource as success. */
  async delete(path: string): Promise<WebDavResponse> {
    return this.request(http.RequestMethod.DELETE, path,
      http.HttpDataType.STRING, undefined, 60000)
  }

  async putText(path: string, text: string): Promise<WebDavResponse> {
    return this.request(http.RequestMethod.PUT, path,
      http.HttpDataType.ARRAY_BUFFER,
      new util.TextEncoder().encodeInto(text).buffer as ArrayBuffer, 60000)
  }

  private decodeXmlText(text: string): string {
    return text.replace(new RegExp('&amp;', 'g'), '&')
      .replace(new RegExp('&lt;', 'g'), '<')
      .replace(new RegExp('&gt;', 'g'), '>')
      .replace(new RegExp('&quot;', 'g'), '"')
      .replace(new RegExp('&#39;', 'g'), "'")
  }

  /** List the direct children of a WebDAV collection. */
  async listCollection(path: string): Promise<WebDavListResult> {
    const out: WebDavListResult = new WebDavListResult()
    let session: rcp.Session | null = null
    try {
      session = rcp.createSession()
      let url: string = this.buildUrl(path)
      if (!url.endsWith('/')) url += '/'
      const body: string = '<?xml version="1.0" encoding="utf-8"?>' +
        '<d:propfind xmlns:d="DAV:"><d:prop><d:resourcetype/></d:prop></d:propfind>'
      const request: rcp.Request = new rcp.Request(url, 'PROPFIND', {
        'authorization': await this.basicAuth(),
        'depth': '1',
        'content-type': 'application/xml; charset=utf-8'
      }, body)
      const response: rcp.Response = await session.fetch(request)
      out.status = response.statusCode
      out.ok = response.statusCode >= 200 && response.statusCode < 300
      if (!out.ok || response.body === undefined) return out
      const xmlText: string = util.TextDecoder.create().decodeToString(
        new Uint8Array(response.body))
      const responsePattern: RegExp = new RegExp(
        '<(?:[A-Za-z0-9_-]+:)?response\\b[\\s\\S]*?<\\/(?:[A-Za-z0-9_-]+:)?response>', 'gi')
      const hrefPattern: RegExp = new RegExp(
        '<(?:[A-Za-z0-9_-]+:)?href\\b[^>]*>([\\s\\S]*?)<\\/(?:[A-Za-z0-9_-]+:)?href>', 'i')
      const collectionPattern: RegExp = new RegExp(
        '<(?:[A-Za-z0-9_-]+:)?collection(?:\\s[^>]*)?\\s*\\/?>', 'i')
      const blocks: Array<string> = xmlText.match(responsePattern) ?? []
      for (let i: number = 0; i < blocks.length; i++) {
        // Depth:1 responses include the requested collection itself first.
        if (i === 0) continue
        const hrefMatch: RegExpMatchArray | null = blocks[i].match(hrefPattern)
        if (hrefMatch === null || hrefMatch.length < 2) continue
        let href: string = this.decodeXmlText(hrefMatch[1]).trim()
        try {
          href = decodeURIComponent(href)
        } catch (_decodeError) {
        }
        while (href.endsWith('/')) href = href.substring(0, href.length - 1)
        const slash: number = href.lastIndexOf('/')
        const name: string = slash >= 0 ? href.substring(slash + 1) : href
        if (name.length === 0) continue
        const entry: WebDavEntry = new WebDavEntry()
        entry.name = name
        entry.isCollection = collectionPattern.test(blocks[i])
        out.entries.push(entry)
      }
    } catch (e) {
      out.errorMessage = (e as Error).message
      hilog.warn(DOMAIN, TAG, `PROPFIND ${path} failed: ${(e as Error).message}`)
    } finally {
      session?.close()
    }
    return out
  }

  /**
   * WebDAV MKCOL via Remote Communication Kit — NetworkKit http only exposes
   * the standard method enum, while RCP accepts arbitrary method strings.
   * Creates the collection at `path`; returns 405 when it already exists.
   * Falls back to a NetworkKit request with a cast custom method when RCP is
   * unavailable (e.g. on emulator images without HMS runtime).
   */
  async makeCollection(path: string): Promise<WebDavResponse> {
    const primary: WebDavResponse = await this.makeCollectionViaRcp(path)
    if (primary.status > 0) {
      return primary
    }
    // RCP path produced no HTTP status (init/transport failure) — retry over
    // NetworkKit with the custom verb forced through the enum.
    return this.makeCollectionViaHttp(path)
  }

  private async makeCollectionViaRcp(path: string): Promise<WebDavResponse> {
    const out: WebDavResponse = new WebDavResponse()
    let session: rcp.Session | null = null
    try {
      session = rcp.createSession()
      let url: string = this.buildUrl(path)
      if (!url.endsWith('/')) {
        url += '/'
      }
      const request: rcp.Request = new rcp.Request(url, 'MKCOL', {
        'authorization': await this.basicAuth()
      })
      const response: rcp.Response = await session.fetch(request)
      out.status = response.statusCode
      out.ok = response.statusCode >= 200 && response.statusCode < 300
    } catch (e) {
      out.errorMessage = (e as Error).message
      hilog.warn(DOMAIN, TAG, `MKCOL(rcp) ${path} failed: ${(e as Error).message}`)
    } finally {
      session?.close()
    }
    return out
  }

  private async makeCollectionViaHttp(path: string): Promise<WebDavResponse> {
    const out: WebDavResponse = new WebDavResponse()
    const client: http.HttpRequest = http.createHttp()
    try {
      let url: string = this.buildUrl(path)
      if (!url.endsWith('/')) {
        url += '/'
      }
      const options: http.HttpRequestOptions = {
        // Custom verb forced through the enum: NetworkKit forwards the method
        // string to its native transport, so WebDAV verbs do go out as-is.
        method: 'MKCOL' as Object as http.RequestMethod,
        header: {
          'Authorization': await this.basicAuth()
        },
        connectTimeout: 15000,
        readTimeout: 30000
      }
      const response: http.HttpResponse = await client.request(url, options)
      out.status = response.responseCode
      out.ok = response.responseCode >= 200 && response.responseCode < 300
    } catch (e) {
      out.errorMessage = (e as Error).message
      hilog.warn(DOMAIN, TAG, `MKCOL(http) ${path} failed: ${(e as Error).message}`)
    } finally {
      client.destroy()
    }
    return out
  }
}
