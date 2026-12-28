/**
 * CslJsonParser — CSL JSON import parser.
 *
 * Parses CSL JSON (Citation Style Language JSON) into LiteratureItem objects.
 * CSL JSON is the standard format used by Zotero, Mendeley, and other
 * reference managers for data interchange.
 *
 * ArkTS constraints: No JSON.parse on dynamic data, no any/unknown, no
 * for...of on arrays. Uses regex extraction from raw JSON strings.
 *
 * Usage:
 *   const items: LiteratureItem[] = CslJsonParser.parse(cslJsonText)
 *   const single: LiteratureItem = CslJsonParser.parseSingle(itemJsonText)
 */
import { LiteratureItem } from '../model/LiteratureItem'
import { hilog } from '@kit.PerformanceAnalysisKit'

const DOMAIN: number = 0xA000
const TAG: string = 'CslJsonParser'

/** CSL JSON author/editor extracted from raw JSON */
class CslCreator {
  family: string = ''
  given: string = ''
  literal: string = ''
}

export class CslJsonParser {
  /**
   * Parse a CSL JSON string (array or single object) into LiteratureItem[].
   */
  static parse(jsonText: string): LiteratureItem[] {
    const items: LiteratureItem[] = []
    if (jsonText.length === 0) {
      return items
    }

    const trimmed: string = jsonText.trim()

    // Single object (starts with {)
    if (trimmed.charAt(0) === '{') {
      const item: LiteratureItem = CslJsonParser.parseSingleItem(trimmed)
      if (item.title.length > 0) {
        items.push(item)
      }
      return items
    }

    // Array (starts with [)
    if (trimmed.charAt(0) === '[') {
      const itemStrings: string[] = CslJsonParser.splitJsonArray(trimmed)
      for (let i: number = 0; i < itemStrings.length; i++) {
        const item: LiteratureItem = CslJsonParser.parseSingleItem(itemStrings[i])
        if (item.title.length > 0) {
          items.push(item)
        }
      }
    }

    hilog.info(DOMAIN, TAG, `CslJsonParser.parse: parsed ${items.length} item(s)`)
    return items
  }

  /**
   * Parse a single CSL JSON object string into a LiteratureItem.
   */
  static parseSingle(jsonText: string): LiteratureItem {
    return CslJsonParser.parseSingleItem(jsonText.trim())
  }

  // ═══════════════════════════════════════════════════════
  //  Private — Item parsing
  // ═══════════════════════════════════════════════════════

