import { http } from '@kit.NetworkKit'
import { fileIo as fs } from '@kit.CoreFileKit'
import { webview } from '@kit.ArkWeb'
import common from '@ohos.app.ability.common'
import { DoiService } from './DoiService'
import { IeeeService } from './IeeeService'
import { ArxivService } from './ArxivService'
import { JstorService } from './JstorService'
import { CnkiService, CnkiParams } from './CnkiService'
import { WanfangService } from './WanfangService'
import { CqvipService } from './CqvipService'
import { PubMedService } from './PubMedService'
import { DblpService } from './DblpService'
import { SemanticScholarService, S2Result } from './SemanticScholarService'
import { PublisherPdfService } from './PublisherPdfService'
import { RisParser, RisRecord } from './RisParser'
import { BibtexParser } from './BibtexParser'
import { DBHelper } from '../model/DBHelper'
import { LiteratureItem } from '../model/LiteratureItem'
import { Attachment } from '../model/Attachment'
import { ReadStatus } from '../model/ReadStatus'
import { HtmlMetaParser, HtmlMetaResult } from './HtmlMetaParser'
import { CookieManager } from './CookieManager'
import { PreferencesUtil } from '../utils/PreferencesUtil'
import { StorageService } from './StorageService'
import { PdfValidator, PdfValidationResult } from './PdfValidator'
import { hilog } from '@kit.PerformanceAnalysisKit'

const DOMAIN: number = 0xA000
const TAG: string = 'SmartImportService'
const UNPAYWALL_API: string = 'https://api.unpaywall.org/v2/'
const UNPAYWALL_EMAIL: string = 'citeora%40app.example'
const DOC_DIR: string = 'citeora-import'
const MAX_PDF_DOWNLOAD_BYTES: number = 256 * 1024 * 1024
// COMPLIANCE NOTE (accepted risk, product decision 2026-08):
// The desktop-Chrome UA below and the WebView CF-compat fetch for the domains
// listed afterwards intentionally imitate a browser to pass publisher/Cloudflare
// anti-bot checks. This is a functional trade-off: it may be flagged by app
// store review and conflicts with some publishers' ToS, and it breaks whenever
// a site upgrades its checks. Revisit before any store submission.
const USER_AGENT: string = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36'

// Known Cloudflare-protected academic site domains.
// These sites require WebView JS fetch for PDF download (native HTTP gets 403).
const CF_PROTECTED_DOMAINS: string[] = [
  'nature.com',
  'science.org',
  'cell.com',
  'sciencedirect.com',
  'springer.com',
  'link.springer.com',
  'pubs.acs.org',
  'wiley.com',
  'onlinelibrary.wiley.com',
  'biophysj.org',
  'ajhg.org',
  'current-biology.com',
  'neuron.org',
  'immunity.com'
]

export class SmartImportResult {
  articleId: number = 0
  createdNewItem: boolean = false
  status: string = ''
  article: LiteratureItem = new LiteratureItem()
  errorMessage: string = ''
  stage: string = ''
  hexId: string = ''
}

export class SmartImportService {
  private static consumeBrowserMetadata(input: string): HtmlMetaResult {
    const result: HtmlMetaResult = new HtmlMetaResult()
    const raw: string = AppStorage.get<string>('smartImportBrowserMetadata') ?? ''
    AppStorage.setOrCreate<string>('smartImportBrowserMetadata', '')
    if (raw.length === 0) {
      return result
    }
    try {
      hilog.info(DOMAIN, TAG, `consumeBrowserMetadata: raw length=${raw.length}`)
      // ArkTS strict mode: JSON.parse(raw) as Record<string, string> throws
      // "Unexpected Object Prop in JSON" at runtime for dynamic JSON objects.
      // Workaround: parse manually using string extraction instead of JSON.parse.
      const data: Record<string, string> = SmartImportService.parseSimpleJson(raw)
      const sourceUrl: string = data['sourceUrl'] ?? ''
      const inputArnumber: string = IeeeService.extractArnumber(input)
      const sourceArnumber: string = IeeeService.extractArnumber(sourceUrl)
      // Only discard if BOTH input and sourceUrl have an arnumber and they differ.
      // If sourceUrl has no arnumber (e.g. it's a generic IEEE page), the metadata
      // from the WebView is still valuable and should NOT be discarded.
      if (inputArnumber.length > 0 && sourceArnumber.length > 0 && sourceArnumber !== inputArnumber) {
        hilog.warn(DOMAIN, TAG, `consumeBrowserMetadata: ignored metadata from another IEEE document (input=${inputArnumber}, source=${sourceArnumber})`)
        return result
      }
      result.title = HtmlMetaParser.decodeHtmlEntities(data['title'] ?? '')
      result.doi = HtmlMetaParser.decodeHtmlEntities(data['doi'] ?? '')
      result.authors = HtmlMetaParser.decodeHtmlEntities(data['authors'] ?? '')
      result.journal = HtmlMetaParser.decodeHtmlEntities(data['journal'] ?? '')
      result.abstractText = HtmlMetaParser.decodeHtmlEntities(data['abstractText'] ?? '')
      result.pdfUrl = HtmlMetaParser.decodeHtmlEntities(data['pdfUrl'] ?? '')
      result.publicationDate = HtmlMetaParser.decodeHtmlEntities(data['publicationDate'] ?? '')
      result.year = SmartImportService.extractYear(result.publicationDate)
      // Extended fields from enhanced EM parser
      result.volume = HtmlMetaParser.decodeHtmlEntities(data['volume'] ?? '')
      result.issue = HtmlMetaParser.decodeHtmlEntities(data['issue'] ?? '')
      result.firstPage = HtmlMetaParser.decodeHtmlEntities(data['firstPage'] ?? '')
      result.lastPage = HtmlMetaParser.decodeHtmlEntities(data['lastPage'] ?? '')
      result.issn = HtmlMetaParser.decodeHtmlEntities(data['issn'] ?? '')
      result.isbn = HtmlMetaParser.decodeHtmlEntities(data['isbn'] ?? '')
      result.publisher = HtmlMetaParser.decodeHtmlEntities(data['publisher'] ?? '')
      result.language = HtmlMetaParser.decodeHtmlEntities(data['language'] ?? '')
      result.keywords = HtmlMetaParser.decodeHtmlEntities(data['keywords'] ?? '')
      result.pmid = HtmlMetaParser.decodeHtmlEntities(data['pmid'] ?? '')
      result.pii = HtmlMetaParser.decodeHtmlEntities(data['pii'] ?? '')
      result.itemType = HtmlMetaParser.decodeHtmlEntities(data['itemType'] ?? '')
      // Preserve pdfUrl separately for WebView fallback — downloadPdf() may fail on
      // CF-protected sites, and checkWebViewFallback needs the pdfUrl from the WebView
      // to use with WebView's JS fetch (which has CF cookies).
      if (result.pdfUrl.length > 0) {
        AppStorage.setOrCreate<string>('smartImportWebViewPdfUrl', result.pdfUrl)
        hilog.info(DOMAIN, TAG, `consumeBrowserMetadata: saved WebView pdfUrl for fallback: ${result.pdfUrl}`)
      }
      hilog.info(DOMAIN, TAG,
        `consumeBrowserMetadata: title=${result.title.substring(0, 60)}, doi=${result.doi}, itemType=${result.itemType}, volume=${result.volume}`)
      // Log extended fields that cannot be stored in LiteratureItem (per plan decision)
      if (result.volume.length > 0 || result.issue.length > 0 || result.issn.length > 0 ||
        result.isbn.length > 0 || result.pmid.length > 0 || result.pii.length > 0) {
        hilog.info(DOMAIN, TAG,
          `consumeBrowserMetadata: extended fields: vol=${result.volume}, iss=${result.issue}, issn=${result.issn}, isbn=${result.isbn}, pmid=${result.pmid}, pii=${result.pii}`)
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, `consumeBrowserMetadata failed: ${(e as Error).message}`)
    }
    return result
  }

  /**
   * Parse a flat key-value JSON object into Record<string, string>.
   * Prefers the platform JSON.parse — it correctly handles \uXXXX surrogate
   * pairs (emoji, rare CJK) and coerces numbers/booleans, which the legacy
   * string scanner drops or corrupts. The manual scanner below is kept only
   * as a fallback because some ArkTS strict-mode runtimes have thrown
   * "Unexpected Object Prop in JSON" from JSON.parse on WebView payloads.
   */
  static parseSimpleJson(json: string): Record<string, string> {
    try {
      const parsed: Record<string, Object> = JSON.parse(json) as Record<string, Object>
      const result: Record<string, string> = {} as Record<string, string>
      const keys: string[] = Object.keys(parsed)
      for (let i: number = 0; i < keys.length; i++) {
        const value: Object = parsed[keys[i]]
        if (typeof value === 'string') {
          result[keys[i]] = value as string
        } else if (typeof value === 'number') {
          result[keys[i]] = (value as number).toString()
        } else if (typeof value === 'boolean') {
          result[keys[i]] = (value as boolean) ? 'true' : 'false'
        }
        // Nested objects/arrays are skipped — callers only consume flat strings
      }
      return result
    } catch (_e) {
      return SmartImportService.parseSimpleJsonManual(json)
    }
  }

  /**
   * Legacy fallback parser for flat key-value JSON objects.
   * Only supports flat objects with string values.
   */
  private static parseSimpleJsonManual(json: string): Record<string, string> {
    const result: Record<string, string> = {} as Record<string, string>
    // Remove surrounding { }
    let s: string = json.trim()
    if (s.charAt(0) === '{') {
      s = s.substring(1)
    }
    if (s.charAt(s.length - 1) === '}') {
      s = s.substring(0, s.length - 1)
    }
    // State machine: find "key":"value" pairs
    let pos: number = 0
    while (pos < s.length) {
      // Skip whitespace and commas
      while (pos < s.length && (s.charAt(pos) === ' ' || s.charAt(pos) === ',' ||
        s.charAt(pos) === '\n' || s.charAt(pos) === '\r' || s.charAt(pos) === '\t')) {
        pos++
      }
      if (pos >= s.length) {
        break
      }
      // Expect opening quote for key
      if (s.charAt(pos) !== '"') {
        pos++
        continue
      }
      pos++ // skip opening quote
      // Read key
      const keyStart: number = pos
      while (pos < s.length && s.charAt(pos) !== '"') {
        if (s.charAt(pos) === '\\' && pos + 1 < s.length) {
          pos += 2 // skip escaped char
        } else {
          pos++
        }
      }
      const key: string = SmartImportService.unescapeJsonString(s.substring(keyStart, pos))
      pos++ // skip closing quote

      // Skip whitespace and colon
      while (pos < s.length && (s.charAt(pos) === ' ' || s.charAt(pos) === ':' ||
        s.charAt(pos) === '\t')) {
        pos++
      }

      // Expect opening quote for value
      if (pos >= s.length || s.charAt(pos) !== '"') {
        break
      }
      pos++ // skip opening quote
      // Read value
      const valStart: number = pos
      while (pos < s.length && s.charAt(pos) !== '"') {
        if (s.charAt(pos) === '\\' && pos + 1 < s.length) {
          pos += 2 // skip escaped char
        } else {
          pos++
        }
      }
      const value: string = SmartImportService.unescapeJsonString(s.substring(valStart, pos))
      pos++ // skip closing quote

      result[key] = value
    }
    return result
  }

  /** Unescape JSON string: \", \\, \/, \n, \r, \t, \uXXXX */
  private static unescapeJsonString(s: string): string {
    let result: string = ''
    let i: number = 0
    while (i < s.length) {
      if (s.charAt(i) === '\\' && i + 1 < s.length) {
        const next: string = s.charAt(i + 1)
        if (next === '"') {
          result += '"'
          i += 2
        } else if (next === '\\') {
          result += '\\'
          i += 2
        } else if (next === '/') {
          result += '/'
          i += 2
        } else if (next === 'n') {
          result += '\n'
          i += 2
        } else if (next === 'r') {
          result += '\r'
          i += 2
        } else if (next === 't') {
          result += '\t'
          i += 2
        } else if (next === 'u' && i + 5 < s.length) {
          const hex: string = s.substring(i + 2, i + 6)
          const code: number = parseInt(hex, 16)
          if (!isNaN(code) && code > 0) {
            result += String.fromCharCode(code)
          }
          i += 6
        } else {
          result += s.charAt(i)
          i++
        }
      } else {
        result += s.charAt(i)
        i++
      }
    }
    return result
  }

  /** Manual JSON stringify for Record<string, string> — avoids ArkTS JSON.stringify runtime issues. */
  static stringifySimpleJson(obj: Record<string, string>): string {
    let result: string = '{'
    let first: boolean = true
    const keys: string[] = Object.keys(obj)
    for (let i: number = 0; i < keys.length; i++) {
      const key: string = keys[i]
      const value: string = obj[key] ?? ''
      if (!first) {
        result += ','
      }
      first = false
      result += '"' + SmartImportService.escapeJsonString(key) + '":"' + SmartImportService.escapeJsonString(value) + '"'
    }
    result += '}'
    return result
  }

  /** Escape a string for embedding in JSON: quotes, backslash, control chars. */
  private static escapeJsonString(s: string): string {
    let result: string = ''
    for (let i: number = 0; i < s.length; i++) {
      const c: string = s.charAt(i)
      if (c === '"') {
        result += '\\"'
      } else if (c === '\\') {
        result += '\\\\'
      } else if (c === '\n') {
        result += '\\n'
      } else if (c === '\r') {
        result += '\\r'
      } else if (c === '\t') {
        result += '\\t'
      } else {
        result += c
      }
    }
    return result
  }

