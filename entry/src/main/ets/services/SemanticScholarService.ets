import { LiteratureItem } from '../model/LiteratureItem'
import { hilog } from '@kit.PerformanceAnalysisKit'
import { HttpClient, HttpError } from './HttpClient'

const DOMAIN: number = 0xA000
const TAG: string = 'SemanticScholarService'
const S2_API: string = 'https://api.semanticscholar.org/graph/v1/paper/'

/**
 * Semantic Scholar 提取器
 *
 * 元数据获取：S2 Graph API
 *   GET https://api.semanticscholar.org/graph/v1/paper/{paperId}
 *     ?fields=title,authors,year,abstract,venue,externalIds,openAccessPdf,journal
 *
 * Paper ID 来源：
 *   1. 40-char hex ID from URL: /paper/Title-Text/abc123def
 *   2. DOI format: /paper/10.1234/abc
 *
 * PDF：openAccessPdf 字段提供 OA PDF URL
 *
 * ArkTS 适配：无 JSON.parse (用 regex)、无可选链、无 any
 */
export class SemanticScholarService {
  static isS2Url(url: string): boolean {
    const lower: string = url.toLowerCase()
    return lower.indexOf('semanticscholar.org') >= 0
  }

  /**
   * Extract Semantic Scholar paper ID from URL.
   * https://www.semanticscholar.org/paper/Title-Text/abc123def → abc123def
   * https://www.semanticscholar.org/paper/10.1234/abc → DOI:10.1234/abc
   */
  static extractPaperId(url: string): string {
    // 40-char hex ID
    const m1: RegExpMatchArray | null = url.match(/\/paper\/[^/]+\/([a-f0-9]{40}|\d+)/)
    if (m1 !== null && m1.length > 1) {
      return m1[1]
    }
    // DOI format
    const m2: RegExpMatchArray | null = url.match(/\b(10\.[0-9]{4,}\/[^\s"'<>&?#]+)\b/)
    if (m2 !== null && m2.length > 1) {
      return 'DOI:' + m2[1]
    }
    return ''
  }

  /**
   * Fetch metadata from Semantic Scholar Graph API.
   *
   * JSON response:
   * { "paperId":"abc123", "title":"...", "authors":[{"name":"John Smith"}],
   *   "year":2023, "abstract":"...", "venue":"Nature",
   *   "externalIds":{"DOI":"10.xxx/yyy"},
   *   "openAccessPdf":{"url":"https://...","status":"GREEN"},
   *   "journal":{"name":"Nature","volume":"12","issue":"3","pages":"45-56"} }
   *
   * ArkTS: Use regex extraction from raw JSON string.
   */
  static async fetchMetadataByPaperId(paperId: string): Promise<S2Result> {
    const result: S2Result = new S2Result()
    if (paperId.length === 0) {
      return result
    }
    const fields: string = 'title,authors,year,abstract,venue,externalIds,openAccessPdf,journal'
    const apiUrl: string = S2_API + encodeURIComponent(paperId) + '?fields=' + fields
    try {
      const text: string = await HttpClient.getText({
        url: apiUrl,
        headers: { 'Accept': 'application/json' },
        tag: TAG
      })
      if (text.length === 0 || text.charAt(0) !== '{') {
        return result
      }
      const item: LiteratureItem = new LiteratureItem()
      item.itemType = 'journalArticle'

      // Title
      item.title = SemanticScholarService.extractJsonString(text, 'title')
      if (item.title.length === 0) {
        return result
      }

      // Year
      const yearStr: string = SemanticScholarService.extractJsonString(text, 'year')
      if (yearStr.length > 0) {
        item.year = parseInt(yearStr)
      }

      // Abstract
      item.summary = SemanticScholarService.extractJsonString(text, 'abstract')

      // Venue
      item.publication = SemanticScholarService.extractJsonString(text, 'venue')

      // DOI from externalIds
      item.doi = SemanticScholarService.extractExternalDoi(text)

      // Authors: [{"name":"John Smith"},{"name":"Jane Doe"}]
      item.author = SemanticScholarService.extractS2Authors(text)

      // Journal details
      const journalName: string = SemanticScholarService.extractJournalField(text, 'name')
      if (journalName.length > 0 && item.publication.length === 0) {
        item.publication = journalName
      }
      item.volume = SemanticScholarService.extractJournalField(text, 'volume')
      item.issue = SemanticScholarService.extractJournalField(text, 'issue')
      const pages: string = SemanticScholarService.extractJournalField(text, 'pages')
      if (pages.length > 0) {
        item.pages = pages.replace(/–/g, '-')
      }

      // Open Access PDF URL
      const oaPdfUrl: string = SemanticScholarService.extractOaPdfUrl(text)
      if (oaPdfUrl.length > 0) {
        result.pdfUrl = oaPdfUrl
      }

      // Link
      const paperIdVal: string = SemanticScholarService.extractJsonString(text, 'paperId')
      if (paperIdVal.length > 0) {
        item.link = 'https://www.semanticscholar.org/paper/' + paperIdVal
      }

      result.item = item
      hilog.info(DOMAIN, TAG, `S2 API parsed: title=${item.title.substring(0, 60)}`)
      return result
    } catch (e) {
      if (e instanceof HttpError) {
        hilog.warn(DOMAIN, TAG, `S2 API returned ${e.status}`)
      } else {
        hilog.warn(DOMAIN, TAG, `S2 API failed: ${(e as Error).message}`)
      }
      return result
    }
  }

  /**
   * Extract author names from S2 JSON.
   * Format: "authors":[{"name":"John Smith"},{"name":"Jane Doe"}]
   *
   * Scoped to "authors":[...] section to avoid matching unrelated "name" fields
   * (e.g. in journal or venue objects).
   */
  private static extractS2Authors(json: string): string {
    const names: string[] = []

    // Scope to the "authors":[...] section
    const authorsIdx: number = json.indexOf('"authors"')
    if (authorsIdx < 0) {
      return ''
    }
    // Find the [ after "authors"
    let arrayStart: number = -1
    for (let i: number = authorsIdx + 9; i < json.length; i++) {
      if (json.charAt(i) === '[') {
        arrayStart = i
        break
      }
      if (json.charAt(i) !== ' ' && json.charAt(i) !== ':' && json.charAt(i) !== '\t' && json.charAt(i) !== '\n') {
        break
      }
    }
    if (arrayStart < 0) {
      return ''
    }
    // Find matching ]
    let depth: number = 1
    let arrayEnd: number = -1
    for (let i: number = arrayStart + 1; i < json.length; i++) {
      if (json.charAt(i) === '[') depth++
      else if (json.charAt(i) === ']') {
        depth--
        if (depth === 0) {
          arrayEnd = i
          break
        }
      }
    }
    if (arrayEnd < 0) {
      return ''
    }
    const authorsArray: string = json.substring(arrayStart + 1, arrayEnd)

    const nameMatches: RegExpMatchArray | null = authorsArray.match(/"name"\s*:\s*"([^"]+)"/g)
    if (nameMatches !== null) {
      for (let i: number = 0; i < nameMatches.length; i++) {
        const valMatch: RegExpMatchArray | null = nameMatches[i].match(/"name"\s*:\s*"([^"]+)"/)
        if (valMatch !== null && valMatch.length > 1) {
          names.push(valMatch[1])
        }
      }
    }
    return names.join('; ')
  }

  /**
   * Extract DOI from externalIds section.
   * Scoped to "externalIds":{...} to avoid matching unrelated "DOI" fields.
   * Pattern: "externalIds":{"DOI":"10.xxx/yyy"}
   */
  private static extractExternalDoi(json: string): string {
    // Scope to the "externalIds" object
    const extIdx: number = json.indexOf('"externalIds"')
    if (extIdx < 0) {
      return ''
    }
    // Find the { after "externalIds"
    let objStart: number = -1
    for (let i: number = extIdx + 13; i < json.length; i++) {
      if (json.charAt(i) === '{') {
        objStart = i
        break
      }
    }
    if (objStart < 0) {
      return ''
    }
    // Find matching }
    let depth: number = 1
    let objEnd: number = -1
    for (let i: number = objStart + 1; i < json.length; i++) {
      if (json.charAt(i) === '{') depth++
      else if (json.charAt(i) === '}') {
        depth--
        if (depth === 0) {
          objEnd = i
          break
        }
      }
    }
    if (objEnd < 0) {
      return ''
    }
    const extObj: string = json.substring(objStart + 1, objEnd)
    const m: RegExpMatchArray | null = extObj.match(/"DOI"\s*:\s*"([^"]+)"/)
    return m !== null && m.length > 1 ? m[1] : ''
  }

