import { hilog } from '@kit.PerformanceAnalysisKit'

const DOMAIN: number = 0xA000
const TAG: string = 'HtmlMetaParser'

export class HtmlMetaResult {
  doi: string = ''
  title: string = ''
  authors: string = ''
  journal: string = ''
  year: number = 0
  abstractText: string = ''
  pdfUrl: string = ''
  publicationDate: string = ''
  // Extended fields for enhanced Embedded Metadata parsing
  volume: string = ''
  issue: string = ''
  firstPage: string = ''
  lastPage: string = ''
  issn: string = ''
  isbn: string = ''
  publisher: string = ''
  language: string = ''
  keywords: string = ''
  pmid: string = ''
  itemType: string = ''
  pii: string = ''
}

export class HtmlMetaParser {
  static parse(html: string): HtmlMetaResult {
    const result: HtmlMetaResult = new HtmlMetaResult()
    if (html.length === 0) {
      return result
    }

    const headEnd: number = html.indexOf('</head>')
    const headHtml: string = headEnd > 0 ? html.substring(0, headEnd) : html

    const metaTags: Array<string> = HtmlMetaParser.extractMetaTags(headHtml)
    const metaMap: Record<string, string> = {}

    for (let i: number = 0; i < metaTags.length; i++) {
      const tag: string = metaTags[i]
      const name: string = HtmlMetaParser.extractMetaName(tag)
      const property: string = HtmlMetaParser.extractMetaProperty(tag)
      const content: string = HtmlMetaParser.extractMetaContent(tag)

      if (content.length === 0) {
        continue
      }

      const key: string = name.length > 0 ? name.toLowerCase() : property.toLowerCase()
      if (key.length > 0) {
        if (metaMap[key] === undefined || (metaMap[key] as string).length === 0) {
          metaMap[key] = content
        } else if (key === 'citation_author' || key === 'dc.creator') {
          metaMap[key] = (metaMap[key] as string) + '; ' + content
        }
      }
    }

    result.doi = HtmlMetaParser.decodeHtmlEntities(
      HtmlMetaParser.getFirst(metaMap, ['citation_doi', 'dc.identifier', 'dc.identifier.doi']))
    result.title = HtmlMetaParser.decodeHtmlEntities(
      HtmlMetaParser.getFirst(metaMap, ['citation_title', 'dc.title', 'og:title']))
    result.authors = HtmlMetaParser.decodeHtmlEntities(
      HtmlMetaParser.getFirst(metaMap, ['citation_author', 'dc.creator']))
    result.journal = HtmlMetaParser.decodeHtmlEntities(HtmlMetaParser.getFirst(metaMap, [
      'citation_journal_title', 'citation_conference_title', 'dc.source', 'og:site_name'
    ]))
    result.abstractText = HtmlMetaParser.decodeHtmlEntities(
      HtmlMetaParser.getFirst(metaMap, ['citation_abstract', 'dc.description', 'og:description']))
    result.pdfUrl = HtmlMetaParser.decodeHtmlEntities(HtmlMetaParser.getFirst(metaMap, ['citation_pdf_url']))
    result.publicationDate = HtmlMetaParser.decodeHtmlEntities(HtmlMetaParser.getFirst(metaMap, [
      'citation_date', 'citation_publication_date', 'dc.date', 'dc.date.issued'
    ]))

    const yearStr: string = HtmlMetaParser.getFirst(metaMap, ['citation_year'])
    if (yearStr.length > 0) {
      const parsed: number = parseInt(yearStr)
      if (parsed > 0) {
        result.year = parsed
      }
    }
    if (result.year === 0 && result.publicationDate.length > 0) {
      const yearFromPub: number = HtmlMetaParser.extractYearFromDate(result.publicationDate)
      if (yearFromPub > 0) {
        result.year = yearFromPub
      }
    }

    if (result.doi.length > 0) {
      const lowerDoi: string = result.doi.toLowerCase()
      if (lowerDoi.indexOf('doi:') === 0) {
        result.doi = result.doi.substring(4).trim()
      } else if (lowerDoi.indexOf('urn:doi:') === 0) {
        result.doi = result.doi.substring(8).trim()
      }
    }

    hilog.info(DOMAIN, TAG, `HtmlMetaParser: doi=${result.doi}, title=${result.title.substring(0, 50)}, pdfUrl=${result.pdfUrl.length > 0 ? 'yes' : 'no'}`)
    return result
  }