  private static extractYear(value: string): number {
    for (let index: number = 0; index <= value.length - 4; index++) {
      const year: number = parseInt(value.substring(index, index + 4))
      if (!isNaN(year) && year >= 1800 && year <= 2100) {
        return year
      }
    }
    return 0
  }

  private static mergeHtmlMetadata(preferred: HtmlMetaResult, fallback: HtmlMetaResult): HtmlMetaResult {
    const result: HtmlMetaResult = new HtmlMetaResult()
    result.doi = preferred.doi.length > 0 ? preferred.doi : fallback.doi
    result.title = preferred.title.length > 0 ? preferred.title : fallback.title
    result.authors = preferred.authors.length > 0 ? preferred.authors : fallback.authors
    result.journal = preferred.journal.length > 0 ? preferred.journal : fallback.journal
    result.year = preferred.year > 0 ? preferred.year : fallback.year
    result.abstractText = preferred.abstractText.length > 0 ? preferred.abstractText : fallback.abstractText
    result.pdfUrl = preferred.pdfUrl.length > 0 ? preferred.pdfUrl : fallback.pdfUrl
    result.publicationDate = preferred.publicationDate.length > 0 ?
      preferred.publicationDate : fallback.publicationDate
    // Extended fields — merge from preferred, fallback if empty
    result.volume = preferred.volume.length > 0 ? preferred.volume : fallback.volume
    result.issue = preferred.issue.length > 0 ? preferred.issue : fallback.issue
    result.firstPage = preferred.firstPage.length > 0 ? preferred.firstPage : fallback.firstPage
    result.lastPage = preferred.lastPage.length > 0 ? preferred.lastPage : fallback.lastPage
    result.issn = preferred.issn.length > 0 ? preferred.issn : fallback.issn
    result.isbn = preferred.isbn.length > 0 ? preferred.isbn : fallback.isbn
    result.publisher = preferred.publisher.length > 0 ? preferred.publisher : fallback.publisher
    result.language = preferred.language.length > 0 ? preferred.language : fallback.language
    result.keywords = preferred.keywords.length > 0 ? preferred.keywords : fallback.keywords
    result.pmid = preferred.pmid.length > 0 ? preferred.pmid : fallback.pmid
    result.itemType = preferred.itemType.length > 0 ? preferred.itemType : fallback.itemType
    return result
  }

  static extractDoiFromUrl(input: string): string {
    const trimmed: string = input.trim()
    if (trimmed.length === 0) {
      return ''
    }
    if (SmartImportService.looksLikeDoi(trimmed)) {
      return SmartImportService.normalizeDoi(trimmed)
    }
    const doiOrgIdx: number = trimmed.indexOf('doi.org/')
    if (doiOrgIdx >= 0) {
      const raw: string = trimmed.substring(doiOrgIdx + 8)
      return SmartImportService.normalizeDoi(raw)
    }
    const doiParamIdx: number = trimmed.indexOf('doi=')
    if (doiParamIdx >= 0) {
      const raw: string = trimmed.substring(doiParamIdx + 4)
      const ampIdx: number = raw.indexOf('&')
      const candidate: string = ampIdx >= 0 ? raw.substring(0, ampIdx) : raw
      return SmartImportService.normalizeDoi(candidate)
    }
    const doiSlashIdx: number = trimmed.indexOf('10.')
    if (doiSlashIdx >= 0) {
      const raw: string = trimmed.substring(doiSlashIdx)
      return SmartImportService.normalizeDoi(raw)
    }
    return ''
  }

  private static looksLikeDoi(s: string): boolean {
    return s.startsWith('10.') && s.indexOf('/') > 3
  }

  private static normalizeDoi(raw: string): string {
    let doi: string = raw
    const hashIdx: number = doi.indexOf('#')
    if (hashIdx >= 0) {
      doi = doi.substring(0, hashIdx)
    }
    const qIdx: number = doi.indexOf('?')
    if (qIdx >= 0) {
      doi = doi.substring(0, qIdx)
    }
    doi = doi.trim()
    if (doi.endsWith('/')) {
      doi = doi.substring(0, doi.length - 1)
    }
    if (SmartImportService.looksLikeDoi(doi)) {
      return doi
    }
    return ''
  }

  static async fetchHtmlAndExtractMeta(url: string): Promise<HtmlMetaResult> {
    const result: HtmlMetaResult = new HtmlMetaResult()
    const targetUrl: string = SmartImportService.rewriteWithProxy(url)
    const httpRequest: http.HttpRequest = http.createHttp()
    try {
      const headers: Record<string, string> = {
        'User-Agent': USER_AGENT,
        'Accept': 'text/html,application/xhtml+xml',
        'Accept-Language': 'en-US,en;q=0.9'
      }
      // Primary: read real-time cookies from WebCookieManager (shared with WebView session)
      // This includes CF cf_clearance cookies from the user's active browsing session.
      let cookieSource: string = 'none'
      try {
        const webViewCookies: string = await webview.WebCookieManager.fetchCookie(targetUrl)
        hilog.info(DOMAIN, TAG, `fetchHtml: WebCookieManager returned ${webViewCookies.length} chars for ${targetUrl.substring(0, 60)}`)
        if (webViewCookies.length > 0) {
          headers['Cookie'] = webViewCookies
          cookieSource = 'WebCookieManager'
        }
      } catch (_cookieErr) {
        hilog.warn(DOMAIN, TAG, `fetchHtml: WebCookieManager.fetchCookie failed: ${(_cookieErr as Error).message}`)
      }
      // Fallback: use locally cached cookies from PreferencesUtil
      if (cookieSource === 'none') {
        const localCookies: string = CookieManager.getCookiesForUrl(targetUrl)
        if (localCookies.length > 0) {
          headers['Cookie'] = localCookies
          cookieSource = 'local-cache'
        }
      }
      // Add Referer: same-origin → full URL (Zotero strategy)
      headers['Referer'] = targetUrl
      hilog.info(DOMAIN, TAG, `fetchHtml: requesting ${targetUrl.substring(0, 80)} with cookies from ${cookieSource}`)
      const response: http.HttpResponse = await httpRequest.request(targetUrl, {
        method: http.RequestMethod.GET,
        header: headers,
        expectDataType: http.HttpDataType.STRING,
        connectTimeout: 15000,
        readTimeout: 15000
      })
      hilog.info(DOMAIN, TAG, `fetchHtml: response ${response.responseCode} for ${targetUrl.substring(0, 60)}`)
      if (response.responseCode === 200) {
        const html: string = response.result as string
        hilog.info(DOMAIN, TAG, `fetchHtml: got ${html.length} chars`)
        // Detect Cloudflare/anti-bot challenge pages — they contain no real metadata
        if (SmartImportService.isCloudflareChallenge(html)) {
          hilog.warn(DOMAIN, TAG, `fetchHtml: Cloudflare challenge detected for ${targetUrl}, skipping HTML parsing`)
          return result
        }
        const parsed: HtmlMetaResult = HtmlMetaParser.parse(html)
        result.doi = parsed.doi
        result.title = parsed.title
        result.authors = parsed.authors
        result.journal = parsed.journal
        result.year = parsed.year
        result.abstractText = parsed.abstractText
        result.pdfUrl = parsed.pdfUrl
        result.publicationDate = parsed.publicationDate
        // Extended fields from parseEnhanced are available but not merged here
        // (native HTTP path uses basic parse(); WebView path uses enhanced parseEnhanced)
        hilog.info(DOMAIN, TAG, `fetchHtmlAndExtractMeta: doi=${result.doi}, pdfUrl=${result.pdfUrl.length > 0 ? 'found' : 'none'}`)
      } else if (response.responseCode === 403 || response.responseCode === 503) {
        // 403/503 often indicates Cloudflare block
        hilog.warn(DOMAIN, TAG, `fetchHtml returned ${response.responseCode} (possible anti-bot block) for ${targetUrl}`)
      } else {
        hilog.warn(DOMAIN, TAG, `fetchHtml returned ${response.responseCode} for ${targetUrl}`)
      }
    } catch (e) {
      hilog.error(DOMAIN, TAG, `fetchHtmlAndExtractMeta failed: ${(e as Error).message}`)
    } finally {
      httpRequest.destroy()
    }
    return result
  }

  /**
   * Detect whether an HTML response is a Cloudflare or similar anti-bot challenge page.
   * These pages contain no real citation metadata and should not be parsed.
   */
  private static isCloudflareChallenge(html: string): boolean {
    // Cloudflare JS Challenge indicators
    if (html.indexOf('cf-browser-verification') >= 0) {
      return true
    }
    if (html.indexOf('cf_chl_opt') >= 0) {
      return true
    }
    if (html.indexOf('challenge-platform') >= 0) {
      return true
    }
    // Cloudflare Ray ID in a challenge context
    if (html.indexOf('Just a moment') >= 0 && html.indexOf('cf-') >= 0) {
      return true
    }
    // PerimeterX / other bot detection
    if (html.indexOf('_pxCaptcha') >= 0) {
      return true
    }
    if (html.indexOf('PX201') >= 0 && html.indexOf('captcha') >= 0) {
      return true
    }
    // Akamai Bot Manager
    if (html.indexOf('akamai-sw') >= 0 && html.indexOf('challenge') >= 0) {
      return true
    }
    // Generic: short HTML with "checking your browser" and no citation meta
    if (html.length < 5000 && html.indexOf('checking your browser') >= 0) {
      return true
    }
    // Short HTML with no citation meta but with anti-bot keywords
    if (html.length < 3000 && html.indexOf('enable JavaScript') >= 0 &&
      html.indexOf('citation_') < 0 && html.indexOf('dc.title') < 0) {
      return true
    }
    return false
  }

