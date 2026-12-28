import { http } from '@kit.NetworkKit'
import { rcp } from '@kit.RemoteCommunicationKit'
import { util } from '@kit.ArkTS'
import { hilog } from '@kit.PerformanceAnalysisKit'

const TAG: string = 'WebDavClient'
const DOMAIN: number = 0xA000
/** Identifies the app to WebDAV edges: Jianguoyun's CDN (Wangsu) rejects
 * anonymous-UA clients on large transfers. Keep in step with versionName. */
const USER_AGENT: string = 'Citeora/2.5.1'

export class WebDavResponse {
  status: number = 0
  ok: boolean = false
  bodyText: string = ''
  body: ArrayBuffer = new ArrayBuffer(0)
  errorMessage: string = ''
  /** Populated locally only when a legacy multipart archive was read. */
  legacyIndexText: string = ''
  legacyIndexTag: string = ''
  legacyPartDigests: string[] = []
  /** Number of verified parts in the forward and reverse publication passes. */
  legacyVerifiedParts: number = 0
  /** Canonical item whose historical address is being resumed. */
  legacyOwner: string = ''
  legacyPartTags: string[] = []
  legacyPublicationIf: string = ''
  legacyPublicationReserve: number = 0
  /** Huawei committed the new target but still needs to retire its predecessor. */
  retirementPending: boolean = false
  budgetPaused: boolean = false
  /** Response headers (lower-cased names) captured for Range downloads. */
  headers: Record<string, string> = {}
}

export class WebDavEntry {
  name: string = ''
  isCollection: boolean = false
  etag: string = ''
}

export class WebDavListResult {
  status: number = 0
  ok: boolean = false
  targetStatus: number = 0
  // A 207 can contain usable entries alongside individual failures.
  // Callers deciding that a child is absent need the latter as well.
  partial: boolean = false
  backoffStatus: number = 0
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
  static budgetExhausted(reserve: number = 0): boolean {
    return WebDavClient.windowUsage() + reserve >= WebDavClient.REQUEST_BUDGET
  }

  static windowUsage(): number {
    return Date.now() - WebDavClient.requestWindowStart > WebDavClient.REQUEST_WINDOW_MS ? 0 : WebDavClient.requestCount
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
    const out: WebDavResponse = new WebDavResponse()
    if (WebDavClient.budgetExhausted()) {
      out.budgetPaused = true
      return out
    }
    WebDavClient.noteRequest()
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
    timeoutMs: number = 60000, etag: string = ''): Promise<WebDavResponse> {
    const headers: Record<string, string> = { 'Range': `bytes=${start}-${end}` }
    if (etag.length > 0) headers['If-Match'] = etag
    return this.requestWithExtraHeader(http.RequestMethod.GET, path,
      http.HttpDataType.ARRAY_BUFFER, undefined, timeoutMs, headers)
  }

  private async requestWithExtraHeader(method: http.RequestMethod, path: string,
    expectDataType: http.HttpDataType, body: ArrayBuffer | undefined,
    timeoutMs: number, extra: Record<string, string>): Promise<WebDavResponse> {
    const out: WebDavResponse = new WebDavResponse()
    if (WebDavClient.budgetExhausted()) {
      out.budgetPaused = true
      return out
    }
    WebDavClient.noteRequest()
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

  /** Only a single strong entity tag can guard a write to an existing archive. */
  static isStrongEtag(etag: string): boolean {
    return /^"[^"\x00-\x20\x7f]*"$/.test(etag)
  }

  /** Require a server that enforces tagged conditions on other resources.
   * A compliant server must reject the contradictory condition on the index
   * probe. A plain HTTP endpoint can silently ignore WebDAV's If header.
   * Null indicates the list can be retried with fewer conditions. */
  async taggedPartCondition(remote: string, tags: Map<number, string>): Promise<string | null> {
    let condition: string = ''
    let probe: string = ''
    for (const index of Array.from(tags.keys())) {
      const tag: string = tags.get(index) ?? ''
      const url: string = this.buildUrl(remote + '.p' + index.toString())
      if (!WebDavClient.isStrongEtag(tag) || /[\[\]]/.test(tag) || /[<>\s]/.test(url)) return ''
      if (!probe) probe = '<' + url + '> ([' + tag + '] Not [' + tag + '])'
      condition += (condition ? ' ' : '') + '<' + url + '> ([' + tag + '])'
      if (condition.length > 8192) return null
    }
    if (!probe) return ''
    const response: WebDavResponse = await this.requestWithExtraHeader(http.RequestMethod.HEAD,
      remote + '.idx', http.HttpDataType.STRING, undefined, 30000, { 'If': probe })
    if (response.status === 503 || response.status === 409) throw new Error('HTTP ' + response.status.toString())
    return response.status === 412 ? condition : ''
  }

