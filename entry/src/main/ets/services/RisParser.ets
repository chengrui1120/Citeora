import { LiteratureItem } from '../model/LiteratureItem'
import { hilog } from '@kit.PerformanceAnalysisKit'

const DOMAIN: number = 0xA000
const TAG: string = 'RisParser'

export class RisRecord {
  type: string = ''
  workType: string = ''
  place: string = ''
  edition: string = ''
  accessDate: string = ''
  authors: string[] = []
  title: string = ''
  journal: string = ''
  conference: string = ''
  doi: string = ''
  year: string = ''
  volume: string = ''
  issue: string = ''
  startPage: string = ''
  endPage: string = ''
  abstract: string = ''
  issn: string = ''
  publisher: string = ''
  keywords: string[] = []
  url: string = ''
}

export class RisParser {
  /**
   * Parse RIS text into an array of RisRecord objects.
   * Each record starts with "TY  -" and ends with "ER  -".
   */
  static parse(risText: string): RisRecord[] {
    const records: RisRecord[] = []
    if (risText.length === 0) {
      return records
    }

    const lines: string[] = risText.split('\n')
    let current: RisRecord | null = null
    let currentTag: string = ''

    for (let i: number = 0; i < lines.length; i++) {
      const rawLine: string = lines[i].replace(new RegExp('\\r$'), '')
      const line: string = rawLine.trim()
      if (line.length === 0) {
        continue
      }

      // Empty ER markers lose their trailing space on trim.
      if (/^ER\s+-\s*$/.test(line)) {
        if (current) records.push(current)
        current = null
        currentTag = ''
        continue
      }
      const tagEnd: number = line.indexOf('  - ')
      if (tagEnd < 0 || tagEnd > 6) {
        // RIS permits wrapped values on following indented/non-tag lines.
        // Append them to the preceding text field instead of silently
        // truncating long abstracts, titles, notes or URLs.
        if (current !== null && currentTag.length > 0) {
          RisParser.appendContinuation(current, currentTag, line)
        }
        continue
      }

      const tag: string = line.substring(0, tagEnd).trim()
      const value: string = line.substring(tagEnd + 4).trim()

      if (tag === 'TY') {
        if (current) records.push(current)
        current = new RisRecord()
        current.type = value
        currentTag = tag
      } else if (tag === 'ER') {
        if (current !== null) {
          records.push(current)
        }
        current = null
        currentTag = ''
      } else if (current !== null) {
        RisParser.applyTag(current, tag, value)
        currentTag = tag
      }
    }

    // Handle record without explicit ER tag
    if (current !== null) {
      records.push(current)
    }

    hilog.info(DOMAIN, TAG, `RisParser.parse: parsed ${records.length} record(s)`)
    return records
  }

  /**
   * Parse RIS text expecting exactly one record. Returns null if zero or multiple.
   */
  static parseSingle(risText: string): RisRecord | null {
    const records: RisRecord[] = RisParser.parse(risText)
    if (records.length === 1) {
      return records[0]
    }
    if (records.length > 1) {
      hilog.warn(DOMAIN, TAG, `parseSingle: found ${records.length} records, using first`)
      return records[0]
    }
    return null
  }

  /**
   * Map RIS type codes to Zotero-style item types.
   */
  static risTypeToItemType(risType: string): string {
    const upper: string = risType.toUpperCase()
    if (upper === 'JOUR' || upper === 'JOURNAL') {
      return 'journalArticle'
    }
    if (upper === 'BOOK') {
      return 'book'
    }
    if (upper === 'CHAP' || upper === 'BOOK SECTION') {
      return 'bookChapter'
    }
    if (upper === 'CONF' || upper === 'CPAPER' || upper === 'CONFERENCE PAPER') {
      return 'conferencePaper'
    }
    if (upper === 'THES' || upper === 'DISS' || upper === 'THESIS') {
      return 'thesis'
    }
    if (upper === 'RPRT' || upper === 'REPORT') {
      return 'report'
    }
    if (upper === 'DATA') return 'dataset'
    if (upper === 'COMP') return 'software'
    if (upper === 'UNPB') return 'preprint'
    if (upper === 'PAT') return 'patent'
    if (upper === 'STD') return 'standard'
    if (upper === 'ELEC') return 'webpage'
    if (upper === 'GEN') return 'misc'
    // Default to journalArticle for unknown types
    return 'journalArticle'
  }