  private static parseSingleItem(jsonStr: string): LiteratureItem {
    const item: LiteratureItem = new LiteratureItem()

    if (jsonStr.length === 0 || jsonStr.charAt(0) !== '{') {
      return item
    }

    // Type
    const cslType: string = CslJsonParser.extractStringValue(jsonStr, 'type')
    item.itemType = CslJsonParser.mapType(cslType)
    if (cslType === 'article' && /^preprint$/i.test(CslJsonParser.extractStringValue(jsonStr, 'genre'))) {
      item.itemType = 'preprint'
    }
    item.place = CslJsonParser.extractStringValue(jsonStr, 'event-place') ||
      CslJsonParser.extractStringValue(jsonStr, 'publisher-place')
    item.edition = CslJsonParser.extractStringValue(jsonStr, 'edition') ||
      CslJsonParser.extractStringValue(jsonStr, 'version')
    try {
      const record = JSON.parse(jsonStr) as Record<string, Object>
      const date = record['accessed'] as Record<string, Object>
      if (date) item.accessDate = String(date['literal'] ?? date['raw'] ?? '')
    } catch (_) {
      // Tolerant parsing below still recovers the other fields.
    }
    if (item.itemType === 'thesis') {
      const genre = CslJsonParser.extractStringValue(jsonStr, 'genre')
      item.itemType = /master|硕士/i.test(genre) ? 'mastersthesis' :
        /ph\.?\s?d|doctor|博士/i.test(genre) ? 'thesis' : 'unclassifiedThesis'
    }
    item.conference = CslJsonParser.extractStringValue(jsonStr, 'event-title') ||
      CslJsonParser.extractStringValue(jsonStr, 'event')

    // Title
    item.title = CslJsonParser.extractStringValue(jsonStr, 'title')

    // DOI — try both "DOI" and "doi"
    item.doi = CslJsonParser.extractStringValue(jsonStr, 'DOI')
    if (item.doi.length === 0) {
      item.doi = CslJsonParser.extractStringValue(jsonStr, 'doi')
    }

    // Publication title (container-title)
    item.publication = CslJsonParser.extractStringValue(jsonStr, 'container-title')
    if (item.publication.length === 0) {
      item.publication = CslJsonParser.extractStringValue(jsonStr, 'container-title-short')
    }

    // Abstract
    item.summary = CslJsonParser.extractStringValue(jsonStr, 'abstract')

    // URL
    item.link = CslJsonParser.extractStringValue(jsonStr, 'URL')
    if (item.link.length === 0) {
      item.link = CslJsonParser.extractStringValue(jsonStr, 'url')
    }

    // Publisher
    item.publisher = CslJsonParser.extractStringValue(jsonStr, 'publisher')

    // Volume (numeric, may appear as string in JSON)
    const volumeStr: string = CslJsonParser.extractNumberOrStringValue(jsonStr, 'volume')
    if (volumeStr.length > 0) {
      item.volume = volumeStr
    }

    // Issue
    const issueStr: string = CslJsonParser.extractNumberOrStringValue(jsonStr, 'issue')
    if (issueStr.length > 0) {
      item.issue = issueStr
    }

    // Pages
    const pages: string = CslJsonParser.extractStringValue(jsonStr, 'page')
    if (pages.length > 0) {
      item.pages = pages.replace(/--/g, '-')
    }

    // Language
    item.language = CslJsonParser.extractStringValue(jsonStr, 'language')

    // Authors
    const authors: CslCreator[] = CslJsonParser.extractCreators(jsonStr, 'author')
    const editors: CslCreator[] = CslJsonParser.extractCreators(jsonStr, 'editor')

    // Build author string
    const authorParts: string[] = []
    for (let i: number = 0; i < authors.length; i++) {
      const a: CslCreator = authors[i]
      if (a.literal.length > 0) {
        authorParts.push(a.literal)
      } else if (a.family.length > 0 && a.given.length > 0) {
        authorParts.push(a.family + ', ' + a.given)
      } else if (a.family.length > 0) {
        authorParts.push(a.family)
      }
    }
    item.author = authorParts.join('; ')

    // Date
    const year: number = CslJsonParser.extractYear(jsonStr)
    if (year > 0) {
      item.year = year
    }

    // Keywords
    const keywordStr: string = CslJsonParser.extractStringValue(jsonStr, 'keyword')
    if (keywordStr.length > 0) {
      const kwParts: string[] = keywordStr.split(/[,;]\s*/)
      const validKw: string[] = []
      for (let i: number = 0; i < kwParts.length; i++) {
        const kw: string = kwParts[i].trim()
        if (kw.length > 0) {
          validKw.push(kw)
        }
      }
      item.keywords = validKw.join('; ')
    }

    return item
  }

  // ═══════════════════════════════════════════════════════
  //  Private — JSON extraction
  // ═══════════════════════════════════════════════════════

  /**
   * Extract a string value from JSON: "key":"value" or "key":"value"
   * Handles escaped quotes in values.
   */
  private static extractStringValue(jsonStr: string, key: string): string {
    // Pattern: "key" : "value"  (value may contain escaped quotes \")
    // We need to find "key" followed by : followed by "value"
    const searchKey: string = '"' + key + '"'
    const keyPos: number = jsonStr.indexOf(searchKey)
    if (keyPos < 0) {
      return ''
    }

    // Find colon after key
    const afterKey: string = jsonStr.substring(keyPos + searchKey.length)
    const colonPos: number = afterKey.indexOf(':')
    if (colonPos < 0) {
      return ''
    }

    // Find opening quote of value
    const afterColon: string = afterKey.substring(colonPos + 1).trimStart()
    if (afterColon.length === 0 || afterColon.charAt(0) !== '"') {
      // Value might be null, number, or array/object — not a string
      return ''
    }

    // Extract value between quotes, handling escaped quotes
    const valueStart: number = 1
    let i: number = valueStart
    let result: string = ''
    while (i < afterColon.length) {
      const ch: string = afterColon.charAt(i)
      if (ch === '\\' && i + 1 < afterColon.length) {
        // Escaped character
        const nextCh: string = afterColon.charAt(i + 1)
        if (nextCh === '"') {
          result += '"'
        } else if (nextCh === 'n') {
          result += '\n'
        } else if (nextCh === 't') {
          result += '\t'
        } else if (nextCh === '\\') {
          result += '\\'
        } else {
          result += ch + nextCh
        }
        i += 2
      } else if (ch === '"') {
        // End of string
        return result
      } else {
        result += ch
        i++
      }
    }

    return result
  }