  /** Empty etag means create only. Neither branch can overwrite a newer version. */
  async putBufferIfMatch(path: string, data: ArrayBuffer, etag: string,
    conditions: string = ''): Promise<WebDavResponse> {
    if (etag && !WebDavClient.isStrongEtag(etag)) {
      throw new Error('WebDAV 未提供有效的强 ETag，已暂停上传以防覆盖云端修改')
    }
    const headers: Record<string, string> = {}
    if (etag) headers['If-Match'] = etag
    else headers['If-None-Match'] = '*'
    if (conditions) headers['If'] = conditions
    return this.requestWithExtraHeader(http.RequestMethod.PUT, path,
      http.HttpDataType.ARRAY_BUFFER, data, 600000, headers)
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
  async head(path: string, conditions: string = ''): Promise<WebDavResponse | null> {
    const response: WebDavResponse = conditions ?
      await this.requestWithExtraHeader(http.RequestMethod.HEAD, path,
        http.HttpDataType.STRING, undefined, 30000, { 'If': conditions }) :
      await this.request(http.RequestMethod.HEAD, path, http.HttpDataType.STRING, undefined, 30000)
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

  async deleteFileIfMatch(path: string, etag: string, conditions: string = ''): Promise<WebDavResponse> {
    if (!WebDavClient.isStrongEtag(etag)) throw new Error('Missing mirror revision')
    const headers: Record<string, string> = { 'If-Match': etag }
    if (conditions) headers['If'] = conditions
    return this.requestWithExtraHeader(http.RequestMethod.DELETE, path,
      http.HttpDataType.STRING, undefined, 60000, headers)
  }

  async putText(path: string, text: string): Promise<WebDavResponse> {
    return this.request(http.RequestMethod.PUT, path,
      http.HttpDataType.ARRAY_BUFFER,
      new util.TextEncoder().encodeInto(text).buffer as ArrayBuffer, 60000)
  }

  // Square brackets are legal ETag bytes but can be ambiguous in DAV
  // If syntax. For a read-only recheck we can use consecutive HEADs.
  // Writes must still require the stronger, representable condition.
  companionReadCondition(path: string, etag: string): string {
    if (WebDavClient.isStrongEtag(etag) && /[\[\]]/.test(etag)) return ''
    return this.taggedFileCondition(path, etag)
  }

  /** Bind a mirror write to the exact companion revision on the same server. */
  taggedFileCondition(path: string, etag: string): string {
    const url: string = this.buildUrl(path)
    if (!WebDavClient.isStrongEtag(etag) || /[\[\]]/.test(etag) || /[<>\s]/.test(url)) {
      throw new Error('Unverified WebDAV mirror companion revision')
    }
    return '<' + url + '> ([' + etag + '])'
  }

  // RFC 4918 §10.4 encloses a quoted entity-tag in square brackets.
  // Some parsers stop at the first closing bracket inside the quotes.
  // Only retirement probes this syntax, using HEAD in both directions
  // before submitting the positive condition on the actual DELETE.
  retirementCondition(path: string, etag: string, contradictory: boolean = false): string {
    const url: string = this.buildUrl(path)
    if (!WebDavClient.isStrongEtag(etag) || /[<>()\\]/.test(etag) || /[<>\s]/.test(url)) {
      throw new Error('Unverified WebDAV mirror retirement revision')
    }
    const token: string = '[' + etag + ']'
    return '<' + url + '> (' + token + (contradictory ? ' Not ' + token : '') + ')'
  }

  async putTextIfMatch(path: string, text: string, etag: string, conditions: string = ''): Promise<WebDavResponse> {
    return this.putBufferIfMatch(path, new util.TextEncoder().encodeInto(text).buffer as ArrayBuffer, etag, conditions)
  }

  private decodeXmlText(text: string): string {
    return text.replace(/&(amp|lt|gt|quot|apos|#\d+|#x[\da-fA-F]+);/g, (entity: string, name: string): string => {
      if (name === 'amp') return '&'
      if (name === 'lt') return '<'
      if (name === 'gt') return '>'
      if (name === 'quot') return '"'
      if (name === 'apos') return "'"
      const code: number = name.startsWith('#x') ? parseInt(name.substring(2), 16) : parseInt(name.substring(1), 10)
      return code > 0 && code <= 0x10ffff ? String.fromCodePoint(code) : entity
    })
  }

  // Return "/" for the requested resource, a decoded direct child name
  // for a listing, and "" for resources outside the requested collection.
  private collectionMember(url: string, href: string, allowRelative: boolean): string {
    const origin: RegExp = /^https?:\/\/[^/?#]+/i
    const normalizeHost = (value: string): string => {
      const host: string = (value.match(origin)?.[0] ?? '').toLowerCase()
      return host.startsWith('https:') ? host.replace(/:443$/, '') : host.replace(/:80$/, '')
    }
    const host: string = normalizeHost(href)
    if (host && host !== normalizeHost(url)) return ''
    let path: string = href.replace(origin, '')
    // Some Depth: 1 providers send just the child name. Resolve only
    // local references; never infer a successful probe from a relative href.
    if (allowRelative && !host && !path.startsWith('/') && (path.startsWith('./') || !path.includes(':'))) {
      const child: string = path.startsWith('./') ? path.substring(2) : path
      if (!child || child.startsWith('/')) return ''
      path = url.replace(origin, '').replace(/\/+$/, '') + '/' + child
    }
    if (!path.startsWith('/') || path.startsWith('//') || /[?#]/.test(path)) return ''
    const normalize = (value: string): string => value.replace(/\/+$/, '').split('/')
      .map((segment: string): string => encodeURIComponent(decodeURIComponent(segment))).join('/')
    const root: string = normalize(url.replace(origin, ''))
    let resource: string = ''
    try {
      resource = normalize(path)
    } catch (_invalidHref) {
      // An unrelated malformed percent escape must not discard the
      // remaining entries or make a valid collection probe fail.
      return ''
    }
    if (resource === root) return '/'
    if (!resource.startsWith(root + '/')) return ''
    const name: string = decodeURIComponent(resource.substring(root.length + 1))
    return name === '.' || name === '..' || /[\/\\\x00]/.test(name) ? '' : name
  }

  // For a Depth: 0 probe only a DAV:collection on the requested resource
  // in a successful propstat counts. Namespace bindings are scoped, so an
  // extension named "collection" cannot substitute for the DAV property.
  private collectionStatus(xml: string, url: string, result: WebDavListResult, probeOnly: boolean): number {
    const entries: WebDavEntry[] | undefined = probeOnly ? undefined : result.entries
    const fields: string[] = []
    const names: string[] = []
    const bindings: Map<string, string>[] = [new Map<string, string>()]
    let member: string = ''
    let listing: boolean = false
    let legacyPrefix: string | undefined = undefined
    let etag: string = ''
    let propertyTag: string = ''
    let collection: boolean = false
    let propertyStatus: number = 0
    let verified: boolean = false
    let responseStatus: number = 0
    let value: string = ''
    const tokens: string[] = xml.match(/<!--[\s\S]*?-->|<\?[\s\S]*?\?>|<!\[CDATA\[[\s\S]*?\]\]>|<(?:[^<>"']|"[^"]*"|'[^']*')+>|[^<]+/g) ?? []
    for (const token of tokens) {
      if (token.startsWith('<!--') || token.startsWith('<?')) continue
      if (!token.startsWith('<') || token.startsWith('<![CDATA[')) {
        value += token.startsWith('<') ? token.slice(9, -3) : this.decodeXmlText(token)
        continue
      }
      // Capture the entire QName up to an XML delimiter. An ASCII-only
      // match would truncate extension names to a DAV property name.
      const name: string = token.match(/^<\/?([^ \t\r\n\/<>!?="'\[\]]+)/)?.[1] ?? ''
      if (!name || names.length > 64) return 403
      if (!token.startsWith('</')) {
        value = ''
        const scope: Map<string, string> = new Map<string, string>(bindings[bindings.length - 1])
        const attrs: RegExp = /[ \t\r\n]([^ \t\r\n\/<>!?="'\[\]]+)[ \t\r\n]*=[ \t\r\n]*(?:"([^"]*)"|'([^']*)')/g
        let attr: RegExpExecArray | null = attrs.exec(token)
        while (attr) {
          if (attr[1] === 'xmlns' || attr[1].startsWith('xmlns:')) {
            scope.set(attr[1].substring(6), this.decodeXmlText(attr[2] ?? attr[3]))
          }
          attr = attrs.exec(token)
        }
        bindings.push(scope)
        names.push(name)
        const colon: number = name.indexOf(':')
        const prefix: string = colon < 0 ? '' : name.substring(0, colon)
        // Allow legacy Depth: 1 XML only in the spelling used by its
        // undeclared root. A namespaced DAV document may also contain
        // unrelated, unqualified properties named getetag or collection.
        if (names.length === 1) {
          legacyPrefix = entries && !scope.has(prefix) && (prefix === '' || prefix.toLowerCase() === 'd') ?
            prefix : undefined
        }
        const dav: boolean = scope.get(prefix) === 'DAV:' || (prefix === legacyPrefix && !scope.has(prefix))
        fields.push(dav ? name.substring(colon + 1) : '-')
        if (!token.endsWith('/>')) continue
      }
      if (names.pop() !== name) return 403
      const path: string = fields.join('/')
      if (path === 'multistatus') listing = true
      if (path === 'multistatus/response/href') member = this.collectionMember(url, value.trim(), !!entries)
      if (path === 'multistatus/response/propstat/prop/getetag') propertyTag = value.trim()
      if (path.endsWith('/status')) {
        const code: number = Number(value.match(/^\s*HTTP\/[\d.]+\s+(\d{3})\b/i)?.[1] ?? '0')
        if (path === 'multistatus/response/status') responseStatus = code
        if (path === 'multistatus/response/propstat/status') propertyStatus = code
        if ((path === 'multistatus/response/status' || path === 'multistatus/response/propstat/status') &&
          member && (code === 429 || code === 503)) result.backoffStatus = code
      }
      if (path === 'multistatus/response/propstat/prop/resourcetype/collection') collection = true
      if (path === 'multistatus/response/propstat') {
        if ((propertyStatus >= 200 && propertyStatus < 300) || (!!entries && !propertyStatus)) {
          if (collection) verified = true
          if (propertyTag) etag = propertyTag
        }
        propertyTag = ''
        collection = false
        propertyStatus = 0
      }
      if (path === 'multistatus/response') {
        if (entries && (!member || (responseStatus !== 0 && (responseStatus < 200 || responseStatus >= 300)))) {
          result.partial = true
        }
        if (!entries && member === '/') {
          if (responseStatus === 404) return 404
          return verified && (!responseStatus || (responseStatus >= 200 && responseStatus < 300)) ? 200 : 403
        }
        if (entries && member && member !== '/' && (!responseStatus || (responseStatus >= 200 && responseStatus < 300))) {
          const entry: WebDavEntry = new WebDavEntry()
          entry.name = member
          entry.isCollection = verified
          entry.etag = etag
          entries.push(entry)
        }
        member = ''
        etag = ''
        responseStatus = 0
        verified = false
      }
      bindings.pop()
      fields.pop()
    }
    return entries && listing && !names.length ? 200 : 403
  }

  /** List the direct children of a WebDAV collection. */
  async listCollection(path: string, probeOnly: boolean = false): Promise<WebDavListResult> {
    const out: WebDavListResult = new WebDavListResult()
    let session: rcp.Session | null = null
    try {
      session = rcp.createSession()
      let url: string = this.buildUrl(path)
      if (!url.endsWith('/')) url += '/'
      const body: string = '<?xml version="1.0" encoding="utf-8"?>' +
        '<d:propfind xmlns:d="DAV:"><d:prop><d:resourcetype/><d:getetag/></d:prop></d:propfind>'
      const request: rcp.Request = new rcp.Request(url, 'PROPFIND', {
        'authorization': await this.basicAuth(),
        'depth': probeOnly ? '0' : '1',
        'content-type': 'application/xml; charset=utf-8'
      }, body)
      if (WebDavClient.budgetExhausted()) return out
      WebDavClient.noteRequest()
      const response: rcp.Response = await session.fetch(request)
      out.status = response.statusCode
      if (out.status < 200 || out.status >= 300) return out
      if (response.body === undefined) return out
      const xmlText: string = util.TextDecoder.create().decodeToString(
        new Uint8Array(response.body))
      if (probeOnly) {
        out.targetStatus = this.collectionStatus(xmlText, url, out, true)
        out.ok = out.targetStatus === 200
        return out
      }
      out.ok = this.collectionStatus(xmlText, url, out, false) === 200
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
      if (WebDavClient.budgetExhausted()) return out
      WebDavClient.noteRequest()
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
      if (WebDavClient.budgetExhausted()) return out
      WebDavClient.noteRequest()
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