  /**
   * Enhanced parse method mapping 20+ citation_* meta tags to HtmlMetaResult extended fields.
   * Preserves the original parse() behavior while adding volume/issue/pages/ISSN/ISBN/
   * publisher/language/keywords/PMID/itemType inference.
   */
  static parseEnhanced(html: string): HtmlMetaResult {
    const result: HtmlMetaResult = new HtmlMetaResult()
    if (html.length === 0) {
      return result
    }

    const headEnd: number = html.indexOf('</head>')
    const headHtml: string = headEnd > 0 ? html.substring(0, headEnd) : html

    const metaTags: Array<string> = HtmlMetaParser.extractMetaTags(headHtml)
    const metaMap: Record<string, string> = {}

    for (let i: number = 0; i < metaTags.length; i++) {
      const tag: string = metaTags[i]
      const name: string = HtmlMetaParser.extractMetaName(tag)
      const property: string = HtmlMetaParser.extractMetaProperty(tag)
      const content: string = HtmlMetaParser.extractMetaContent(tag)

      if (content.length === 0) {
        continue
      }

      const key: string = name.length > 0 ? name.toLowerCase() : property.toLowerCase()
      if (key.length > 0) {
        if (metaMap[key] === undefined || (metaMap[key] as string).length === 0) {
          metaMap[key] = content
        } else if (key === 'citation_author' || key === 'dc.creator') {
          metaMap[key] = (metaMap[key] as string) + '; ' + content
        } else if (key === 'citation_keywords') {
          metaMap[key] = (metaMap[key] as string) + '; ' + content
        }
      }
    }

    // Core fields (same as parse())
    result.doi = HtmlMetaParser.decodeHtmlEntities(
      HtmlMetaParser.getFirst(metaMap, ['citation_doi', 'dc.identifier', 'dc.identifier.doi']))
    result.title = HtmlMetaParser.decodeHtmlEntities(
      HtmlMetaParser.getFirst(metaMap, ['citation_title', 'dc.title', 'og:title']))
    result.authors = HtmlMetaParser.decodeHtmlEntities(
      HtmlMetaParser.getFirst(metaMap, ['citation_author', 'dc.creator']))
    result.journal = HtmlMetaParser.decodeHtmlEntities(HtmlMetaParser.getFirst(metaMap, [
      'citation_journal_title', 'citation_conference_title', 'dc.source', 'og:site_name'
    ]))
    result.abstractText = HtmlMetaParser.decodeHtmlEntities(
      HtmlMetaParser.getFirst(metaMap, ['citation_abstract', 'dc.description', 'og:description']))
    result.pdfUrl = HtmlMetaParser.decodeHtmlEntities(HtmlMetaParser.getFirst(metaMap, ['citation_pdf_url']))
    result.publicationDate = HtmlMetaParser.decodeHtmlEntities(HtmlMetaParser.getFirst(metaMap, [
      'citation_date', 'citation_publication_date', 'dc.date', 'dc.date.issued'
    ]))

    // Extended fields
    result.volume = HtmlMetaParser.decodeHtmlEntities(
      HtmlMetaParser.getFirst(metaMap, ['citation_volume']))
    result.issue = HtmlMetaParser.decodeHtmlEntities(
      HtmlMetaParser.getFirst(metaMap, ['citation_issue']))
    result.firstPage = HtmlMetaParser.decodeHtmlEntities(
      HtmlMetaParser.getFirst(metaMap, ['citation_firstpage']))
    result.lastPage = HtmlMetaParser.decodeHtmlEntities(
      HtmlMetaParser.getFirst(metaMap, ['citation_lastpage']))
    result.issn = HtmlMetaParser.decodeHtmlEntities(
      HtmlMetaParser.getFirst(metaMap, ['citation_issn']))
    result.isbn = HtmlMetaParser.decodeHtmlEntities(
      HtmlMetaParser.getFirst(metaMap, ['citation_isbn']))
    result.publisher = HtmlMetaParser.decodeHtmlEntities(
      HtmlMetaParser.getFirst(metaMap, ['citation_publisher']))
    result.language = HtmlMetaParser.decodeHtmlEntities(
      HtmlMetaParser.getFirst(metaMap, ['citation_language']))
    result.keywords = HtmlMetaParser.decodeHtmlEntities(
      HtmlMetaParser.getFirst(metaMap, ['citation_keywords']))
    result.pmid = HtmlMetaParser.decodeHtmlEntities(
      HtmlMetaParser.getFirst(metaMap, ['citation_pmid']))

    // Year
    const yearStr: string = HtmlMetaParser.getFirst(metaMap, ['citation_year'])
    if (yearStr.length > 0) {
      const parsed: number = parseInt(yearStr)
      if (parsed > 0) {
        result.year = parsed
      }
    }
    if (result.year === 0 && result.publicationDate.length > 0) {
      const yearFromPub: number = HtmlMetaParser.extractYearFromDate(result.publicationDate)
      if (yearFromPub > 0) {
        result.year = yearFromPub
      }
    }

    // DOI normalization
    if (result.doi.length > 0) {
      const lowerDoi: string = result.doi.toLowerCase()
      if (lowerDoi.indexOf('doi:') === 0) {
        result.doi = result.doi.substring(4).trim()
      } else if (lowerDoi.indexOf('urn:doi:') === 0) {
        result.doi = result.doi.substring(8).trim()
      }
    }

    // Infer item type from meta tags
    result.itemType = HtmlMetaParser.inferItemType(metaMap)

    hilog.info(DOMAIN, TAG,
      `parseEnhanced: doi=${result.doi}, title=${result.title.substring(0, 50)}, itemType=${result.itemType}, volume=${result.volume}, issue=${result.issue}`)
    return result
  }