  static async smartImport(input: string, context: common.UIAbilityContext,
    sourceArticleId: number = 0): Promise<SmartImportResult> {
    const result: SmartImportResult = new SmartImportResult()
    const trimmed: string = input.trim()
    if (trimmed.length === 0) {
      result.status = 'error'
      result.errorMessage = '请输入 DOI 或论文链接'
      return result
    }

    // Category selection and confirmation are owned by SmartImportDialog.
    // Never write BibTeX records from this lower-level service: doing so used
    // to create uncategorized records before the user clicked Confirm.
    if (BibtexParser.looksLikeBibtex(trimmed)) {
      result.status = 'error'
      result.errorMessage = 'BibTeX must be confirmed in the import dialog'
      return result
    }

    result.stage = 'extracting'
    let doi: string = SmartImportService.extractDoiFromUrl(trimmed)
    let htmlResult: HtmlMetaResult = SmartImportService.consumeBrowserMetadata(trimmed)
    let publisherPageUrl: string = ''

    const isUrl: boolean = trimmed.indexOf('http://') === 0 || trimmed.indexOf('https://') === 0
    const looksLikePdfUrl: boolean = SmartImportService.looksLikePdfUrl(trimmed)
    const isIeee: boolean = isUrl && IeeeService.isIeeeUrl(trimmed)
    const isArxiv: boolean = isUrl && ArxivService.isArxivUrl(trimmed)
    let ieeeArnumber: string = ''
    let arxivId: string = ''

    // Zotero-style: EM (Embedded Metadata) is the primary and most reliable source.
    // If the WebView already captured a DOI from citation_doi, use it immediately.
    if (doi.length === 0 && htmlResult.doi.length > 0) {
      doi = SmartImportService.normalizeDoi(htmlResult.doi)
      hilog.info(DOMAIN, TAG, `smartImport: using DOI from EM (WebView): ${doi}`)
    }
    if (htmlResult.title.length > 0) {
      hilog.info(DOMAIN, TAG, `smartImport: EM title=${htmlResult.title.substring(0, 80)}`)
    }

    // Step 1: Extract IEEE arnumber from any IEEE URL (document, stamp, abstract, etc.)
    if (isIeee) {
      ieeeArnumber = IeeeService.extractArnumber(trimmed)
      hilog.info(DOMAIN, TAG, `smartImport: IEEE URL detected, arnumber=${ieeeArnumber}`)
    }

    // Step 1b: Extract arXiv ID from arXiv URL
    if (isArxiv) {
      arxivId = ArxivService.extractArxivId(trimmed)
      hilog.info(DOMAIN, TAG, `smartImport: arXiv URL detected, arxivId=${arxivId}`)
    }

    // Detect Springer/ACS URLs for RIS-based metadata
    const inputLower: string = trimmed.toLowerCase()
    const isSpringer: boolean = isUrl && (inputLower.indexOf('springer.com') >= 0 || inputLower.indexOf('link.springer.com') >= 0)
    const isAcs: boolean = isUrl && inputLower.indexOf('pubs.acs.org') >= 0
    const isJstor: boolean = isUrl && inputLower.indexOf('jstor.org') >= 0
    const isScienceDirect: boolean = isUrl && inputLower.indexOf('sciencedirect.com') >= 0
    const isCellPress: boolean = isUrl && (
      inputLower.indexOf('cell.com/') >= 0 ||
      inputLower.indexOf('biophysj.org/') >= 0 ||
      inputLower.indexOf('ajhg.org/') >= 0 ||
      inputLower.indexOf('structurejournal.org/') >= 0 ||
      inputLower.indexOf('molecular-cell.org/') >= 0 ||
      inputLower.indexOf('developmental-cell.org/') >= 0 ||
      inputLower.indexOf('cancer-cell.org/') >= 0 ||
      inputLower.indexOf('immunity.com/') >= 0 ||
      inputLower.indexOf('neuron.org/') >= 0 ||
      inputLower.indexOf('current-biology.com/') >= 0
    )
    const isNature: boolean = isUrl && inputLower.indexOf('nature.com') >= 0
    const isHighWire: boolean = isUrl && (
      inputLower.indexOf('science.org') >= 0 ||
      inputLower.indexOf('pnas.org') >= 0 ||
      inputLower.indexOf('jamanetwork.com') >= 0 ||
      inputLower.indexOf('bmj.com') >= 0
    )
    // Chinese literature databases
    const isCnki: boolean = isUrl && (inputLower.indexOf('cnki.net') >= 0 || inputLower.indexOf('cnki.com.cn') >= 0)
    const isWanfang: boolean = isUrl && inputLower.indexOf('wanfangdata.com.cn') >= 0
    const isCqvip: boolean = isUrl && (inputLower.indexOf('qikan.cqvip.com') >= 0 || inputLower.indexOf('cqvip.com') >= 0)
    // English databases / search engines
    const isPubMed: boolean = isUrl && (inputLower.indexOf('ncbi.nlm.nih.gov/pubmed') >= 0 || inputLower.indexOf('pubmed.ncbi.nlm.nih.gov') >= 0)
    const isDblp: boolean = isUrl && inputLower.indexOf('dblp.org') >= 0
    const isSemanticScholar: boolean = isUrl && inputLower.indexOf('semanticscholar.org') >= 0

    // Citation/history sub-pages may expose navigation titles instead of the paper title.
    // Always read metadata from the canonical IEEE document page.
    const metadataPageUrl: string = isIeee && ieeeArnumber.length > 0 ?
      IeeeService.getCanonicalDocumentUrl(ieeeArnumber) : trimmed

    // Step 2: Try to find DOI from HTML meta (for non-PDF URLs)
    // Zotero-style: skip fetchHtmlAndExtractMeta when EM already has DOI.
    // CF-protected sites (Cell, Nature, Science) return 403 for native HTTP,
    // so this step is useless for them. Only fetch when we have no DOI from EM.
    if (doi.length === 0 && isUrl && !looksLikePdfUrl) {
      hilog.info(DOMAIN, TAG, 'smartImport: no DOI from EM or URL, fetching HTML for meta extraction')
      const fetchedHtmlResult: HtmlMetaResult = await SmartImportService.fetchHtmlAndExtractMeta(metadataPageUrl)
      htmlResult = SmartImportService.mergeHtmlMetadata(htmlResult, fetchedHtmlResult)
      if (htmlResult.doi.length > 0) {
        doi = SmartImportService.normalizeDoi(htmlResult.doi)
        hilog.info(DOMAIN, TAG, `smartImport: extracted DOI from HTML: ${doi}`)
      }
    }

    // Never infer an IEEE DOI by fuzzy-searching the numeric URL. Crossref may return
    // an unrelated first result; direct IEEE/page metadata below remains authoritative.

    // Step 4: For non-IEEE URLs with title from HTML, try CrossRef search by title
    if (doi.length === 0 && !isIeee && isUrl && !looksLikePdfUrl && htmlResult.title.length > 0) {
      hilog.info(DOMAIN, TAG, 'smartImport: trying CrossRef search by title')
      const foundDoi: string = await DoiService.searchDoiByQuery(htmlResult.title)
      if (foundDoi.length > 0) {
        doi = foundDoi
        hilog.info(DOMAIN, TAG, `smartImport: CrossRef search found DOI by title: ${doi}`)
      }
    }

    // Step 4b: When HTML scraping failed (e.g. Cloudflare challenge) and we have no DOI
    // and no title, try Crossref URL search as a last resort before metadata fetching.
    // Zotero never does this — CrossRef URL search with article IDs like S0092-8674(26)00647-1
    // is extremely unreliable (the ISSN part matches unrelated papers).
    // Only use if we have at least a journal title to validate the result.
    if (doi.length === 0 && !isIeee && isUrl && !looksLikePdfUrl &&
      htmlResult.title.length === 0 && htmlResult.doi.length === 0 &&
      htmlResult.journal.length > 0) {
      hilog.info(DOMAIN, TAG, 'smartImport: no DOI or title, trying CrossRef journal+URL search')
      // Search by journal title + URL-derived terms for better precision
      const foundDoi: string = await DoiService.searchDoiByQuery(htmlResult.journal)
      if (foundDoi.length > 0) {
        doi = foundDoi
        hilog.info(DOMAIN, TAG, `smartImport: CrossRef journal search found DOI: ${doi}`)
      }
    }
    // Last resort: if we still have nothing and no journal, skip URL search entirely
    // rather than risk matching an unrelated paper. The metadata step below will
    // create a minimal record from the URL.

    // For IEEE, an exact page title is a safe Crossref fallback; the numeric URL alone is not.
    if (doi.length === 0 && isIeee && htmlResult.title.length > 0) {
      const exactDoi: string = await DoiService.searchDoiByExactTitle(htmlResult.title)
      if (exactDoi.length > 0) {
        doi = exactDoi
      }
    }

    result.stage = 'fetching_metadata'
    let article: LiteratureItem = new LiteratureItem()
    let gotMetadata: boolean = false

    hilog.info(DOMAIN, TAG,
      `smartImport: metadata strategy — ieee=${isIeee}, arxiv=${isArxiv}, springer=${isSpringer}, acs=${isAcs}, jstor=${isJstor}, cnki=${isCnki}, wanfang=${isWanfang}, cqvip=${isCqvip}, pubmed=${isPubMed}, dblp=${isDblp}, s2=${isSemanticScholar}, doi=${doi.length > 0}`)

    // Step 5A: IEEE metadata via BibTeX API (priority for IEEE URLs)
    if (!gotMetadata && isIeee && ieeeArnumber.length > 0) {
      hilog.info(DOMAIN, TAG, `smartImport: fetching metadata via IEEE BibTeX API for arnumber=${ieeeArnumber}`)
      const ieeeArticle: LiteratureItem | null = await IeeeService.fetchMetadataByArnumber(ieeeArnumber)
      if (ieeeArticle !== null) {
        article = ieeeArticle
        gotMetadata = true
        publisherPageUrl = 'https://ieeexplore.ieee.org/document/' + ieeeArnumber
        hilog.info(DOMAIN, TAG, 'smartImport: got metadata from IEEE BibTeX API')
      }
    }

    // Step 5A2: arXiv metadata via arXiv API
    if (!gotMetadata && isArxiv && arxivId.length > 0) {
      hilog.info(DOMAIN, TAG, `smartImport: fetching metadata via arXiv API for id=${arxivId}`)
      const arxivArticle: LiteratureItem | null = await ArxivService.fetchMetadataByArxivId(arxivId)
      if (arxivArticle !== null) {
        article = arxivArticle
        gotMetadata = true
        publisherPageUrl = 'https://arxiv.org/abs/' + arxivId
        hilog.info(DOMAIN, TAG, 'smartImport: got metadata from arXiv API')
      }
    }

    // Step 5A3: Springer RIS endpoint (RIS-first strategy for Springer URLs)
    if (!gotMetadata && isSpringer && doi.length > 0) {
      hilog.info(DOMAIN, TAG, `smartImport: fetching Springer RIS metadata for DOI=${doi}`)
      const risArticle: LiteratureItem | null = await SmartImportService.fetchSpringerRisMetadata(doi)
      if (risArticle !== null) {
        article = risArticle
        gotMetadata = true
        publisherPageUrl = 'https://link.springer.com/article/' + doi
        hilog.info(DOMAIN, TAG, 'smartImport: got metadata from Springer RIS endpoint')
      }
    }

    // Step 5A3b: ScienceDirect/Cell Press RIS API
    // Cell Press uses ScienceDirect backend — both support /sdfe/arp/cite RIS endpoint.
    // When EM didn't capture full metadata (rare but possible), RIS fills the gaps.
    if (!gotMetadata && (isScienceDirect || isCellPress)) {
      const pii: string = SmartImportService.extractPii(trimmed, htmlResult)
      if (pii.length > 0) {
        hilog.info(DOMAIN, TAG, `smartImport: fetching SD/Cell RIS metadata for PII=${pii}`)
        const sdArticle: LiteratureItem | null = await SmartImportService.fetchScienceDirectRisMetadata(pii, trimmed)
        if (sdArticle !== null) {
          article = sdArticle
          gotMetadata = true
          publisherPageUrl = trimmed
          hilog.info(DOMAIN, TAG, 'smartImport: got metadata from ScienceDirect RIS API')
        }
      }
    }

    // Step 5A4: ACS RIS endpoint (RIS-first strategy for ACS URLs)
    if (!gotMetadata && isAcs && doi.length > 0) {
      hilog.info(DOMAIN, TAG, `smartImport: fetching ACS RIS metadata for DOI=${doi}`)
      const acsArticle: LiteratureItem | null = await SmartImportService.fetchAcsRisMetadata(doi)
      if (acsArticle !== null) {
        article = acsArticle
        gotMetadata = true
        publisherPageUrl = 'https://pubs.acs.org/doi/' + doi
        hilog.info(DOMAIN, TAG, 'smartImport: got metadata from ACS RIS endpoint')
      }
    }

    // Step 5A5: JSTOR RIS endpoint (RIS-first strategy for JSTOR URLs)
    if (!gotMetadata && isJstor) {
      const jstorId: string = JstorService.extractJstorId(trimmed)
      if (jstorId.length > 0) {
        hilog.info(DOMAIN, TAG, `smartImport: fetching JSTOR RIS metadata for id=${jstorId}`)
        const jstorArticle: LiteratureItem | null = await JstorService.fetchRisMetadata(jstorId)
        if (jstorArticle !== null) {
          article = jstorArticle
          gotMetadata = true
          publisherPageUrl = 'https://www.jstor.org/stable/' + jstorId
          hilog.info(DOMAIN, TAG, 'smartImport: got metadata from JSTOR RIS endpoint')
        }
      }
    }

    // Step 5A6: CNKI RefWorks export (Chinese literature database)
    if (!gotMetadata && isCnki) {
      const cnkiParams: CnkiParams = CnkiService.extractCnkiParams(trimmed)
      if (cnkiParams.filename.length > 0) {
        hilog.info(DOMAIN, TAG, `smartImport: fetching CNKI RefWorks for filename=${cnkiParams.filename}`)
        const cnkiArticle: LiteratureItem | null = await CnkiService.fetchRefWorksMetadata(cnkiParams, trimmed)
        if (cnkiArticle !== null) {
          article = cnkiArticle
          gotMetadata = true
          publisherPageUrl = trimmed
          hilog.info(DOMAIN, TAG, 'smartImport: got metadata from CNKI RefWorks')
        }
      }
    }

    // Step 5A7: Wanfang RefWorks export (Chinese literature database)
    if (!gotMetadata && isWanfang) {
      // Wanfang needs HTML to extract article ID; try fetching HTML first
      const wfHtmlResult: HtmlMetaResult = await SmartImportService.fetchHtmlAndExtractMeta(trimmed)
      // Fetch the actual HTML for DOM-based extraction
      let wfHtml: string = ''
      try {
        const wfHttpRequest: http.HttpRequest = http.createHttp()
        const wfResponse: http.HttpResponse = await wfHttpRequest.request(trimmed, {
          method: http.RequestMethod.GET,
          header: { 'Accept': 'text/html' },
          expectDataType: http.HttpDataType.STRING,
          connectTimeout: 15000,
          readTimeout: 15000,
        })
        if (wfResponse.responseCode === 200) {
          wfHtml = wfResponse.result as string
        }
        wfHttpRequest.destroy()
      } catch (_e) {
        hilog.warn(DOMAIN, TAG, 'smartImport: Wanfang HTML fetch failed for DOM extraction')
      }

      if (wfHtml.length > 0) {
        // Try DOM extraction first (works without login)
        const wfArticle: LiteratureItem | null = WanfangService.extractFromDom(wfHtml, trimmed)
        if (wfArticle !== null) {
          article = wfArticle
          gotMetadata = true
          publisherPageUrl = trimmed
          hilog.info(DOMAIN, TAG, 'smartImport: got metadata from Wanfang DOM')
        }
      }
      if (!gotMetadata) {
        // Try RefWorks API (needs login cookie)
        const wfId: string = WanfangService.extractArticleId(trimmed, wfHtml)
        if (wfId.length > 0) {
          hilog.info(DOMAIN, TAG, `smartImport: fetching Wanfang RefWorks for id=${wfId}`)
          const wfRefArticle: LiteratureItem | null = await WanfangService.fetchRefWorksMetadata(wfId, trimmed)
          if (wfRefArticle !== null) {
            article = wfRefArticle
            gotMetadata = true
            publisherPageUrl = trimmed
            hilog.info(DOMAIN, TAG, 'smartImport: got metadata from Wanfang RefWorks')
          }
        }
      }
    }

    // Step 5A8: CQVIP RefWorks export + DOM (Chinese literature database)
    if (!gotMetadata && isCqvip) {
      const cqvipId: string = CqvipService.extractArticleId(trimmed)
      // Try RefWorks first (may fail without login)
      if (cqvipId.length > 0) {
        hilog.info(DOMAIN, TAG, `smartImport: fetching CQVIP RefWorks for id=${cqvipId}`)
        const cqvipArticle: LiteratureItem | null = await CqvipService.fetchRefWorksMetadata(cqvipId, trimmed)
        if (cqvipArticle !== null) {
          article = cqvipArticle
          gotMetadata = true
          publisherPageUrl = trimmed
          hilog.info(DOMAIN, TAG, 'smartImport: got metadata from CQVIP RefWorks')
        }
      }
      // Fallback: DOM extraction
      if (!gotMetadata) {
        const cqHtmlResult: HtmlMetaResult = await SmartImportService.fetchHtmlAndExtractMeta(trimmed)
        if (cqHtmlResult.title.length > 0) {
          article.title = cqHtmlResult.title
          article.author = cqHtmlResult.authors
          article.publication = cqHtmlResult.journal
          article.year = cqHtmlResult.year
          article.summary = cqHtmlResult.abstractText
          article.doi = cqHtmlResult.doi.length > 0 ? cqHtmlResult.doi : (doi.length > 0 ? doi : '')
          article.link = trimmed
          gotMetadata = true
          hilog.info(DOMAIN, TAG, 'smartImport: got metadata from CQVIP HTML')
        }
      }
    }

    // Step 5A9: PubMed E-utilities API
    if (!gotMetadata && isPubMed) {
      const pmid: string = PubMedService.extractPmid(trimmed)
      if (pmid.length > 0) {
        hilog.info(DOMAIN, TAG, `smartImport: fetching PubMed metadata for PMID=${pmid}`)
        const pubmedArticle: LiteratureItem | null = await PubMedService.fetchMetadataByPmid(pmid)
        if (pubmedArticle !== null) {
          article = pubmedArticle
          gotMetadata = true
          publisherPageUrl = 'https://pubmed.ncbi.nlm.nih.gov/' + pmid + '/'
          hilog.info(DOMAIN, TAG, 'smartImport: got metadata from PubMed esummary')
        }
      }
    }

    // Step 5A10: DBLP REST API
    if (!gotMetadata && isDblp) {
      const dblpKey: string = DblpService.extractDblpKey(trimmed)
      if (dblpKey.length > 0) {
        hilog.info(DOMAIN, TAG, `smartImport: fetching DBLP metadata for key=${dblpKey}`)
        const dblpArticle: LiteratureItem | null = await DblpService.fetchMetadataByKey(dblpKey)
        if (dblpArticle !== null) {
          article = dblpArticle
          gotMetadata = true
          publisherPageUrl = trimmed
          hilog.info(DOMAIN, TAG, 'smartImport: got metadata from DBLP API')
        }
      }
    }

    // Step 5A11: Semantic Scholar Graph API
    if (!gotMetadata && isSemanticScholar) {
      const s2PaperId: string = SemanticScholarService.extractPaperId(trimmed)
      if (s2PaperId.length > 0) {
        hilog.info(DOMAIN, TAG, `smartImport: fetching S2 metadata for id=${s2PaperId}`)
        const s2Result: S2Result = await SemanticScholarService.fetchMetadataByPaperId(s2PaperId)
        if (s2Result.item !== null) {
          article = s2Result.item
          gotMetadata = true
          publisherPageUrl = trimmed
          // Store S2 OA PDF URL for later use in download chain
          if (s2Result.pdfUrl.length > 0) {
            AppStorage.setOrCreate<string>('s2OaPdfUrl', s2Result.pdfUrl)
          }
          hilog.info(DOMAIN, TAG, 'smartImport: got metadata from Semantic Scholar API')
        }
      }
    }

    // Step 5B: DOI metadata via CrossRef + CSL-JSON
    if (!gotMetadata && doi.length > 0) {
      const fetched: LiteratureItem | null = await DoiService.fetchMetadataByDoiEnhanced(doi)
      if (fetched !== null) {
        article = fetched
        gotMetadata = true
        publisherPageUrl = 'https://doi.org/' + doi
      }
    }

    // Step 5C: EM (WebView metadata) as fallback
    // For CF-protected sites (Cell, SD, Nature, Science), fetchHtml returns 403.
    // But the WebView's runJavaScript can extract citation_* meta tags successfully.
    // htmlResult is populated by consumeBrowserMetadata() which reads from WebView EM.
    if (!gotMetadata && htmlResult.title.length > 0) {
      article.title = htmlResult.title
      article.author = htmlResult.authors
      article.publication = htmlResult.journal
      article.year = htmlResult.year
      article.summary = htmlResult.abstractText
      article.doi = htmlResult.doi.length > 0 ? htmlResult.doi : (doi.length > 0 ? doi : '')
      // Extended EM fields (volume/issue/pages/publisher/keywords)
      if (article.volume.length === 0 && htmlResult.volume.length > 0) {
        article.volume = htmlResult.volume
      }
      if (article.issue.length === 0 && htmlResult.issue.length > 0) {
        article.issue = htmlResult.issue
      }
      if (article.pages.length === 0) {
        if (htmlResult.firstPage.length > 0 && htmlResult.lastPage.length > 0) {
          article.pages = htmlResult.firstPage + '-' + htmlResult.lastPage
        } else if (htmlResult.firstPage.length > 0) {
          article.pages = htmlResult.firstPage
        }
      }
      if (article.publisher.length === 0 && htmlResult.publisher.length > 0) {
        article.publisher = htmlResult.publisher
      }
      if (article.keywords.length === 0 && htmlResult.keywords.length > 0) {
        article.keywords = htmlResult.keywords
      }
      if (article.itemType === 'journalArticle' && htmlResult.itemType.length > 0) {
        article.itemType = htmlResult.itemType
      }
      article.link = isIeee && ieeeArnumber.length > 0 ?
        IeeeService.getCanonicalDocumentUrl(ieeeArnumber) : trimmed
      gotMetadata = true
      hilog.info(DOMAIN, TAG, `smartImport: got metadata from WebView EM, title=${htmlResult.title.substring(0, 60)}`)
    }

    // Step 5C2: HTML meta via fetchHtml (non-CF sites only)
    if (!gotMetadata && isUrl && !looksLikePdfUrl) {
      const fetchedHtmlResult: HtmlMetaResult = await SmartImportService.fetchHtmlAndExtractMeta(metadataPageUrl)
      htmlResult = SmartImportService.mergeHtmlMetadata(htmlResult, fetchedHtmlResult)
      if (htmlResult.title.length > 0) {
        article.title = htmlResult.title
        article.author = htmlResult.authors
        article.publication = htmlResult.journal
        article.year = htmlResult.year
        article.summary = htmlResult.abstractText
        // Extended EM fields
        if (article.volume.length === 0 && htmlResult.volume.length > 0) {
          article.volume = htmlResult.volume
        }
        if (article.issue.length === 0 && htmlResult.issue.length > 0) {
          article.issue = htmlResult.issue
        }
        if (article.pages.length === 0) {
          if (htmlResult.firstPage.length > 0 && htmlResult.lastPage.length > 0) {
            article.pages = htmlResult.firstPage + '-' + htmlResult.lastPage
          } else if (htmlResult.firstPage.length > 0) {
            article.pages = htmlResult.firstPage
          }
        }
        if (article.publisher.length === 0 && htmlResult.publisher.length > 0) {
          article.publisher = htmlResult.publisher
        }
        if (article.keywords.length === 0 && htmlResult.keywords.length > 0) {
          article.keywords = htmlResult.keywords
        }
        if (article.itemType === 'journalArticle' && htmlResult.itemType.length > 0) {
          article.itemType = htmlResult.itemType
        }
        article.link = isIeee && ieeeArnumber.length > 0 ?
          IeeeService.getCanonicalDocumentUrl(ieeeArnumber) : trimmed
        gotMetadata = true
        hilog.info(DOMAIN, TAG, 'smartImport: got metadata from HTML fetch')
      }
    }

    // Step 5D: DOI metadata for stamp.jsp URLs (found DOI via CrossRef search)
    if (!gotMetadata && looksLikePdfUrl && doi.length > 0) {
      const fetched: LiteratureItem | null = await DoiService.fetchMetadataByDoiEnhanced(doi)
      if (fetched !== null) {
        article = fetched
        gotMetadata = true
        publisherPageUrl = 'https://doi.org/' + doi
      }
    }

    // Step 5E: Last resort — minimal record
    if (!gotMetadata) {
      if (doi.length > 0) {
        article.title = doi
        article.doi = doi
        article.link = 'https://doi.org/' + doi
      } else if (looksLikePdfUrl) {
        article.title = trimmed
        article.link = isIeee && ieeeArnumber.length > 0 ?
          IeeeService.getCanonicalDocumentUrl(ieeeArnumber) : trimmed
      } else {
        result.status = 'error'
        result.errorMessage = '无法获取文献信息，请检查输入是否为有效的 DOI 或论文页面链接'
        result.stage = 'done'
        return result
      }
    } else {
      if (article.doi.length === 0 && doi.length > 0) {
        article.doi = doi
      }
      if (article.link.length === 0 && doi.length > 0) {
        article.link = 'https://doi.org/' + doi
      }
      if (article.link.length === 0 && isUrl) {
        article.link = trimmed
      }
    }
    if (isIeee && ieeeArnumber.length > 0) {
      article.link = IeeeService.getCanonicalDocumentUrl(ieeeArnumber)
    }

    // Resolve duplicates only after authoritative metadata has been built. This also repairs
    // incomplete records created by an earlier page-only import without duplicating its PDF.
    // When sourceArticleId > 0, we are importing from a library article context — the PDF
    // must be attached to that specific article regardless of DOI matching.
    let existing: LiteratureItem | null = null
    if (sourceArticleId > 0) {
      // Source article takes priority — we must attach the PDF to THIS article
      const sourceArticle: LiteratureItem | null = await DBHelper.queryLocalArticleById(sourceArticleId)
      if (sourceArticle !== null) {
        existing = sourceArticle
        hilog.info(DOMAIN, TAG, `smartImport: sourceArticleId=${sourceArticleId} specified, using it as target`)
      }
    }
    if (existing === null && doi.length > 0) {
      existing = await DBHelper.queryLocalArticleByDoi(doi)
    }
    if (existing === null && isIeee && ieeeArnumber.length > 0) {
      existing = await DBHelper.queryLiteratureItemByLink(IeeeService.getCanonicalDocumentUrl(ieeeArnumber))
    }
    // If sourceArticleId pointed to a different article than the DOI match, override
    // with sourceArticleId as target. The DOI-matched article's metadata is already
    // in the `article` variable from the metadata fetch above; the isDuplicate branch
    // will merge it into the target via updateLiteratureItem.
    if (sourceArticleId > 0 && existing !== null && existing.id !== sourceArticleId) {
      const sourceArticle: LiteratureItem | null = await DBHelper.queryLocalArticleById(sourceArticleId)
      if (sourceArticle !== null) {
        hilog.info(DOMAIN, TAG, `smartImport: DOI matched article id=${existing.id} but sourceArticleId=${sourceArticleId} takes priority`)
        existing = sourceArticle
      }
    }
    let isDuplicate: boolean = false
    let existingHasPdf: boolean = false
    if (existing !== null) {
      article.id = existing.id
      article.readStatus = existing.readStatus
      article.isStarred = existing.isStarred
      article.dateAdded = existing.dateAdded
      article.hasPrimaryAttachment = existing.hasPrimaryAttachment
      result.articleId = existing.id
      // Check if the existing article already has a PDF attachment that is
      // actually reachable on disk. A DB-only attachment without a file is
      // not a real duplicate — the PDF may have been lost due to a failed
      // sync or an external storage issue.
      const existingAttach: Attachment | null = await DBHelper.queryPrimaryAttachment(existing.id)
      existingHasPdf = false
      if (existingAttach !== null) {
        const resolvedPath: string = StorageService.resolveAttachmentPath(existingAttach, context)
        if (resolvedPath.length > 0) {
          try {
            if (fs.accessSync(resolvedPath) && fs.statSync(resolvedPath).size > 100) {
              existingHasPdf = true
            }
          } catch (_e) {
            hilog.warn(DOMAIN, TAG, `smartImport: existing attachment file missing at ${resolvedPath}`)
          }
        }
      }
      if (!existingHasPdf && existing.filePath.length > 0) {
        const legacyPath: string = StorageService.resolveLegacyFilePath(existing.filePath, context)
        try {
          if (legacyPath.length > 0 && fs.statSync(legacyPath).size > 100) {
            existingHasPdf = true
          }
        } catch (_e) {
          hilog.warn(DOMAIN, TAG, `smartImport: existing legacy filePath is missing`)
        }
      }
      if (existingHasPdf) {
        // Already has reachable PDF — treat as a true duplicate
        article.filePath = existing.filePath
        article.hasPrimaryAttachment = true
        await DBHelper.updateLiteratureItem(article)
        result.article = article
        result.articleId = article.id
        result.status = 'duplicate'
        result.hexId = existingAttach !== null ? existingAttach.id : ''
        result.stage = 'done'
        if (!await StorageService.syncLibraryStructure(context)) {
          result.status = 'error'
          result.errorMessage = 'PDF 未能发布到所选本地文献目录，请检查目录权限'
        }
        return result
      }
      // DB record exists but file is missing — clean up stale attachment row
      // so the new import can create a fresh one without ON_CONFLICT_REPLACE
      // leaving a phantom entry.
      if (existingAttach !== null) {
        hilog.info(DOMAIN, TAG, `smartImport: removing stale attachment ${existingAttach.id} for article ${existing.id}`)
        await StorageService.deleteAttachmentFiles(existingAttach, context)
        await DBHelper.deleteAttachment(existingAttach.id)
      }
      // Clear the stale filePath so the UI does not show a phantom PDF icon.
      // The filePath will be re-set after a successful PDF download below.
      article.filePath = ''
      article.hasPrimaryAttachment = false
      await DBHelper.updateLiteratureItem(article)
      result.article = article
      // No PDF yet — continue to PDF acquisition and attach to existing article
      isDuplicate = true
      hilog.info(DOMAIN, TAG, `smartImport: existing article id=${existing.id} has no PDF, proceeding to download`)
    }

    if (!isDuplicate) {
      article.readStatus = ReadStatus.Unread
    }

    // === PDF Acquisition ===
    result.stage = 'downloading_pdf'
    let pdfUrl: string = ''

    // Strategy 1: IEEE stamp.jsp → extract real PDF URL from HTML (Zotero approach)
    if (isIeee && ieeeArnumber.length > 0) {
      hilog.info(DOMAIN, TAG, `smartImport: IEEE PDF acquisition via stamp.jsp for arnumber=${ieeeArnumber}`)
      const ieeePdfUrl: string = await IeeeService.fetchPdfUrl(ieeeArnumber)
      if (ieeePdfUrl.length > 0) {
        pdfUrl = ieeePdfUrl
        hilog.info(DOMAIN, TAG, `smartImport: got PDF URL from IEEE stamp.jsp: ${pdfUrl}`)
      }
    }

    // Strategy 1b: arXiv — /abs/ → /pdf/ URL replacement
    if (pdfUrl.length === 0 && isArxiv && arxivId.length > 0) {
      pdfUrl = ArxivService.buildPdfUrl(arxivId)
      hilog.info(DOMAIN, TAG, `smartImport: arXiv PDF URL: ${pdfUrl}`)
    }

    // Strategy 1c: JSTOR — construct pdfplus URL (skip for book items)
    if (pdfUrl.length === 0 && isJstor) {
      const jstorId: string = JstorService.extractJstorId(trimmed)
      if (jstorId.length > 0) {
        pdfUrl = JstorService.buildPdfUrl(jstorId, article.itemType)
        if (pdfUrl.length > 0) {
          hilog.info(DOMAIN, TAG, `smartImport: JSTOR PDF URL: ${pdfUrl}`)
        } else {
          hilog.info(DOMAIN, TAG, `smartImport: JSTOR book item ${jstorId}, no PDF URL`)
        }
      }
    }

    // Strategy 2: citation_pdf_url from HTML meta
    if (pdfUrl.length === 0 && htmlResult.pdfUrl.length > 0) {
      pdfUrl = htmlResult.pdfUrl
      hilog.info(DOMAIN, TAG, `smartImport: using citation_pdf_url: ${pdfUrl}`)
    }

    // Strategy 3: Publisher page for citation_pdf_url
    if (pdfUrl.length === 0 && doi.length > 0 && publisherPageUrl.length > 0) {
      hilog.info(DOMAIN, TAG, 'smartImport: trying publisher page for citation_pdf_url')
      const pubHtmlResult: HtmlMetaResult = await SmartImportService.fetchHtmlAndExtractMeta(publisherPageUrl)
      if (pubHtmlResult.pdfUrl.length > 0) {
        pdfUrl = pubHtmlResult.pdfUrl
        hilog.info(DOMAIN, TAG, `smartImport: got citation_pdf_url from publisher: ${pdfUrl}`)
      }
    }

    // Strategy 3b: Construct PDF URL from DOI for known HighWire/publisher sites.
    // When fetchHtmlAndExtractMeta fails (CF-protected or DNS issues),
    // we can directly construct the PDF URL using publisher-specific patterns.
    if (pdfUrl.length === 0 && doi.length > 0) {
      const constructPdfUrl: string = SmartImportService.constructPublisherPdfUrl(
        article.link.length > 0 ? article.link : publisherPageUrl, doi)
      if (constructPdfUrl.length > 0) {
        pdfUrl = constructPdfUrl
        hilog.info(DOMAIN, TAG, `smartImport: constructed PDF URL from DOI: ${pdfUrl}`)
      }
    }

    // Strategy 4: PMC Open Access PDF (PubMed articles)
    if (pdfUrl.length === 0 && isPubMed) {
      const pmid: string = PubMedService.extractPmid(trimmed)
      if (pmid.length > 0) {
        const pmcPdfUrl: string = await PubMedService.fetchPmcPdfUrl(pmid)
        if (pmcPdfUrl.length > 0) {
          pdfUrl = pmcPdfUrl
          hilog.info(DOMAIN, TAG, `smartImport: got PMC OA PDF URL: ${pdfUrl}`)
        }
      }
    }

    // Strategy 4b: Semantic Scholar OA PDF
    if (pdfUrl.length === 0 && isSemanticScholar) {
      const s2OaUrl: string = AppStorage.get<string>('s2OaPdfUrl') ?? ''
      if (s2OaUrl.length > 0) {
        pdfUrl = s2OaUrl
        AppStorage.setOrCreate<string>('s2OaPdfUrl', '')
        hilog.info(DOMAIN, TAG, `smartImport: got S2 OA PDF URL: ${pdfUrl}`)
      }
    }

    // Strategy 5: Unpaywall OA PDF
    if (pdfUrl.length === 0 && doi.length > 0) {
      pdfUrl = await SmartImportService.fetchOaPdfUrl(doi)
      hilog.info(DOMAIN, TAG, `smartImport: Unpaywall PDF URL = ${pdfUrl.length > 0 ? pdfUrl : '(none)'}`)
    }

    // Strategy 6: Direct PDF URL input (non-IEEE)
    if (pdfUrl.length === 0 && looksLikePdfUrl && !isIeee) {
      pdfUrl = trimmed
      hilog.info(DOMAIN, TAG, `smartImport: trying direct PDF URL: ${pdfUrl}`)
    }

    // Download PDF with retries
    let downloadedRelPath: string = ''
    let cfBlocked: boolean = false
    if (pdfUrl.length > 0) {
      const referer: string = publisherPageUrl.length > 0 ? publisherPageUrl :
        (isUrl ? trimmed : ('https://doi.org/' + doi))
      downloadedRelPath = await SmartImportService.downloadPdf(pdfUrl, referer, context)
      // Detect CF 403 block — if native HTTP failed and the site is CF-protected,
      // set up WebView fetch fallback via AppStorage
      if (downloadedRelPath.length === 0 && SmartImportService.isCfProtectedSite(pdfUrl)) {
        cfBlocked = true
        hilog.info(DOMAIN, TAG, `smartImport: native HTTP download failed for CF site, triggering WebView fetch fallback for ${pdfUrl}`)
        AppStorage.setOrCreate<string>('fetchPdfUrl', pdfUrl)
        const hexId: string = await StorageService.generateHexId()
        AppStorage.setOrCreate<string>('fetchPdfHexId', hexId)
      }
    }

    // Proxy retry
    if (downloadedRelPath.length === 0 && pdfUrl.length > 0) {
      const proxyPrefix: string = PreferencesUtil.getProxyPrefix()
      if (proxyPrefix.length > 0) {
        const proxyPdfUrl: string = SmartImportService.rewriteWithProxy(pdfUrl)
        if (proxyPdfUrl !== pdfUrl) {
          hilog.info(DOMAIN, TAG, `smartImport: retrying PDF via proxy: ${proxyPdfUrl}`)
          const referer: string = publisherPageUrl.length > 0 ? publisherPageUrl : trimmed
          downloadedRelPath = await SmartImportService.downloadPdf(proxyPdfUrl, referer, context)
        }
      }
    }

    // Unpaywall OA PDF fallback — when native HTTP and proxy both failed
    if (downloadedRelPath.length === 0 && article.doi.length > 0) {
      hilog.info(DOMAIN, TAG, `smartImport: trying Unpaywall OA resolver for DOI ${article.doi}`)
      const oaPdfUrl: string = await SmartImportService.fetchOaPdfUrl(article.doi)
      if (oaPdfUrl.length > 0) {
        const oaReferer: string = 'https://doi.org/' + article.doi
        downloadedRelPath = await SmartImportService.downloadPdf(oaPdfUrl, oaReferer, context)
        if (downloadedRelPath.length > 0) {
          pdfUrl = oaPdfUrl
          hilog.info(DOMAIN, TAG, `smartImport: got PDF via Unpaywall OA: ${oaPdfUrl}`)
        }
      }
    }

    // Clean up stale CF fallback data if download succeeded by other means
    if (downloadedRelPath.length > 0) {
      AppStorage.setOrCreate<string>('fetchPdfUrl', '')
      AppStorage.setOrCreate<string>('fetchPdfHexId', '')
    }

    // Insert LiteratureItem (only for new articles; duplicates already have their id set)
    let articleId: number = 0
    if (isDuplicate) {
      articleId = existing!.id
    } else {
      articleId = await DBHelper.insertLiteratureItem(article)
      result.articleId = articleId
      result.createdNewItem = articleId > 0
      result.article = article
    }
    article.id = articleId

    // If PDF was downloaded, create Attachment in Storage/HEXID/
    if (downloadedRelPath.length > 0) {
      const hexId: string = await StorageService.generateHexId()
      const sandboxPath: string = downloadedRelPath
      // Validate the downloaded file still exists and is a valid PDF before proceeding
      let downloadValid: boolean = false
      try {
        if (fs.accessSync(sandboxPath)) {
          const stat: fs.Stat = fs.statSync(sandboxPath)
          if (stat.size > 100) {
            downloadValid = true
          } else {
            hilog.warn(DOMAIN, TAG, `smartImport: downloaded file too small (${stat.size} bytes)`)
          }
        } else {
          hilog.warn(DOMAIN, TAG, `smartImport: downloaded file missing at ${sandboxPath}`)
        }
      } catch (e) {
        hilog.error(DOMAIN, TAG, `smartImport: download validation failed: ${(e as Error).message}`)
      }

      if (downloadValid) {
        const attachment: Attachment | null = await StorageService.saveFileToHexStorage(
          hexId, sandboxPath, StorageService.buildPdfFileName(article.title), articleId, context
        )
        if (attachment !== null) {
          // Verify the saved file actually exists in Storage
          const savedPath: string = StorageService.resolveAttachmentPath(attachment, context)
          if (savedPath.length > 0) {
            try {
              const savedStat: fs.Stat = fs.statSync(savedPath)
              if (savedStat.size > 100) {
                try {
                  await DBHelper.insertAttachment(attachment)
                  // Update the article's filePath and hasPrimaryAttachment flag
                  article.filePath = attachment.relativePath
                  article.hasPrimaryAttachment = true
                  await DBHelper.updateLiteratureItem(article)
                  result.hexId = hexId
                  result.status = 'imported_with_pdf'
                  hilog.info(DOMAIN, TAG, `smartImport: PDF attached to article id=${articleId}, size=${savedStat.size}`)
                } catch (e) {
                  // A copied PDF without its attachment row is unreachable and would
                  // silently grow application storage. Roll it back immediately.
                  await StorageService.deleteAttachmentFiles(attachment, context)
                  result.status = 'imported_no_pdf'
                  hilog.error(DOMAIN, TAG, `smartImport: attachment DB insert failed: ${(e as Error).message}`)
                }
              } else {
                hilog.warn(DOMAIN, TAG, `smartImport: saved PDF too small (${savedStat.size} bytes)`)
                await StorageService.deleteAttachmentFiles(attachment, context)
                result.status = 'imported_no_pdf'
              }
            } catch (e) {
              hilog.error(DOMAIN, TAG, `smartImport: saved PDF verification failed: ${(e as Error).message}`)
              await StorageService.deleteAttachmentFiles(attachment, context)
              result.status = 'imported_no_pdf'
            }
          } else {
            hilog.error(DOMAIN, TAG, `smartImport: could not resolve saved PDF path`)
            await StorageService.deleteAttachmentFiles(attachment, context)
            result.status = 'imported_no_pdf'
          }
        } else {
          result.status = 'imported_no_pdf'
          hilog.error(DOMAIN, TAG, `smartImport: failed to save attachment for id=${articleId}`)
        }
      } else {
        result.status = 'imported_no_pdf'
      }
      // The download is only a staging copy and must be removed regardless of
      // whether publishing into authoritative storage succeeds.
      try {
        if (fs.accessSync(sandboxPath)) fs.unlinkSync(sandboxPath)
      } catch (_e) {}
    } else {
      result.status = 'imported_no_pdf'
    }
    if (!await StorageService.syncLibraryStructure(context)) {
      result.status = 'error'
      result.errorMessage = 'PDF 未能发布到所选本地文献目录，请检查目录权限'
    }
    result.stage = 'done'

    hilog.info(DOMAIN, TAG, `smartImport: id=${articleId}, status=${result.status}, doi=${article.doi}`)
    return result
  }

