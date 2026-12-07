import { LiteratureItem } from '../model/LiteratureItem'
import { DoiService } from './DoiService'
import { hilog } from '@kit.PerformanceAnalysisKit'
import { HttpClient, HttpError } from './HttpClient'

const DOMAIN: number = 0xA000
const TAG: string = 'ArxivService'
const ARXIV_API: string = 'https://export.arxiv.org/api/query?id_list='

export class ArxivService {
  /**
   * Check if a URL belongs to arXiv.
   */
  static isArxivUrl(url: string): boolean {
    const lower: string = url.toLowerCase()
    return lower.indexOf('arxiv.org') >= 0
  }

  /**
   * Extract arXiv ID from URL.
   * Supports: /abs/ID, /pdf/ID, /pdf/ID.pdf, /format/ID
   * Examples: 2401.12345, 2401.12345v2, cond-mat/0701234
   */
  static extractArxivId(url: string): string {
    const lower: string = url.toLowerCase()
    // Try /abs/ or /pdf/ path
    const patterns: string[] = ['/abs/', '/pdf/', '/format/', '/html/']
    for (let i: number = 0; i < patterns.length; i++) {
      const idx: number = lower.indexOf(patterns[i])
      if (idx >= 0) {
        let raw: string = url.substring(idx + patterns[i].length)
        // Remove .pdf extension if present
        if (raw.toLowerCase().endsWith('.pdf')) {
          raw = raw.substring(0, raw.length - 4)
        }
        // Remove query string and hash
        const qIdx: number = raw.indexOf('?')
        if (qIdx >= 0) {
          raw = raw.substring(0, qIdx)
        }
        const hIdx: number = raw.indexOf('#')
        if (hIdx >= 0) {
          raw = raw.substring(0, hIdx)
        }
        raw = raw.trim()
        if (raw.length > 0) {
          return raw
        }
      }
    }
    return ''
  }

  /**
   * Build PDF URL from arXiv ID by replacing /abs/ with /pdf/.
   * Preserves version number (e.g., 2401.12345v2 → /pdf/2401.12345v2).
   */
  static buildPdfUrl(arxivId: string): string {
    if (arxivId.length === 0) {
      return ''
    }
    return 'https://arxiv.org/pdf/' + arxivId + '.pdf'
  }

  /**
   * Fetch metadata from arXiv API by arXiv ID.
   * Returns LiteratureItem with basic metadata.
   * If the paper has a DOI, also fetches published version metadata via DCN.
   */
  static async fetchMetadataByArxivId(arxivId: string): Promise<LiteratureItem | null> {
    if (arxivId.length === 0) {
      return null
    }

    const url: string = ARXIV_API + encodeURIComponent(arxivId) + '&max_results=1'
    try {
      const xmlStr: string = await HttpClient.getText({
        url: url,
        headers: { 'Accept': 'application/atom+xml' },
        tag: TAG
      })
      const article: LiteratureItem = ArxivService.parseArxivAtomXml(xmlStr)
      if (article.title.length === 0) {
        hilog.warn(DOMAIN, TAG, `fetchMetadataByArxivId: no entry found for ${arxivId}`)
        return null
      }
      article.link = 'https://arxiv.org/abs/' + arxivId

      // If arXiv paper has a DOI (published version), enhance with DCN metadata
      if (article.doi.length > 0) {
        hilog.info(DOMAIN, TAG, `fetchMetadataByArxivId: found DOI ${article.doi}, fetching published version via DCN`)
        const published: LiteratureItem | null =
          await DoiService.fetchMetadataByDoiContentNegotiation(article.doi)
        if (published !== null) {
          // Merge: keep arXiv link, enrich with published metadata
          if (published.title.length > 0) {
            article.title = published.title
          }
          if (published.author.length > 0) {
            article.author = published.author
          }
          if (published.publication.length > 0) {
            article.publication = published.publication
          }
          if (published.year > 0) {
            article.year = published.year
          }
          if (published.summary.length > 0) {
            article.summary = published.summary
          }
          if (published.volume.length > 0) {
            article.volume = published.volume
          }
          if (published.issue.length > 0) {
            article.issue = published.issue
          }
          if (published.pages.length > 0) {
            article.pages = published.pages
          }
          if (published.publisher.length > 0) {
            article.publisher = published.publisher
          }
          if (published.itemType.length > 0) {
            article.itemType = published.itemType
          }
        }
      }
      return article
    } catch (e) {
      if (e instanceof HttpError) {
        hilog.warn(DOMAIN, TAG, `arXiv API returned ${e.status} for ${arxivId}`)
      } else {
        hilog.error(DOMAIN, TAG, `fetchMetadataByArxivId failed: ${(e as Error).message}`)
      }
      return null
    }
  }

