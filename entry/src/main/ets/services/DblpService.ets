import { LiteratureItem } from '../model/LiteratureItem'
import { hilog } from '@kit.PerformanceAnalysisKit'
import { HttpClient, HttpError } from './HttpClient'

const DOMAIN: number = 0xA000
const TAG: string = 'DblpService'
const DBLP_API: string = 'https://dblp.org/rec/'

/**
 * DBLP Computer Science Bibliography 提取器
 *
 * 纯 API — 只提供元数据索引，不提供 PDF
 * REST API: GET https://dblp.org/rec/{key}.json
 * Key format: journals/nature/Smith23, conf/icse/Smith23
 *
 * PDF 来源：ee 字段(出版商链接) → 回退到 DOI → CrossRef
 *
 * ArkTS 适配：无 JSON.parse (用 regex)、无可选链、无 any
 */
export class DblpService {
  static isDblpUrl(url: string): boolean {
    const lower: string = url.toLowerCase()
    return lower.indexOf('dblp.org/') >= 0
  }

  /**
   * Extract DBLP record key from URL.
   * https://dblp.org/rec/journals/nature/Smith23 → journals/nature/Smith23
   * https://dblp.org/rec/conf/icse/Smith23.html → conf/icse/Smith23
   */
  static extractDblpKey(url: string): string {
    const m: RegExpMatchArray | null = url.match(/dblp\.org\/rec\/([^/?#]+)/)
    if (m !== null && m.length > 1) {
      return m[1].replace(/\.html?$/, '')
    }
    return ''
  }

  /**
   * Fetch metadata from DBLP REST API.
   * GET https://dblp.org/rec/{key}.json
   *
   * JSON structure:
   * { "result": { "hits": { "hit": [{ "info": {
   *     "title": "...", "authors": {"author": [...]},
   *     "year": "2023", "venue": "Nature", "type": "Journal Articles",
   *     "doi": "10.xxx/yyy", "ee": "https://doi.org/10.xxx/yyy"
   *   }}] } } }
   *
   * ArkTS: DBLP JSON is deeply nested with dynamic keys.
   * Use regex extraction from raw JSON string.
   */
  static async fetchMetadataByKey(key: string): Promise<LiteratureItem | null> {
    if (key.length === 0) {
      return null
    }
    const apiUrl: string = DBLP_API + key + '.json'
    try {
      const text: string = await HttpClient.getText({
        url: apiUrl,
        headers: { 'Accept': 'application/json' },
        tag: TAG
      })
      if (text.length === 0) {
        return null
      }
      return DblpService.parseDblpJson(text)
    } catch (e) {
      if (e instanceof HttpError) {
        hilog.warn(DOMAIN, TAG, `DBLP API returned ${e.status}`)
      } else {
        hilog.error(DOMAIN, TAG, `DBLP API failed: ${(e as Error).message}`)
      }
      return null
    }
  }

  /**
   * Parse DBLP JSON response using regex extraction.
   */
  private static parseDblpJson(json: string): LiteratureItem | null {
    const item: LiteratureItem = new LiteratureItem()

    // Title
    item.title = DblpService.extractJsonString(json, 'title')
    if (item.title.length === 0) {
      return null
    }

    // Year
    const yearStr: string = DblpService.extractJsonString(json, 'year')
    if (yearStr.length > 0) {
      const ym: RegExpMatchArray | null = yearStr.match(/(\d{4})/)
      if (ym !== null && ym.length > 1) {
        item.year = parseInt(ym[1])
      }
    }

    // Venue (journal/conference name)
    item.publication = DblpService.extractJsonString(json, 'venue')
    if (item.publication.length === 0) {
      item.publication = DblpService.extractJsonString(json, 'journal')
    }

    // DOI
    item.doi = DblpService.extractJsonString(json, 'doi')

    // Type → itemType
    const typeStr: string = DblpService.extractJsonString(json, 'type')
    if (typeStr.indexOf('Conference') >= 0) {
      item.itemType = 'conferencePaper'
    } else if (typeStr.indexOf('Book') >= 0) {
      item.itemType = 'book'
    } else if (typeStr.indexOf('Chapter') >= 0) {
      item.itemType = 'bookSection'
    } else if (typeStr.indexOf('Thesis') >= 0) {
      item.itemType = 'thesis'
    } else {
      item.itemType = 'journalArticle'
    }

    // Authors — DBLP format: "authors":{"author":[{"text":"Smith, John"},...]}}
    // or single author: "authors":{"author":{"text":"Smith, John"}}
    item.author = DblpService.extractDblpAuthors(json)

    // ee (electronic edition) → link
    const ee: string = DblpService.extractJsonString(json, 'ee')
    if (ee.length > 0) {
      item.link = ee
    }

    hilog.info(DOMAIN, TAG, `DBLP parsed: title=${item.title.substring(0, 60)}`)
    return item
  }

  /**
   * Extract author names from DBLP JSON.
   * DBLP authors format: "author":[{"text":"Smith, John"},{"text":"Doe, Jane"}]
   * or single: "author":{"text":"Smith, John"}
   *
   * Scoped to the "authors" section to avoid matching unrelated "text" fields.
   */
  private static extractDblpAuthors(json: string): string {
    const names: string[] = []

    // Scope to "authors":{"author":[...]} section first
    const authorsSectionMatch: RegExpMatchArray | null = json.match(/"authors"\s*:\s*\{([\s\S]*?)\}\s*,\s*"/)
    let searchScope: string = json
    if (authorsSectionMatch !== null && authorsSectionMatch.length > 1) {
      searchScope = authorsSectionMatch[1]
    }

    // Match all "text":"Name" patterns within the authors section
    const textMatches: RegExpMatchArray | null = searchScope.match(/"text"\s*:\s*"([^"]+)"/g)
    if (textMatches !== null) {
      for (let i: number = 0; i < textMatches.length; i++) {
        const valMatch: RegExpMatchArray | null = textMatches[i].match(/"text"\s*:\s*"([^"]+)"/)
        if (valMatch !== null && valMatch.length > 1) {
          names.push(valMatch[1])
        }
      }
    }
    // If no "text" fields found, try "name" fields within the authors section
    if (names.length === 0) {
      const nameMatches: RegExpMatchArray | null = searchScope.match(/"name"\s*:\s*"([^"]+)"/g)
      if (nameMatches !== null) {
        for (let i: number = 0; i < nameMatches.length; i++) {
          const valMatch: RegExpMatchArray | null = nameMatches[i].match(/"name"\s*:\s*"([^"]+)"/)
          if (valMatch !== null && valMatch.length > 1) {
            names.push(valMatch[1])
          }
        }
      }
    }
    return names.join('; ')
  }

  /**
   * Extract a string value from JSON by key using regex.
   * Matches "key":"value" pattern.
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