  static looksLikePdfUrl(url: string): boolean {
    const lower: string = url.toLowerCase()
    if (lower.indexOf('.pdf') >= 0) {
      return true
    }
    if (lower.indexOf('stamp.jsp') >= 0) {
      return true
    }
    if (lower.indexOf('arnumber=') >= 0 && lower.indexOf('stamp') >= 0) {
      return true
    }
    if (lower.indexOf('/download/') >= 0 && lower.indexOf('.pdf') >= 0) {
      return true
    }
    if (lower.indexOf('arxiv.org/pdf/') >= 0 || lower.indexOf('/pdf/') >= 0) {
      return true
    }
    return false
  }

  static extractArnumber(url: string): string {
    return IeeeService.extractArnumber(url)
  }

  static extractDocumentId(url: string): string {
    const docIdx: number = url.indexOf('/document/')
    if (docIdx < 0) {
      return ''
    }
    const start: number = docIdx + 10
    let end: number = start
    while (end < url.length && url.charAt(end) >= '0' && url.charAt(end) <= '9') {
      end++
    }
    return end > start ? url.substring(start, end) : ''
  }

  static buildIeeeStampUrl(identifier: string): string {
    if (identifier.length === 0) {
      return ''
    }
    return 'https://ieeexplore.ieee.org/stamp/stamp.jsp?tp=&arnumber=' + identifier
  }