  /**
   * Extract a value that may be a number or string: "key":123 or "key":"123"
   */
  private static extractNumberOrStringValue(jsonStr: string, key: string): string {
    // First try as string
    const strVal: string = CslJsonParser.extractStringValue(jsonStr, key)
    if (strVal.length > 0) {
      return strVal
    }

    // Try as number: "key":123
    const searchKey: string = '"' + key + '"'
    const keyPos: number = jsonStr.indexOf(searchKey)
    if (keyPos < 0) {
      return ''
    }

    const afterKey: string = jsonStr.substring(keyPos + searchKey.length)
    const colonPos: number = afterKey.indexOf(':')
    if (colonPos < 0) {
      return ''
    }

    const afterColon: string = afterKey.substring(colonPos + 1).trimStart()
    // Extract digits
    let numEnd: number = 0
    while (numEnd < afterColon.length) {
      const ch: string = afterColon.charAt(numEnd)
      if ((ch >= '0' && ch <= '9') || ch === '-') {
        numEnd++
      } else {
        break
      }
    }

    if (numEnd > 0) {
      return afterColon.substring(0, numEnd)
    }

    return ''
  }

  /**
   * Extract creators (authors/editors/translators) from a CSL JSON array field.
   * Pattern: "author":[{"family":"Smith","given":"John"},...]
   */
  private static extractCreators(jsonStr: string, field: string): CslCreator[] {
    const creators: CslCreator[] = []

    const searchKey: string = '"' + field + '"'
    const keyPos: number = jsonStr.indexOf(searchKey)
    if (keyPos < 0) {
      return creators
    }

    const afterKey: string = jsonStr.substring(keyPos + searchKey.length)
    const colonPos: number = afterKey.indexOf(':')
    if (colonPos < 0) {
      return creators
    }

    const afterColon: string = afterKey.substring(colonPos + 1).trimStart()
    if (afterColon.length === 0 || afterColon.charAt(0) !== '[') {
      return creators
    }

    // Find the matching ] for the array
    let depth: number = 0
    let arrayEnd: number = -1
    for (let i: number = 0; i < afterColon.length; i++) {
      const ch: string = afterColon.charAt(i)
      if (ch === '[') {
        depth++
      } else if (ch === ']') {
        depth--
        if (depth === 0) {
          arrayEnd = i
          break
        }
      }
    }

    if (arrayEnd < 0) {
      return creators
    }

    const arrayContent: string = afterColon.substring(1, arrayEnd)

    // Split by top-level objects ({...})
    const objStrings: string[] = CslJsonParser.splitJsonArray('[' + arrayContent + ']')

    for (let i: number = 0; i < objStrings.length; i++) {
      const objStr: string = objStrings[i]
      const creator: CslCreator = new CslCreator()

      // Extract literal (for CJK names)
      creator.literal = CslJsonParser.extractStringValue(objStr, 'literal')

      // Extract family and given
      if (creator.literal.length === 0) {
        creator.family = CslJsonParser.extractStringValue(objStr, 'family')
        creator.given = CslJsonParser.extractStringValue(objStr, 'given')
      }

      if (creator.literal.length > 0 || creator.family.length > 0) {
        creators.push(creator)
      }
    }

    return creators
  }