  /**
   * Convert a RisRecord to a LiteratureItem.
   */
  static toLiteratureItem(record: RisRecord): LiteratureItem {
    const item: LiteratureItem = new LiteratureItem()
    item.title = record.title
    item.author = record.authors.join('; ')
    item.publication = record.journal
    item.doi = record.doi
    item.volume = record.volume
    item.issue = record.issue
    item.publisher = record.publisher
    item.place = record.place
    item.edition = record.edition
    item.accessDate = record.accessDate
    item.keywords = record.keywords.join(', ')
    item.summary = record.abstract
    item.itemType = RisParser.risTypeToItemType(record.type)
    if (item.itemType === 'conferencePaper') item.conference = record.conference || record.journal
    if (item.itemType === 'thesis') {
      item.itemType = /master|硕士/i.test(record.workType) ? 'mastersthesis' :
        /ph\.?\s?d|doctor|博士/i.test(record.workType) ? 'thesis' : 'unclassifiedThesis'
    }
    item.link = record.url

    // Pages: combine startPage-endPage
    if (record.startPage.length > 0 && record.endPage.length > 0) {
      item.pages = record.startPage + '-' + record.endPage
    } else if (record.startPage.length > 0) {
      item.pages = record.startPage
    }

    // Year
    if (record.year.length > 0) {
      const parsed: number = parseInt(record.year)
      if (parsed > 0) {
        item.year = parsed
      }
    }

    if (item.doi.length > 0 && item.link.length === 0) {
      item.link = 'https://doi.org/' + item.doi
    }

    return item
  }

  private static applyTag(record: RisRecord, tag: string, value: string): void {
    if (tag === 'CY') record.place = value
    else if (tag === 'ET') record.edition = value
    else if (tag === 'Y2') record.accessDate = value
    else if (tag === 'AU' || tag === 'A1' || tag === 'A2' || tag === 'A3' || tag === 'A4') {
      record.authors.push(value)
    } else if (tag === 'T3' && RisParser.risTypeToItemType(record.type) === 'conferencePaper') {
      record.conference = value
    } else if (tag === 'TI' || tag === 'T1' || tag === 'T2' || tag === 'T3') {
      // T1 = primary title; T2/T3 = secondary/tertiary — only set title once
      if (tag === 'TI' || tag === 'T1') {
        record.title = value
      } else if (tag === 'T2' && record.journal.length === 0) {
        // T2 is often the journal name in some RIS variants
        record.journal = value
      }
    } else if (tag === 'JO' || tag === 'JF' || tag === 'JA') {
      record.journal = value
    } else if (tag === 'M3') {
      record.workType = value
    } else if (tag === 'DO') {
      record.doi = value
    } else if (tag === 'Y1' || tag === 'PY') {
      record.year = value
    } else if (tag === 'VL') {
      record.volume = value
    } else if (tag === 'IS') {
      record.issue = value
    } else if (tag === 'SP') {
      record.startPage = value
    } else if (tag === 'EP') {
      record.endPage = value
    } else if (tag === 'AB' || tag === 'N2') {
      record.abstract = value
    } else if (tag === 'SN') {
      record.issn = value
    } else if (tag === 'PB') {
      record.publisher = value
    } else if (tag === 'KW') {
      record.keywords.push(value)
    } else if (tag === 'UR' || tag === 'L1' || tag === 'L2' || tag === 'L3' || tag === 'L4') {
      if (record.url.length === 0) {
        record.url = value
      }
    }
    // Unknown tags are silently skipped
  }

  private static appendContinuation(record: RisRecord, tag: string, value: string): void {
    if (value.length === 0) return
    if (tag === 'TI' || tag === 'T1') {
      record.title = RisParser.appendText(record.title, value)
    } else if (tag === 'T3' && record.conference.length > 0) {
      record.conference = RisParser.appendText(record.conference, value)
    } else if (tag === 'T2' || tag === 'T3' || tag === 'JO' || tag === 'JF' || tag === 'JA') {
      record.journal = RisParser.appendText(record.journal, value)
    } else if (tag === 'AB' || tag === 'N2') {
      record.abstract = RisParser.appendText(record.abstract, value)
    } else if (tag === 'UR' || tag === 'L1' || tag === 'L2' || tag === 'L3' || tag === 'L4') {
      record.url = RisParser.appendText(record.url, value)
    } else if (tag === 'PB') {
      record.publisher = RisParser.appendText(record.publisher, value)
    } else if (tag === 'KW' && record.keywords.length > 0) {
      const lastIndex: number = record.keywords.length - 1
      record.keywords[lastIndex] = RisParser.appendText(record.keywords[lastIndex], value)
    } else if ((tag === 'AU' || tag === 'A1' || tag === 'A2' || tag === 'A3' || tag === 'A4') &&
      record.authors.length > 0) {
      const lastIndex: number = record.authors.length - 1
      record.authors[lastIndex] = RisParser.appendText(record.authors[lastIndex], value)
    }
  }

  private static appendText(existing: string, continuation: string): string {
    return existing.length > 0 ? existing + ' ' + continuation : continuation
  }
}