  /**
   * Infer Zotero-style item type from citation_* meta tags.
   * Priority: citation_dissertation_institution > citation_technical_report_institution >
   * citation_book_title > citation_conference_title > default journalArticle.
   */
  static inferItemType(metaMap: Record<string, string>): string {
    const dissertation: string = metaMap['citation_dissertation_institution'] ?? ''
    if (dissertation.length > 0) {
      return 'thesis'
    }
    const techReport: string = metaMap['citation_technical_report_institution'] ?? ''
    if (techReport.length > 0) {
      return 'report'
    }
    const bookTitle: string = metaMap['citation_book_title'] ?? ''
    if (bookTitle.length > 0) {
      return 'bookSection'
    }
    const confTitle: string = metaMap['citation_conference_title'] ?? ''
    if (confTitle.length > 0) {
      return 'conferencePaper'
    }
    return 'journalArticle'
  }

  /** Decode named and numeric entities, including doubly escaped values such as &amp;#x2014;. */
  static decodeHtmlEntities(value: string): string {
    let decoded: string = value
    for (let pass: number = 0; pass < 2; pass++) {
      decoded = decoded.split('&amp;').join('&')
      decoded = decoded.split('&lt;').join('<')
      decoded = decoded.split('&gt;').join('>')
      decoded = decoded.split('&quot;').join('"')
      decoded = decoded.split('&#39;').join("'")
      decoded = decoded.split('&apos;').join("'")
      decoded = decoded.split('&nbsp;').join(' ')
      decoded = HtmlMetaParser.decodeNumericEntities(decoded)
    }
    return decoded.trim()
  }