  /**
   * Extract year from CSL date field.
   * Pattern: "issued":{"date-parts":[[2023,1,15]]} or "issued":{"raw":"2023-01-15"}
   */
  private static extractYear(jsonStr: string): number {
    // Try date fields in priority order
    const dateFields: string[] = ['issued', 'available', 'submitted', 'created', 'published']
    for (let f: number = 0; f < dateFields.length; f++) {
      const year: number = CslJsonParser.extractYearFromField(jsonStr, dateFields[f])
      if (year > 0) {
        return year
      }
    }
    return 0
  }

  private static extractYearFromField(jsonStr: string, field: string): number {
    const searchKey: string = '"' + field + '"'
    const keyPos: number = jsonStr.indexOf(searchKey)
    if (keyPos < 0) {
      return 0
    }

    const afterKey: string = jsonStr.substring(keyPos + searchKey.length)
    const colonPos: number = afterKey.indexOf(':')
    if (colonPos < 0) {
      return 0
    }

    const afterColon: string = afterKey.substring(colonPos + 1).trimStart()

    // Method 1: "raw" field inside date object
    const rawMatch: RegExpMatchArray | null = afterColon.match(/"raw"\s*:\s*"(\d{4})/)
    if (rawMatch !== null && rawMatch.length > 1) {
      return parseInt(rawMatch[1])
    }

    // Method 2: "date-parts":[[2023,...]]
    const dpMatch: RegExpMatchArray | null = afterColon.match(/"date-parts"\s*:\s*\[\s*\[\s*(\d{4})/)
    if (dpMatch !== null && dpMatch.length > 1) {
      return parseInt(dpMatch[1])
    }

    return 0
  }

  // ═══════════════════════════════════════════════════════
  //  Private — JSON array splitting
  // ═══════════════════════════════════════════════════════

  /**
   * Split a JSON array string "[{...},{...}]" into individual object strings.
   * Returns the content between top-level { } braces (without the outer braces).
   */
  private static splitJsonArray(arrayStr: string): string[] {
    const items: string[] = []
    if (arrayStr.length < 2 || arrayStr.charAt(0) !== '[') {
      return items
    }

    let depth: number = 0
    let itemStart: number = -1
    let inString: boolean = false
    let escape: boolean = false

    for (let i: number = 0; i < arrayStr.length; i++) {
      const ch: string = arrayStr.charAt(i)

      if (escape) {
        escape = false
        continue
      }

      if (ch === '\\' && inString) {
        escape = true
        continue
      }

      if (ch === '"') {
        inString = !inString
        continue
      }

      if (inString) {
        continue
      }

      if (ch === '{') {
        if (depth === 0) {
          itemStart = i
        }
        depth++
      } else if (ch === '}') {
        depth--
        if (depth === 0 && itemStart >= 0) {
          items.push(arrayStr.substring(itemStart, i + 1))
          itemStart = -1
        }
      }
    }

    return items
  }

  // ═══════════════════════════════════════════════════════
  //  Private — Type mapping
  // ═══════════════════════════════════════════════════════

  private static mapType(cslType: string): string {
    if (cslType === 'article' || cslType === 'article-journal') {
      return 'journalArticle'
    }
    if (cslType === 'article-magazine') {
      return 'magazineArticle'
    }
    if (cslType === 'article-newspaper') {
      return 'newspaperArticle'
    }
    if (cslType === 'book') {
      return 'book'
    }
    if (cslType === 'chapter') {
      return 'bookChapter'
    }
    if (cslType === 'paper-conference') {
      return 'conferencePaper'
    }
    if (cslType === 'patent' || cslType === 'standard' || cslType === 'dataset' || cslType === 'software') return cslType
    if (cslType === 'thesis') {
      return 'thesis'
    }
    if (cslType === 'report' || cslType === 'report-series') {
      return 'report'
    }
    if (cslType === 'webpage' || cslType === 'post' || cslType === 'post-weblog') {
      return 'webpage'
    }
    if (cslType === 'document') return 'misc'
    if (cslType === 'manuscript') {
      return 'manuscript'
    }
    if (cslType === 'review' || cslType === 'review-book' || cslType === 'periodical') {
      return 'journalArticle'
    }
    // Default: document for all other types
    return 'journalArticle'
  }
}
