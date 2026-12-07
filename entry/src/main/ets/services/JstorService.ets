import { LiteratureItem } from '../model/LiteratureItem'
import { RisParser, RisRecord } from './RisParser'
import { hilog } from '@kit.PerformanceAnalysisKit'
import { HttpClient, HttpError } from './HttpClient'

const DOMAIN: number = 0xA000
const TAG: string = 'JstorService'

export class JstorService {
  /**
   * Check if a URL belongs to JSTOR.
   */
  static isJstorUrl(url: string): boolean {
    const lower: string = url.toLowerCase()
    return lower.indexOf('jstor.org') >= 0
  }

  /**
   * Extract JSTOR ID from URL.
   * Supports: /stable/ID, /pss/ID, /stable/pdfplus/ID, etc.
   */
  static extractJstorId(url: string): string {
    const lower: string = url.toLowerCase()
    // Try /stable/ path
    const stableIdx: number = lower.indexOf('/stable/')
    if (stableIdx >= 0) {
      const raw: string = url.substring(stableIdx + 8)
      return JstorService.extractNumericId(raw)
    }
    // Try /pss/ path
    const pssIdx: number = lower.indexOf('/pss/')
    if (pssIdx >= 0) {
      const raw: string = url.substring(pssIdx + 5)
      return JstorService.extractNumericId(raw)
    }
    return ''
  }

  /**
   * Build PDF URL from JSTOR ID.
   * Format: /stable/pdfplus/{id}.pdf?acceptTC=true
   * Book items (itemType=book) should NOT get a PDF URL.
   */
  static buildPdfUrl(jstorId: string, itemType: string = ''): string {
    if (jstorId.length === 0) {
      return ''
    }
    // Book items don't have downloadable PDFs
    if (itemType === 'book') {
      hilog.info(DOMAIN, TAG, `buildPdfUrl: skipping book item ${jstorId}`)
      return ''
    }
    return 'https://www.jstor.org/stable/pdfplus/' + jstorId + '.pdf?acceptTC=true'
  }

  /**
   * Fetch metadata from JSTOR RIS endpoint.
   * URL: https://www.jstor.org/citation/ris/{jstorId}
   */
  static async fetchRisMetadata(jstorId: string): Promise<LiteratureItem | null> {
    if (jstorId.length === 0) {
      return null
    }

    const url: string = 'https://www.jstor.org/citation/ris/' + jstorId
    try {
      const risText: string = await HttpClient.getText({
        url: url,
        headers: {
          'Accept': 'application/x-research-info-systems',
          'Referer': 'https://www.jstor.org/stable/' + jstorId
        },
        tag: TAG
      })
      const record: RisRecord | null = RisParser.parseSingle(risText)
      if (record !== null) {
        const article: LiteratureItem = RisParser.toLiteratureItem(record)
        hilog.info(DOMAIN, TAG,
          `fetchRisMetadata: parsed RIS for jstorId=${jstorId}, title=${article.title.substring(0, 50)}, type=${article.itemType}`)
        return article
      }
      hilog.warn(DOMAIN, TAG, `JSTOR RIS returned unparseable content for id ${jstorId}`)
      return null
    } catch (e) {
      if (e instanceof HttpError) {
        hilog.warn(DOMAIN, TAG, `JSTOR RIS returned ${e.status} for id ${jstorId}`)
      } else {
        hilog.error(DOMAIN, TAG, `fetchRisMetadata failed: ${(e as Error).message}`)
      }
      return null
    }
  }

  private static extractNumericId(raw: string): string {
    let id: string = ''
    for (let i: number = 0; i < raw.length; i++) {
      const ch: string = raw.charAt(i)
      if (ch >= '0' && ch <= '9') {
        id += ch
      } else {
        break
      }
    }
    return id
  }
}