  /**
   * Extract a field from the "journal":{...} section.
   * Pattern: "journal":{"name":"Nature","volume":"12",...}
   */
  private static extractJournalField(json: string, field: string): string {
    // Find the journal object section
    const journalMatch: RegExpMatchArray | null = json.match(/"journal"\s*:\s*\{([\s\S]*?)\}/)
    if (journalMatch === null || journalMatch.length < 2) {
      return ''
    }
    const journalObj: string = journalMatch[1]
    const pattern: string = '"' + field + '"\\s*:\\s*"((?:[^"\\\\]|\\\\.)*)"'
    const m: RegExpMatchArray | null = journalObj.match(new RegExp(pattern))
    if (m !== null && m.length > 1) {
      return m[1]
    }
    return ''
  }

  /**
   * Extract OA PDF URL from openAccessPdf section.
   * Pattern: "openAccessPdf":{"url":"https://..."}
   */
  private static extractOaPdfUrl(json: string): string {
    const m: RegExpMatchArray | null = json.match(/"openAccessPdf"\s*:\s*\{[\s\S]*?"url"\s*:\s*"([^"]+)"/)
    return m !== null && m.length > 1 ? m[1] : ''
  }

  /**
   * Extract a string value from JSON by key using regex.
   */
  private static extractJsonString(json: string, key: string): string {
    const pattern: string = '"' + key + '"\\s*:\\s*"((?:[^"\\\\]|\\\\.)*)\"'
    const m: RegExpMatchArray | null = json.match(new RegExp(pattern))
    if (m !== null && m.length > 1) {
      return m[1].replace(/\\n/g, '\n').replace(/\\t/g, '\t').replace(/\\"/g, '"').replace(/\\\\/g, '\\')
    }
    return ''
  }
}

/**
 * Semantic Scholar result — includes item + optional OA PDF URL.
 */
export class S2Result {
  item: LiteratureItem | null = null
  pdfUrl: string = ''
}