  static async smartImportByDoi(doi: string, context: common.UIAbilityContext,
    sourceArticleId: number = 0): Promise<SmartImportResult> {
    const result: SmartImportResult = new SmartImportResult()
    if (doi.length === 0) {
      result.status = 'error'
      result.errorMessage = 'DOI 不能为空'
      return result
    }

    const existingByDoi: LiteratureItem | null = await DBHelper.queryLocalArticleByDoi(doi)
    let isDuplicate: boolean = false
    // The article to which the PDF should be attached.
    let targetArticle: LiteratureItem | null = null

    // When sourceArticleId > 0, that article takes priority regardless of DOI matching.
    if (sourceArticleId > 0) {
      const sourceArticle: LiteratureItem | null = await DBHelper.queryLocalArticleById(sourceArticleId)
      if (sourceArticle !== null) {
        targetArticle = sourceArticle
        hilog.info(DOMAIN, TAG, `smartImportByDoi: sourceArticleId=${sourceArticleId} specified, using it as target`)
      }
    }

    // If no sourceArticleId specified, fall back to DOI match
    if (targetArticle === null && existingByDoi !== null) {
      targetArticle = existingByDoi
    }

    if (targetArticle !== null) {
      // Check if the target article already has a PDF that is actually reachable on disk.
      const targetAttach: Attachment | null = await DBHelper.queryPrimaryAttachment(targetArticle.id)
      let targetHasPdf: boolean = false
      if (targetAttach !== null) {
        const resolvedPath: string = StorageService.resolveAttachmentPath(targetAttach, context)
        if (resolvedPath.length > 0) {
          try {
            if (fs.accessSync(resolvedPath) && fs.statSync(resolvedPath).size > 100) {
              targetHasPdf = true
            }
          } catch (_e) {
            hilog.warn(DOMAIN, TAG, `smartImportByDoi: target attachment file missing at ${resolvedPath}`)
          }
        }
      }
      if (!targetHasPdf && targetArticle.filePath.length > 0) {
        const legacyPath: string = StorageService.resolveLegacyFilePath(targetArticle.filePath, context)
        try {
          if (legacyPath.length > 0 && fs.statSync(legacyPath).size > 100) {
            targetHasPdf = true
          }
        } catch (_e) {
          hilog.warn(DOMAIN, TAG, `smartImportByDoi: target legacy filePath is missing`)
        }
      }
      if (targetHasPdf) {
        // Already has reachable PDF — treat as a true duplicate
        result.articleId = targetArticle.id
        result.article = targetArticle
        result.status = 'duplicate'
        result.hexId = targetAttach !== null ? targetAttach.id : ''
        result.stage = 'done'
        if (!await StorageService.syncLibraryStructure(context)) {
          result.status = 'error'
          result.errorMessage = 'PDF 未能发布到所选本地文献目录，请检查目录权限'
        }
        return result
      }
      // DB record exists but file is missing — clean up stale attachment row
      if (targetAttach !== null) {
        hilog.info(DOMAIN, TAG, `smartImportByDoi: removing stale attachment ${targetAttach.id} for article ${targetArticle.id}`)
        await StorageService.deleteAttachmentFiles(targetAttach, context)
        await DBHelper.deleteAttachment(targetAttach.id)
      }
      // Clear the stale filePath so the UI does not show a phantom PDF icon.
      if (targetArticle.filePath.length > 0) {
        targetArticle.filePath = ''
        targetArticle.hasPrimaryAttachment = false
        await DBHelper.updateLiteratureItem(targetArticle)
      }
      // No PDF yet — continue to fetch PDF and attach to target article
      isDuplicate = true
      result.articleId = targetArticle.id
      result.article = targetArticle
      hilog.info(DOMAIN, TAG, `smartImportByDoi: target article id=${targetArticle.id} has no PDF, proceeding to download`)
    }

    const isIeeeDoi: boolean = doi.indexOf('10.1109') === 0
    let ieeeArnumber: string = ''

    // For IEEE DOIs, try to get arnumber from CrossRef article-number field
    if (isIeeeDoi) {
      ieeeArnumber = await DoiService.fetchArticleNumberByDoi(doi)
      hilog.info(DOMAIN, TAG, `smartImportByDoi: IEEE DOI, article-number=${ieeeArnumber}`)
    }

    result.stage = 'fetching_metadata'
    let article: LiteratureItem = new LiteratureItem()
    let gotMetadata: boolean = false

    // Step 1: IEEE BibTeX API (priority for IEEE DOIs with known arnumber)
    if (!gotMetadata && isIeeeDoi && ieeeArnumber.length > 0) {
      hilog.info(DOMAIN, TAG, `smartImportByDoi: fetching metadata via IEEE BibTeX API for arnumber=${ieeeArnumber}`)
      const ieeeArticle: LiteratureItem | null = await IeeeService.fetchMetadataByArnumber(ieeeArnumber)
      if (ieeeArticle !== null) {
        article = ieeeArticle
        gotMetadata = true
        hilog.info(DOMAIN, TAG, 'smartImportByDoi: got metadata from IEEE BibTeX API')
      }
    }

    // Step 2: CrossRef + CSL-JSON
    if (!gotMetadata) {
      const fetched: LiteratureItem | null = await DoiService.fetchMetadataByDoiEnhanced(doi)
      if (fetched !== null) {
        article = fetched
        gotMetadata = true
      }
    }

    article.doi = doi
    if (article.title.length === 0) {
      article.title = doi
    }
    if (article.link.length === 0) {
      article.link = 'https://doi.org/' + doi
    }

    if (isDuplicate) {
      // Update target article with enriched metadata from DOI lookup
      article.id = targetArticle!.id
      article.readStatus = targetArticle!.readStatus
      article.isStarred = targetArticle!.isStarred
      article.dateAdded = targetArticle!.dateAdded
      article.filePath = targetArticle!.filePath
      article.hasPrimaryAttachment = targetArticle!.hasPrimaryAttachment
      await DBHelper.updateLiteratureItem(article)
      result.article = article
    } else {
      article.readStatus = ReadStatus.Unread
    }

    // === PDF Acquisition ===
    result.stage = 'downloading_pdf'
    let pdfUrl: string = ''
    const publisherUrl: string = 'https://doi.org/' + doi

    // Strategy 1: IEEE stamp.jsp → extract real PDF URL (Zotero approach)
    if (isIeeeDoi && ieeeArnumber.length > 0) {
      hilog.info(DOMAIN, TAG, `smartImportByDoi: IEEE PDF acquisition via stamp.jsp for arnumber=${ieeeArnumber}`)
      const ieeePdfUrl: string = await IeeeService.fetchPdfUrl(ieeeArnumber)
      if (ieeePdfUrl.length > 0) {
        pdfUrl = ieeePdfUrl
        hilog.info(DOMAIN, TAG, `smartImportByDoi: got PDF URL from IEEE stamp.jsp: ${pdfUrl}`)
      }
    }

    // Strategy 2: Publisher page for citation_pdf_url
    if (pdfUrl.length === 0) {
      hilog.info(DOMAIN, TAG, 'smartImportByDoi: trying publisher page for citation_pdf_url')
      const pubHtmlResult: HtmlMetaResult = await SmartImportService.fetchHtmlAndExtractMeta(publisherUrl)
      if (pubHtmlResult.pdfUrl.length > 0) {
        pdfUrl = pubHtmlResult.pdfUrl
        hilog.info(DOMAIN, TAG, `smartImportByDoi: got citation_pdf_url: ${pdfUrl}`)
      }
    }

    // Strategy 2b: Construct PDF URL from DOI for known HighWire/publisher sites.
    // When fetchHtmlAndExtractMeta fails (e.g. CF-protected sites or DNS issues),
    // we can directly construct the PDF URL using publisher-specific patterns.
    if (pdfUrl.length === 0 && article.link.length > 0) {
      const constructPdfUrl: string = SmartImportService.constructPublisherPdfUrl(article.link, doi)
      if (constructPdfUrl.length > 0) {
        pdfUrl = constructPdfUrl
        hilog.info(DOMAIN, TAG, `smartImportByDoi: constructed PDF URL from DOI: ${pdfUrl}`)
      }
    }

    // Strategy 3: Unpaywall OA PDF
    if (pdfUrl.length === 0) {
      pdfUrl = await SmartImportService.fetchOaPdfUrl(doi)
      hilog.info(DOMAIN, TAG, `smartImportByDoi: Unpaywall PDF URL = ${pdfUrl.length > 0 ? pdfUrl : '(none)'}`)
    }

    // Download PDF
    let downloadedRelPath: string = ''
    let cfBlocked: boolean = false
    if (pdfUrl.length > 0) {
      const referer: string = isIeeeDoi && ieeeArnumber.length > 0 ?
        'https://ieeexplore.ieee.org/document/' + ieeeArnumber : publisherUrl
      downloadedRelPath = await SmartImportService.downloadPdf(pdfUrl, referer, context)
      // Detect CF 403 block — trigger WebView fetch fallback
      if (downloadedRelPath.length === 0 && SmartImportService.isCfProtectedSite(pdfUrl)) {
        cfBlocked = true
        hilog.info(DOMAIN, TAG, `smartImportByDoi: native HTTP download failed for CF site, triggering WebView fetch fallback for ${pdfUrl}`)
        AppStorage.setOrCreate<string>('fetchPdfUrl', pdfUrl)
        const hexId: string = await StorageService.generateHexId()
        AppStorage.setOrCreate<string>('fetchPdfHexId', hexId)
      }
    }

    // Proxy retry
    if (downloadedRelPath.length === 0 && pdfUrl.length > 0) {
      const proxyPrefix: string = PreferencesUtil.getProxyPrefix()
      if (proxyPrefix.length > 0) {
        const proxyPdfUrl: string = SmartImportService.rewriteWithProxy(pdfUrl)
        if (proxyPdfUrl !== pdfUrl) {
          hilog.info(DOMAIN, TAG, `smartImportByDoi: retrying PDF via proxy: ${proxyPdfUrl}`)
          const referer: string = isIeeeDoi && ieeeArnumber.length > 0 ?
            'https://ieeexplore.ieee.org/document/' + ieeeArnumber : publisherUrl
          downloadedRelPath = await SmartImportService.downloadPdf(proxyPdfUrl, referer, context)
        }
      }
    }

    // Unpaywall OA PDF download fallback (when all URL-based attempts failed but DOI exists)
    if (downloadedRelPath.length === 0 && doi.length > 0 && pdfUrl.length === 0) {
      const oaPdfUrl: string = await SmartImportService.fetchOaPdfUrl(doi)
      if (oaPdfUrl.length > 0) {
        hilog.info(DOMAIN, TAG, `smartImportByDoi: downloading OA PDF from Unpaywall: ${oaPdfUrl}`)
        const oaReferer: string = 'https://doi.org/' + doi
        downloadedRelPath = await SmartImportService.downloadPdf(oaPdfUrl, oaReferer, context)
        if (downloadedRelPath.length > 0) {
          pdfUrl = oaPdfUrl
        }
      }
    }

    // Insert LiteratureItem (only for new articles; duplicates already have their id set)
    let articleId: number = 0
    if (isDuplicate) {
      articleId = targetArticle!.id
    } else {
      articleId = await DBHelper.insertLiteratureItem(article)
      result.articleId = articleId
      result.createdNewItem = articleId > 0
      result.article = article
    }
    article.id = articleId

    // If PDF was downloaded, create Attachment in Storage/HEXID/
    if (downloadedRelPath.length > 0) {
      const hexId: string = await StorageService.generateHexId()
      const sandboxPath: string = downloadedRelPath
      // Validate the downloaded file still exists and is a valid PDF before proceeding
      let downloadValid: boolean = false
      try {
        if (fs.accessSync(sandboxPath)) {
          const stat: fs.Stat = fs.statSync(sandboxPath)
          if (stat.size > 100) {
            downloadValid = true
          } else {
            hilog.warn(DOMAIN, TAG, `smartImportByDoi: downloaded file too small (${stat.size} bytes)`)
          }
        } else {
          hilog.warn(DOMAIN, TAG, `smartImportByDoi: downloaded file missing at ${sandboxPath}`)
        }
      } catch (e) {
        hilog.error(DOMAIN, TAG, `smartImportByDoi: download validation failed: ${(e as Error).message}`)
      }

      if (downloadValid) {
        const attachment: Attachment | null = await StorageService.saveFileToHexStorage(
          hexId, sandboxPath, StorageService.buildPdfFileName(article.title), articleId, context
        )
        if (attachment !== null) {
          // Verify the saved file actually exists in Storage
          const savedPath: string = StorageService.resolveAttachmentPath(attachment, context)
          if (savedPath.length > 0) {
            try {
              const savedStat: fs.Stat = fs.statSync(savedPath)
              if (savedStat.size > 100) {
                try {
                  await DBHelper.insertAttachment(attachment)
                  // Update the article's filePath and hasPrimaryAttachment flag
                  article.filePath = attachment.relativePath
                  article.hasPrimaryAttachment = true
                  await DBHelper.updateLiteratureItem(article)
                  result.hexId = hexId
                  result.status = 'imported_with_pdf'
                  hilog.info(DOMAIN, TAG, `smartImportByDoi: PDF attached to article id=${articleId}, size=${savedStat.size}`)
                } catch (e) {
                  await StorageService.deleteAttachmentFiles(attachment, context)
                  result.status = 'imported_no_pdf'
                  hilog.error(DOMAIN, TAG, `smartImportByDoi: attachment DB insert failed: ${(e as Error).message}`)
                }
              } else {
                hilog.warn(DOMAIN, TAG, `smartImportByDoi: saved PDF too small (${savedStat.size} bytes)`)
                await StorageService.deleteAttachmentFiles(attachment, context)
                result.status = 'imported_no_pdf'
              }
            } catch (e) {
              hilog.error(DOMAIN, TAG, `smartImportByDoi: saved PDF verification failed: ${(e as Error).message}`)
              await StorageService.deleteAttachmentFiles(attachment, context)
              result.status = 'imported_no_pdf'
            }
          } else {
            hilog.error(DOMAIN, TAG, `smartImportByDoi: could not resolve saved PDF path`)
            await StorageService.deleteAttachmentFiles(attachment, context)
            result.status = 'imported_no_pdf'
          }
        } else {
          result.status = 'imported_no_pdf'
          hilog.error(DOMAIN, TAG, `smartImportByDoi: failed to save attachment for id=${articleId}`)
        }
      } else {
        result.status = 'imported_no_pdf'
      }
      // The download is only a staging copy and must be removed regardless of
      // whether publishing into authoritative storage succeeds.
      try {
        if (fs.accessSync(sandboxPath)) fs.unlinkSync(sandboxPath)
      } catch (_e) {}
    } else {
      result.status = 'imported_no_pdf'
    }
    if (!await StorageService.syncLibraryStructure(context)) {
      result.status = 'error'
      result.errorMessage = 'PDF 未能发布到所选本地文献目录，请检查目录权限'
    }
    result.stage = 'done'

    hilog.info(DOMAIN, TAG, `smartImportByDoi: id=${articleId}, status=${result.status}, doi=${doi}`)
    return result
  }