  private static decodeNumericEntities(value: string): string {
    let result: string = ''
    let cursor: number = 0
    while (cursor < value.length) {
      const entityStart: number = value.indexOf('&#', cursor)
      if (entityStart < 0) {
        result += value.substring(cursor)
        break
      }
      result += value.substring(cursor, entityStart)
      const entityEnd: number = value.indexOf(';', entityStart + 2)
      if (entityEnd < 0 || entityEnd - entityStart > 12) {
        result += value.substring(entityStart, entityStart + 2)
        cursor = entityStart + 2
        continue
      }
      const body: string = value.substring(entityStart + 2, entityEnd)
      const isHex: boolean = body.startsWith('x') || body.startsWith('X')
      const digits: string = isHex ? body.substring(1) : body
      const codePoint: number = parseInt(digits, isHex ? 16 : 10)
      if (isNaN(codePoint) || codePoint <= 0 || codePoint > 0x10FFFF) {
        result += value.substring(entityStart, entityEnd + 1)
      } else if (codePoint <= 0xFFFF) {
        result += String.fromCharCode(codePoint)
      } else {
        const adjusted: number = codePoint - 0x10000
        result += String.fromCharCode(0xD800 + (adjusted >> 10), 0xDC00 + (adjusted & 0x3FF))
      }
      cursor = entityEnd + 1
    }
    return result
  }

  private static extractMetaTags(html: string): Array<string> {
    const tags: Array<string> = []
    let pos: number = 0
    while (pos < html.length) {
      const start: number = html.indexOf('<meta', pos)
      if (start < 0) {
        break
      }
      const end: number = html.indexOf('>', start + 5)
      if (end < 0) {
        break
      }
      tags.push(html.substring(start, end + 1))
      pos = end + 1
    }
    return tags
  }

  private static extractMetaName(tag: string): string {
    const nameIdx: number = tag.indexOf('name=')
    if (nameIdx < 0) {
      return ''
    }
    return HtmlMetaParser.extractAttrValue(tag, nameIdx + 5)
  }

  private static extractMetaProperty(tag: string): string {
    const propIdx: number = tag.indexOf('property=')
    if (propIdx < 0) {
      return ''
    }
    return HtmlMetaParser.extractAttrValue(tag, propIdx + 9)
  }

  private static extractMetaContent(tag: string): string {
    const contentIdx: number = tag.indexOf('content=')
    if (contentIdx < 0) {
      return ''
    }
    return HtmlMetaParser.extractAttrValue(tag, contentIdx + 8)
  }

  private static extractAttrValue(tag: string, startIdx: number): string {
    if (startIdx >= tag.length) {
      return ''
    }
    let i: number = startIdx
    while (i < tag.length && (tag.charAt(i) === ' ' || tag.charAt(i) === '\t' ||
      tag.charAt(i) === '\n' || tag.charAt(i) === '\r')) {
      i++
    }
    if (i >= tag.length) {
      return ''
    }
    const quoteChar: string = tag.charAt(i)
    if (quoteChar === '"' || quoteChar === "'") {
      const closeIdx: number = tag.indexOf(quoteChar, i + 1)
      if (closeIdx > i) {
        return tag.substring(i + 1, closeIdx)
      }
      return ''
    }
    let end: number = i
    while (end < tag.length && tag.charAt(end) !== ' ' && tag.charAt(end) !== '>' &&
      tag.charAt(end) !== '/' && tag.charAt(end) !== '\t' && tag.charAt(end) !== '\n') {
      end++
    }
    return tag.substring(i, end)
  }

  private static getFirst(map: Record<string, string>, keys: Array<string>): string {
    for (let i: number = 0; i < keys.length; i++) {
      const val: string | undefined = map[keys[i]]
      if (val !== undefined && val.length > 0) {
        return val
      }
    }
    return ''
  }

  private static extractYearFromDate(dateStr: string): number {
    if (dateStr.length < 4) {
      return 0
    }
    for (let i: number = 0; i <= dateStr.length - 4; i++) {
      const segment: string = dateStr.substring(i, i + 4)
      const year: number = parseInt(segment)
      if (year >= 1800 && year <= 2100) {
        return year
      }
    }
    return 0
  }
}