  /**
   * Parse arXiv Atom XML response into a LiteratureItem.
   * Extracts: title, author, summary, DOI, year, categories.
   */
  private static parseArxivAtomXml(xmlStr: string): LiteratureItem {
    const article: LiteratureItem = new LiteratureItem()
    article.itemType = 'preprint'

    // Extract title
    const titleStart: number = xmlStr.indexOf('<title>')
    const titleEnd: number = xmlStr.indexOf('</title>')
    // Find the entry title, not the feed title (second <title> element)
    if (titleStart >= 0 && titleEnd > titleStart) {
      const nextTitleStart: number = xmlStr.indexOf('<title>', titleStart + 7)
      if (nextTitleStart >= 0) {
        const nextTitleEnd: number = xmlStr.indexOf('</title>', nextTitleStart + 7)
        if (nextTitleEnd > nextTitleStart) {
          article.title = ArxivService.stripXmlTags(xmlStr.substring(nextTitleStart + 7, nextTitleEnd)).trim()
        }
      } else {
        article.title = ArxivService.stripXmlTags(xmlStr.substring(titleStart + 7, titleEnd)).trim()
      }
    }

    // Extract authors
    const authors: string[] = []
    let authorPos: number = 0
    while (true) {
      const nameStart: number = xmlStr.indexOf('<name>', authorPos)
      if (nameStart < 0) break
      const nameEnd: number = xmlStr.indexOf('</name>', nameStart + 6)
      if (nameEnd < 0) break
      const authorName: string = ArxivService.stripXmlTags(
        xmlStr.substring(nameStart + 6, nameEnd)).trim()
      if (authorName.length > 0) {
        authors.push(authorName)
      }
      authorPos = nameEnd + 7
    }
    article.author = authors.join(', ')

    // Extract summary/abstract
    const summaryStart: number = xmlStr.indexOf('<summary>')
    const summaryEnd: number = xmlStr.indexOf('</summary>')
    if (summaryStart >= 0 && summaryEnd > summaryStart) {
      article.summary = ArxivService.stripXmlTags(
        xmlStr.substring(summaryStart + 9, summaryEnd)).trim()
    }

    // Extract DOI from arxiv:doi element
    const doiStart: number = xmlStr.indexOf('<arxiv:doi>')
    const doiEnd: number = xmlStr.indexOf('</arxiv:doi>')
    if (doiStart >= 0 && doiEnd > doiStart) {
      article.doi = xmlStr.substring(doiStart + 11, doiEnd).trim()
    }

    // Extract published date for year
    const publishedStart: number = xmlStr.indexOf('<published>')
    const publishedEnd: number = xmlStr.indexOf('</published>')
    if (publishedStart >= 0 && publishedEnd > publishedStart) {
      const dateStr: string = xmlStr.substring(publishedStart + 11, publishedEnd).trim()
      if (dateStr.length >= 4) {
        const year: number = parseInt(dateStr.substring(0, 4))
        if (year >= 1990 && year <= 2100) {
          article.year = year
        }
      }
    }

    // Extract categories as keywords
    const categories: string[] = []
    let catPos: number = 0
    while (true) {
      const catStart: number = xmlStr.indexOf('<arxiv:primary_category', catPos)
      if (catStart < 0) break
      const termStart: number = xmlStr.indexOf('term="', catStart)
      if (termStart < 0) break
      const termEnd: number = xmlStr.indexOf('"', termStart + 6)
      if (termEnd < 0) break
      categories.push(xmlStr.substring(termStart + 6, termEnd))
      catPos = termEnd + 1
      // Only need primary category
      break
    }
    if (categories.length > 0) {
      article.keywords = categories.join(', ')
    }

    return article
  }

  private static stripXmlTags(input: string): string {
    let result: string = ''
    let insideTag: boolean = false
    for (let i: number = 0; i < input.length; i++) {
      const ch: string = input.charAt(i)
      if (ch === '<') {
        insideTag = true
      } else if (ch === '>') {
        insideTag = false
      } else if (!insideTag) {
        result += ch
      }
    }
    return result
  }
}