  static async fetchOaPdfUrl(doi: string): Promise<string> {
    if (doi.length === 0) {
      return ''
    }
    const url: string = UNPAYWALL_API + encodeURIComponent(doi) + '?email=' + UNPAYWALL_EMAIL
    const httpRequest: http.HttpRequest = http.createHttp()
    try {
      const response: http.HttpResponse = await httpRequest.request(url, {
        method: http.RequestMethod.GET,
        header: { 'Accept': 'application/json' },
        expectDataType: http.HttpDataType.STRING,
        connectTimeout: 10000,
        readTimeout: 10000
      })
      if (response.responseCode === 200) {
        const resultStr: string = response.result as string
        return SmartImportService.parseUnpaywallPdfUrl(resultStr)
      }
      hilog.warn(DOMAIN, TAG, `Unpaywall returned ${response.responseCode} for DOI ${doi}`)
      return ''
    } catch (e) {
      hilog.error(DOMAIN, TAG, `fetchOaPdfUrl failed: ${(e as Error).message}`)
      return ''
    } finally {
      httpRequest.destroy()
    }
  }

  private static parseUnpaywallPdfUrl(jsonStr: string): string {
    // Regex-based parsing to avoid ArkTS JSON.parse runtime errors
    // Unpaywall JSON structure: {"best_oa_location":{"url_for_pdf":"https://..."}, "oa_locations":[...]}
    // 1. Try best_oa_location.url_for_pdf
    const bestPdfMatch: RegExpMatchArray | null = jsonStr.match(/"url_for_pdf"\s*:\s*"([^"]+)"/)
    if (bestPdfMatch !== null && bestPdfMatch.length > 1 && bestPdfMatch[1].indexOf('http') === 0) {
      return bestPdfMatch[1]
    }
    // 2. Try url_for_landing_page that contains .pdf
    const landingMatch: RegExpMatchArray | null = jsonStr.match(/"url_for_landing_page"\s*:\s*"([^"]+\.pdf[^"]*)"/)
    if (landingMatch !== null && landingMatch.length > 1 && landingMatch[1].indexOf('http') === 0) {
      return landingMatch[1]
    }
    return ''
  }

  /** Exponential back-off between download retries: 1s, 2s, 4s... capped at 8s. */
  private static sleepBeforeRetry(attempt: number): Promise<void> {
    const delay: number = Math.min(1000 * Math.pow(2, Math.max(0, attempt - 1)), 8000)
    return new Promise<void>((resolve: (value: void) => void) => {
      setTimeout((): void => {
        resolve()
      }, delay)
    })
  }

  static async downloadPdf(
    pdfUrl: string,
    referer: string,
    context: common.UIAbilityContext,
    redirectDepth: number = 0
  ): Promise<string> {
    if (pdfUrl.length === 0) {
      return ''
    }
    if (redirectDepth > 3) {
      hilog.warn(DOMAIN, TAG, 'downloadPdf: redirect depth exceeded')
      return ''
    }
    const docDir: string = StorageService.getTransientImportDirectory(context)
    if (docDir.length === 0) return ''

    const validator: PdfValidator = new PdfValidator()
    const maxRetries: number = 3
    let currentTimeout: number = 60000
    let lastError: string = ''

    for (let attempt: number = 1; attempt <= maxRetries; attempt++) {
      const timestamp: number = Date.now()
      const safeName: string = timestamp.toString() + '_paper.pdf'
      const destPath: string = docDir + '/' + safeName

      const httpRequest: http.HttpRequest = http.createHttp()
      let outputFile: fs.File | null = null
      let receivedBytes: number = 0
      let streamError: string = ''
      let keepDownloadedFile: boolean = false
      try {
        const headers: Record<string, string> = {
          'User-Agent': USER_AGENT,
          'Referer': referer,
          'Accept': 'application/pdf,application/octet-stream,*/*',
          'Accept-Encoding': 'identity'
        }
        const cookies: string = await CookieManager.getSystemCookiesForUrl(pdfUrl)
        if (cookies.length > 0) {
          headers['Cookie'] = cookies
        }
        hilog.info(DOMAIN, TAG, `downloadPdf: attempt ${attempt}/${maxRetries}, url=${pdfUrl}`)
        outputFile = fs.openSync(
          destPath, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC)
        httpRequest.on('dataReceive', (chunk: ArrayBuffer): void => {
          if (streamError.length > 0) return
          receivedBytes += chunk.byteLength
          if (receivedBytes > MAX_PDF_DOWNLOAD_BYTES) {
            streamError = 'PDF exceeds the 256 MB download limit'
            return
          }
          try {
            if (outputFile !== null) fs.writeSync(outputFile.fd, chunk)
          } catch (writeError) {
            streamError = `PDF stream write failed: ${(writeError as Error).message}`
          }
        })
        const responseCode: number = await httpRequest.requestInStream(pdfUrl, {
          method: http.RequestMethod.GET,
          header: headers,
          connectTimeout: 30000,
          readTimeout: currentTimeout
        })
        if (outputFile !== null) {
          fs.closeSync(outputFile.fd)
          outputFile = null
        }
        if (streamError.length > 0) {
          lastError = streamError
          await SmartImportService.sleepBeforeRetry(attempt)
          continue
        }
        if (responseCode !== 200) {
          lastError = `HTTP ${responseCode}` +
            (responseCode === 403 ? ' (possible CF block)' : '')
          hilog.warn(DOMAIN, TAG, `downloadPdf: ${lastError} for ${pdfUrl}`)
          // 404/401/410 etc. are permanent — retrying cannot help
          if (responseCode === 429 || responseCode === 403 || responseCode >= 500) {
            await SmartImportService.sleepBeforeRetry(attempt)
            continue
          }
          break
        }
        if (receivedBytes === 0) {
          lastError = 'Empty response'
          hilog.warn(DOMAIN, TAG, 'downloadPdf: empty response body')
          await SmartImportService.sleepBeforeRetry(attempt)
          continue
        }

        const result: PdfValidationResult = validator.validateFile(destPath)
        if (result.valid) {
          keepDownloadedFile = true
          hilog.info(DOMAIN, TAG, `downloadPdf: streamed ${receivedBytes} bytes to ${destPath}`)
          return destPath
        }

        // Validation failed — log details, then back off before the next attempt
        hilog.warn(DOMAIN, TAG, `downloadPdf: validation failed (attempt ${attempt}): ${result.error}`)
        await SmartImportService.sleepBeforeRetry(attempt)
        hilog.warn(DOMAIN, TAG, `  size=${result.details.size}, isHtml=${result.details.isHtml}, ` +
          `isGzipped=${result.details.isGzipped}, hasEof=${result.details.hasEof}, hasXref=${result.details.hasXref}`)
        hilog.warn(DOMAIN, TAG, `  header: ${result.details.headerPreview.substring(0, 50)}`)

        // HTML response: ScienceDirect anti-bot/redirect page — try extracting real PDF URL
        if (result.details.isHtml) {
          hilog.warn(DOMAIN, TAG, 'downloadPdf: got HTML instead of PDF, attempting URL extraction')
          const preview: ArrayBuffer = SmartImportService.readFilePrefix(destPath, 50000)
          const realPdfUrl: string = PdfValidator.extractRealPdfUrlFromHtml(preview, pdfUrl)
          if (realPdfUrl.length > 0 && realPdfUrl !== pdfUrl) {
            hilog.info(DOMAIN, TAG, `downloadPdf: found real PDF URL in HTML: ${realPdfUrl}`)
            // Retry with the real URL (recursive call, but only once to avoid infinite loop)
            if (attempt <= 1) {
              return await SmartImportService.downloadPdf(realPdfUrl, referer, context, redirectDepth + 1)
            }
          }
          lastError = result.error
          continue
        }

        // Truncated PDF: increase timeout and retry
        if (!result.details.hasEof) {
          currentTimeout = Math.min(currentTimeout * 2, 120000)
          hilog.info(DOMAIN, TAG, `downloadPdf: truncated PDF, retrying with timeout=${currentTimeout}ms`)
        }

        lastError = result.error
      } catch (e) {
        lastError = (e as Error).message
        hilog.error(DOMAIN, TAG, `downloadPdf attempt ${attempt} failed: ${lastError}`)
      } finally {
        if (outputFile !== null) {
          try {
            fs.closeSync(outputFile.fd)
          } catch (_e) {
          }
          outputFile = null
        }
        httpRequest.destroy()
        if (!keepDownloadedFile) {
          try {
            if (fs.accessSync(destPath)) fs.unlinkSync(destPath)
          } catch (_e) {
          }
        }
      }
    }

    hilog.warn(DOMAIN, TAG, `downloadPdf: all ${maxRetries} attempts failed, lastError=${lastError}`)
    return ''
  }

  private static readFilePrefix(path: string, maxBytes: number): ArrayBuffer {
    let file: fs.File | null = null
    try {
      const size: number = fs.statSync(path).size
      const length: number = Math.max(0, Math.min(size, maxBytes))
      const buffer: ArrayBuffer = new ArrayBuffer(length)
      file = fs.openSync(path, fs.OpenMode.READ_ONLY)
      const count: number = fs.readSync(file.fd, buffer)
      return count === length ? buffer : buffer.slice(0, count)
    } catch (_e) {
      return new ArrayBuffer(0)
    } finally {
      if (file !== null) {
        try {
          fs.closeSync(file.fd)
        } catch (_e) {
        }
      }
    }
  }

  static rewriteWithProxy(url: string): string {
    if (url.length === 0) {
      return ''
    }
    const proxyPrefix: string = PreferencesUtil.getProxyPrefix()
    if (proxyPrefix.length === 0) {
      return url
    }
    if (url.indexOf(proxyPrefix) === 0) {
      return url
    }
    const needsProxy: boolean = !PreferencesUtil.getIsOnCampus()
    if (!needsProxy) {
      return url
    }
    return proxyPrefix + '/' + url
  }

  static needsWebViewFallback(article: LiteratureItem): boolean {
    // Attachment existence is checked by the caller. A DOI import or a direct
    // PDF URL remains eligible when the native HTTP download did not succeed.
    return article.doi.length > 0 || SmartImportService.looksLikePdfUrl(article.link)
  }

  /**
   * Check if a URL belongs to a Cloudflare-protected site.
   * CF-protected sites require WebView JS fetch for PDF download.
   */
  /**
   * Construct a direct PDF URL from the article's link/DOI for known publisher sites.
   * Many academic publishers follow predictable URL patterns for PDF access.
   * Tries articleLink first (publisher URL from CrossRef); falls back to DOI-based construction.
   * Returns '' if no known pattern matches.
   */
  static constructPublisherPdfUrl(articleLink: string, doi: string): string {
    // Try article link first (more reliable — contains actual publisher URL)
    if (articleLink.length > 0) {
      const fromLink: string = SmartImportService.constructPdfUrlFromLink(articleLink, doi)
      if (fromLink.length > 0) {
        return fromLink
      }
    }
    // Fallback: construct from DOI prefix + known publisher domain mapping
    if (doi.length > 0) {
      return SmartImportService.constructPdfUrlFromDoi(doi)
    }
    return ''
  }

  private static constructPdfUrlFromLink(articleLink: string, doi: string): string {
    const lower: string = articleLink.toLowerCase()

    // Science.org (HighWire) — /doi/X → /doi/pdf/X
    if (lower.indexOf('science.org/doi/') >= 0 && lower.indexOf('/pdf/') < 0) {
      return articleLink.replace(/\/doi\//, '/doi/pdf/')
    }

    // Cell/CellPress (HighWire) — /doi/X → /doi/pdf/X
    if ((lower.indexOf('cell.com/doi/') >= 0 ||
         lower.indexOf('neuron.org/doi/') >= 0 ||
         lower.indexOf('immunity.com/doi/') >= 0 ||
         lower.indexOf('current-biology.com/doi/') >= 0 ||
         lower.indexOf('biophysj.org/doi/') >= 0 ||
         lower.indexOf('ajhg.org/doi/') >= 0) && lower.indexOf('/pdf/') < 0) {
      return articleLink.replace(/\/doi\//, '/doi/pdf/')
    }

    // Nature — /articles/XXX → /articles/XXX.pdf
    if (lower.indexOf('nature.com/articles/') >= 0 && lower.indexOf('.pdf') < 0) {
      const base: string = articleLink.replace(/[?#].*$/, '')
      return base + '.pdf'
    }

    // Wiley — /doi/full/10.1002/... → /doi/pdfdirect/10.1002/...
    if (lower.indexOf('onlinelibrary.wiley.com/doi/') >= 0 && lower.indexOf('/pdfdirect/') < 0) {
      return articleLink.replace(/\/doi\/(full|abs|epdf)\//, '/doi/pdfdirect/')
    }

    // Springer — /article/10.1007/... → /content/pdf/10.1007/....pdf
    if (lower.indexOf('link.springer.com/article/') >= 0 && lower.indexOf('/content/pdf/') < 0) {
      const doiPart: string = doi.length > 0 ? doi : articleLink.substring(articleLink.indexOf('/article/') + 9)
      return 'https://link.springer.com/content/pdf/' + doiPart + '.pdf'
    }

    // ACS — /doi/10.1021/... → /doi/pdf/10.1021/...
    if (lower.indexOf('pubs.acs.org/doi/') >= 0 && lower.indexOf('/pdf/') < 0) {
      return articleLink.replace(/\/doi\//, '/doi/pdf/')
    }

    // ScienceDirect — /science/article/pii/XXX → /science/article/pii/XXX/pdfft?download=true
    if (lower.indexOf('sciencedirect.com/science/article/pii/') >= 0 && lower.indexOf('/pdfft') < 0) {
      const base: string = articleLink.replace(/[?#].*$/, '')
      return base + '/pdfft?download=true'
    }

    // CNKI — download.aspx
    if (lower.indexOf('cnki.net') >= 0 || lower.indexOf('cnki.com.cn') >= 0) {
      const cnkiParams: CnkiParams = CnkiService.extractCnkiParams(articleLink)
      return CnkiService.buildPdfUrl(cnkiParams)
    }

    // Wanfang — PDF via WebView DownloadDelegate
    if (lower.indexOf('wanfangdata.com.cn') >= 0) {
      return ''  // Wanfang PDF needs login + WebView download
    }

    // CQVIP — Download endpoint
    if (lower.indexOf('cqvip.com') >= 0) {
      const cqvipId: string = CqvipService.extractArticleId(articleLink)
      return CqvipService.buildPdfUrl(cqvipId)
    }

    // PubMed/PMC — construct PMC PDF URL
    if (lower.indexOf('ncbi.nlm.nih.gov') >= 0 || lower.indexOf('pubmed.ncbi.nlm.nih.gov') >= 0) {
      return ''  // PMC PDF handled separately via PubMedService.fetchPmcPdfUrl
    }

    // DBLP — no PDF (index only)
    if (lower.indexOf('dblp.org') >= 0) {
      return ''  // DBLP is index-only, PDF via publisher link
    }

    // Semantic Scholar — no direct PDF (OA via openAccessPdf)
    if (lower.indexOf('semanticscholar.org') >= 0) {
      return ''  // S2 PDF handled via openAccessPdf in S2Result
    }

    // New publisher PDF patterns (Taylor & Francis, Cambridge, OUP, MDPI, etc.)
    const publisherPdf: string = PublisherPdfService.constructPdfUrl(articleLink, doi)
    if (publisherPdf.length > 0) {
      return publisherPdf
    }

    return ''
  }

  /**
   * Construct PDF URL from DOI alone using known publisher DOI prefix → domain mapping.
   * This is a fallback when article.link is empty or points to doi.org instead of the publisher.
   */
  private static constructPdfUrlFromDoi(doi: string): string {
    // AAAS / Science.org — 10.1126
    if (doi.indexOf('10.1126/') === 0) {
      return 'https://www.science.org/doi/pdf/' + doi
    }
    // Elsevier / ScienceDirect — 10.1016
    if (doi.indexOf('10.1016/') === 0) {
      return 'https://doi.org/' + doi  // will redirect; need /pdfft after resolution
    }
    // Wiley — 10.1002
    if (doi.indexOf('10.1002/') === 0) {
      return 'https://onlinelibrary.wiley.com/doi/pdfdirect/' + doi
    }
    // Springer — 10.1007
    if (doi.indexOf('10.1007/') === 0) {
      return 'https://link.springer.com/content/pdf/' + doi + '.pdf'
    }
    // ACS — 10.1021
    if (doi.indexOf('10.1021/') === 0) {
      return 'https://pubs.acs.org/doi/pdf/' + doi
    }
    // Nature — 10.1038
    if (doi.indexOf('10.1038/') === 0) {
      return 'https://www.nature.com/articles/' + doi + '.pdf'
    }
    // IEEE — 10.1109 (handled separately via stamp.jsp, but provide fallback)
    if (doi.indexOf('10.1109/') === 0) {
      return ''  // IEEE requires stamp.jsp; skip
    }
    // New publisher DOI prefixes (Taylor & Francis, Cambridge, OUP, etc.)
    const publisherPdfFromDoi: string = PublisherPdfService.constructPdfUrlFromDoi(doi)
    if (publisherPdfFromDoi.length > 0) {
      return publisherPdfFromDoi
    }
    return ''
  }

  static isCfProtectedSite(url: string): boolean {
    if (url.length === 0) {
      return false
    }
    const lower: string = url.toLowerCase()
    // Extract hostname manually (new URL() is unreliable in ArkTS)
    const afterProtocol: number = lower.indexOf('://')
    if (afterProtocol < 0) {
      return false
    }
    const rest: string = lower.substring(afterProtocol + 3)
    const slashIdx: number = rest.indexOf('/')
    const hostname: string = slashIdx >= 0 ? rest.substring(0, slashIdx) : rest

    for (let i: number = 0; i < CF_PROTECTED_DOMAINS.length; i++) {
      const domain: string = CF_PROTECTED_DOMAINS[i]
      if (hostname === domain || hostname.endsWith('.' + domain)) {
        return true
      }
    }
    return false
  }

  /**
   * Fetch metadata from Springer RIS endpoint.
   * URL: citation-needed.springer.com/v2/references/{DOI}?format=refman&flavour=citation
   */
  static async fetchSpringerRisMetadata(doi: string): Promise<LiteratureItem | null> {
    if (doi.length === 0) {
      return null
    }
    const url: string = 'https://citation-needed.springer.com/v2/references/' +
      encodeURIComponent(doi) + '?format=refman&flavour=citation'
    const httpRequest: http.HttpRequest = http.createHttp()
    try {
      const response: http.HttpResponse = await httpRequest.request(url, {
        method: http.RequestMethod.GET,
        header: { 'Accept': 'application/x-research-info-systems' },
        expectDataType: http.HttpDataType.STRING,
        connectTimeout: 15000,
        readTimeout: 15000
      })
      if (response.responseCode === 200) {
        const risText: string = response.result as string
        const record: RisRecord | null = RisParser.parseSingle(risText)
        if (record !== null) {
          const article: LiteratureItem = RisParser.toLiteratureItem(record)
          article.doi = doi
          hilog.info(DOMAIN, TAG, `fetchSpringerRisMetadata: parsed RIS, title=${article.title.substring(0, 50)}`)
          return article
        }
      }
      hilog.warn(DOMAIN, TAG, `Springer RIS returned ${response.responseCode} for DOI ${doi}`)
      return null
    } catch (e) {
      hilog.error(DOMAIN, TAG, `fetchSpringerRisMetadata failed: ${(e as Error).message}`)
      return null
    } finally {
      httpRequest.destroy()
    }
  }

  /**
   * Fetch metadata from ACS RIS endpoint.
   * URL: pubs.acs.org/action/downloadCitation?include=abs&format=ris&direct=true&doi={doi}
   * Note: ACS RIS endpoint requires Referer header.
   */
  static async fetchAcsRisMetadata(doi: string): Promise<LiteratureItem | null> {
    if (doi.length === 0) {
      return null
    }
    const url: string = 'https://pubs.acs.org/action/downloadCitation?include=abs&format=ris&direct=true&doi=' +
      encodeURIComponent(doi)
    const httpRequest: http.HttpRequest = http.createHttp()
    try {
      const response: http.HttpResponse = await httpRequest.request(url, {
        method: http.RequestMethod.GET,
        header: {
          'Accept': 'application/x-research-info-systems',
          'Referer': 'https://pubs.acs.org/doi/' + doi
        },
        expectDataType: http.HttpDataType.STRING,
        connectTimeout: 15000,
        readTimeout: 15000
      })
      if (response.responseCode === 200) {
        const risText: string = response.result as string
        const record: RisRecord | null = RisParser.parseSingle(risText)
        if (record !== null) {
          const article: LiteratureItem = RisParser.toLiteratureItem(record)
          article.doi = doi
          hilog.info(DOMAIN, TAG, `fetchAcsRisMetadata: parsed RIS, title=${article.title.substring(0, 50)}`)
          return article
        }
      }
      hilog.warn(DOMAIN, TAG, `ACS RIS returned ${response.responseCode} for DOI ${doi}`)
      return null
    } catch (e) {
      hilog.error(DOMAIN, TAG, `fetchAcsRisMetadata failed: ${(e as Error).message}`)
      return null
    } finally {
      httpRequest.destroy()
    }
  }

  /**
   * Extract PII (Publisher Item Identifier) from EM metadata or URL.
   * Priority: 1) citation_pii meta tag (from EM), 2) URL /pii/ pattern, 3) URL path parsing.
   */
  private static extractPii(url: string, htmlResult: HtmlMetaResult): string {
    // From EM metadata: citation_pii meta tag (most reliable)
    if (htmlResult.pii.length > 0) {
      return htmlResult.pii
    }
    // From URL: /pii/XXXX pattern (ScienceDirect)
    const piiMatch: RegExpMatchArray | null = url.match(/\/pii\/([^?#]+)/i)
    if (piiMatch !== null && piiMatch.length > 1) {
      return piiMatch[1]
    }
    // Cell Press URLs like /cell/fulltext/S0092-8674(26)00817-2
    // Convert to PII: S0092-8674(26)00817-2 → S0092867426008172 (strip hyphens/parens)
    const cellMatch: RegExpMatchArray | null = url.match(/\/fulltext\/([^?#]+)/i)
    if (cellMatch !== null && cellMatch.length > 1) {
      let pii: string = cellMatch[1]
      pii = pii.replace(/[-()]/g, '')
      return pii
    }
    // From abstract URL
    const absMatch: RegExpMatchArray | null = url.match(/\/abstract\/([^?#]+)/i)
    if (absMatch !== null && absMatch.length > 1) {
      let pii: string = absMatch[1]
      pii = pii.replace(/[-()]/g, '')
      return pii
    }
    return ''
  }

  /**
   * Fetch metadata from ScienceDirect RIS API.
   * GET /sdfe/arp/cite?pii={PII}&format=application/x-research-info-systems&withabstract=true
   * Both ScienceDirect and Cell Press (which uses SD backend) support this endpoint.
   */
  static async fetchScienceDirectRisMetadata(pii: string, refererUrl: string): Promise<LiteratureItem | null> {
    if (pii.length === 0) {
      return null
    }
    const url: string = 'https://www.sciencedirect.com/sdfe/arp/cite?pii=' + pii +
      '&format=application%2Fx-research-info-systems&withabstract=true'
    const httpRequest: http.HttpRequest = http.createHttp()
    try {
      // Get cookies from WebCookieManager for CF-protected requests
      let cookieHeader: string = ''
      try {
        cookieHeader = await webview.WebCookieManager.fetchCookie('https://www.sciencedirect.com')
      } catch (_e) {
        // Fallback to local cookie cache
        cookieHeader = CookieManager.getCookiesForUrl('https://www.sciencedirect.com')
      }
      const headers: Record<string, string> = {
        'Accept': 'application/x-research-info-systems',
        'Referer': refererUrl,
        'User-Agent': USER_AGENT,
      }
      if (cookieHeader.length > 0) {
        headers['Cookie'] = cookieHeader
      }
      const response: http.HttpResponse = await httpRequest.request(url, {
        method: http.RequestMethod.GET,
        header: headers,
        expectDataType: http.HttpDataType.STRING,
        connectTimeout: 15000,
        readTimeout: 15000
      })
      if (response.responseCode === 200) {
        const risText: string = response.result as string
        if (risText.indexOf('TY  -') >= 0) {
          const record: RisRecord | null = RisParser.parseSingle(risText)
          if (record !== null) {
            const article: LiteratureItem = RisParser.toLiteratureItem(record)
            hilog.info(DOMAIN, TAG, `fetchScienceDirectRisMetadata: parsed RIS, title=${article.title.substring(0, 50)}`)
            return article
          }
        }
      }
      hilog.warn(DOMAIN, TAG, `SD RIS returned ${response.responseCode} for PII ${pii}`)
      return null
    } catch (e) {
      hilog.error(DOMAIN, TAG, `fetchScienceDirectRisMetadata failed: ${(e as Error).message}`)
      return null
    } finally {
      httpRequest.destroy()
    }
  }

}
