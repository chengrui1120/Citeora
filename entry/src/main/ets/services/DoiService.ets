import { LiteratureItem } from '../model/LiteratureItem'
import { hilog } from '@kit.PerformanceAnalysisKit'
import { HttpClient, HttpError } from './HttpClient'

const DOMAIN: number = 0xA000
const TAG: string = 'DoiService'
const CROSSREF_API: string = 'https://api.crossref.org/works/'

export class DoiService {
  private static workType(value: string, genre: string): string {
    if (value === 'thesis' || value === 'dissertation') {
      return /master|硕士/i.test(genre) ? 'mastersthesis' :
        /ph\.?\s?d|doctoral|博士/i.test(genre) ? 'thesis' : 'unclassifiedThesis'
    }
    if (value === 'posted-content') return 'preprint'
    if (value === 'book-chapter' || value === 'book-section' || value === 'book-part') return 'bookChapter'
    if (value.includes('proceedings') || value.includes('conference')) return 'conferencePaper'
    if (value.includes('book') || value === 'monograph') return 'book'
    const kind = LiteratureItem.canonicalType(value)
    if (['journalArticle', 'bookChapter', 'webpage', 'report', 'patent', 'standard', 'dataset', 'software',
      'preprint'].includes(kind)) return kind
    return 'misc'
  }

  static async fetchMetadataByDoi(doi: string): Promise<LiteratureItem | null> {
    doi = doi.trim().replace(/^(?:doi:\s*|https?:\/\/(?:dx\.)?doi\.org\/)/i, '').trim()
    if (doi.length === 0) {
      return null
    }
    const url: string = CROSSREF_API + encodeURIComponent(doi)
    try {
      const resultStr: string = await HttpClient.getText({
        url: url,
        headers: { 'Accept': 'application/json' },
        tag: TAG
      })
      const article: LiteratureItem = DoiService.parseCrossrefResponse(resultStr)
      article.doi = doi
      return article
    } catch (e) {
      if (e instanceof HttpError) {
        hilog.warn(DOMAIN, TAG, `Crossref returned ${e.status} for DOI ${doi}`)
      } else {
        hilog.error(DOMAIN, TAG, `fetchMetadataByDoi failed: ${(e as Error).message}`)
      }
      return null
    }
  }

  private static parseCrossrefResponse(jsonStr: string): LiteratureItem {
    const article: LiteratureItem = new LiteratureItem()
    try {
      const obj: Record<string, Object> = JSON.parse(jsonStr) as Record<string, Object>
      const message: Record<string, Object> = obj['message'] as Record<string, Object>

      const titleArr: Object[] = message['title'] as Object[]
      if (titleArr !== null && titleArr !== undefined && titleArr.length > 0) {
        article.title = titleArr[0] as string
      }

      const authorArr: Object[] = message['author'] as Object[]
      if (authorArr !== null && authorArr !== undefined && authorArr.length > 0) {
        const names: string[] = []
        for (let i: number = 0; i < authorArr.length; i++) {
          const auth: Record<string, Object> = authorArr[i] as Record<string, Object>
          const given: string = (auth['given'] as string) ?? ''
          const family: string = (auth['family'] as string) ?? ''
          const fullName: string = (given.length > 0 ? given + ' ' : '') + family
          if (fullName.length > 0) {
            names.push(fullName)
          }
        }
        article.author = names.join(', ')
      }

      const dateParts: Object[] = (message['published-print'] as Record<string, Object>)?.['date-parts'] as Object[]
        ?? (message['published-online'] as Record<string, Object>)?.['date-parts'] as Object[]
        ?? (message['created'] as Record<string, Object>)?.['date-parts'] as Object[]
      if (dateParts !== null && dateParts !== undefined && dateParts.length > 0) {
        const yearPart: Object[] = dateParts[0] as Object[]
        if (yearPart !== null && yearPart !== undefined && yearPart.length > 0) {
          article.year = yearPart[0] as number
        }
      }

      const containerArr: Object[] = message['container-title'] as Object[]
      if (containerArr !== null && containerArr !== undefined && containerArr.length > 0) {
        article.publication = containerArr[0] as string
      }

      const subjectArr: Object[] = message['subject'] as Object[]
      if (subjectArr !== null && subjectArr !== undefined && subjectArr.length > 0) {
        article.keywords = (subjectArr as string[]).join(', ')
      }

      const abstractRaw: string = (message['abstract'] as string) ?? ''
      if (abstractRaw.length > 0) {
        article.summary = DoiService.stripHtmlTags(abstractRaw)
      }

      article.volume = (message['volume'] as string) ?? ''
      article.issue = (message['issue'] as string) ?? ''
      article.pages = (message['page'] as string) ?? ''
      article.publisher = (message['publisher'] as string) ?? ''

      const typeStr: string = (message['type'] as string) ?? ''
      article.itemType = DoiService.workType(typeStr, String(message['degree'] ?? ''))
      article.place = String(message['publisher-location'] ?? '')
      article.edition = String(message['edition-number'] ?? '')
      const event = message['event'] as Record<string, Object>
      if (event) {
        article.conference = String(event['name'] ?? '')
        article.place = String(event['location'] ?? article.place)
      }

      const linkArr: Object[] = message['link'] as Object[]
      if (linkArr !== null && linkArr !== undefined && linkArr.length > 0) {
        const firstLink: Record<string, Object> = linkArr[0] as Record<string, Object>
        article.link = (firstLink['URL'] as string) ?? ''
      }
    } catch (e) {
      hilog.error(DOMAIN, TAG, `parseCrossrefResponse failed: ${(e as Error).message}`)
    }
    return article
  }

  static stripHtmlTags(input: string): string {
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
    return result.trim()
  }

  static async fetchMetadataByContentNegotiation(doi: string): Promise<LiteratureItem | null> {
    if (doi.length === 0) {
      return null
    }
    const url: string = 'https://doi.org/' + encodeURIComponent(doi)
    try {
      const resultStr: string = await HttpClient.getText({
        url: url,
        headers: { 'Accept': 'application/vnd.citationstyles.csl+json' },
        tag: TAG
      })
      const article: LiteratureItem = DoiService.parseCslJsonResponse(resultStr)
      article.doi = doi
      return article
    } catch (e) {
      if (e instanceof HttpError) {
        hilog.warn(DOMAIN, TAG, `Content Negotiation returned ${e.status} for DOI ${doi}`)
      } else {
        hilog.error(DOMAIN, TAG, `fetchMetadataByContentNegotiation failed: ${(e as Error).message}`)
      }
      return null
    }
  }

  private static parseCslJsonResponse(jsonStr: string): LiteratureItem {
    const article: LiteratureItem = new LiteratureItem()
    try {
      const obj: Record<string, Object> = JSON.parse(jsonStr) as Record<string, Object>

      const title: string = (obj['title'] as string) ?? ''
      if (title.length > 0) {
        article.title = title
      }

      const authorArr: Object[] = obj['author'] as Object[]
      if (authorArr !== null && authorArr !== undefined && authorArr.length > 0) {
        const names: string[] = []
        for (let i: number = 0; i < authorArr.length; i++) {
          const auth: Record<string, Object> = authorArr[i] as Record<string, Object>
          const given: string = (auth['given'] as string) ?? ''
          const family: string = (auth['family'] as string) ?? ''
          const fullName: string = (given.length > 0 ? given + ' ' : '') + family
          if (fullName.length > 0) {
            names.push(fullName)
          }
        }
        article.author = names.join(', ')
      }

      const containerTitle: string = (obj['container-title'] as string) ?? ''
      if (containerTitle.length > 0) {
        article.publication = containerTitle
      }

      const issued: Record<string, Object> = obj['issued'] as Record<string, Object>
      if (issued !== null && issued !== undefined) {
        const dateParts: Object[] = issued['date-parts'] as Object[]
        if (dateParts !== null && dateParts !== undefined && dateParts.length > 0) {
          const yearPart: Object[] = dateParts[0] as Object[]
          if (yearPart !== null && yearPart !== undefined && yearPart.length > 0) {
            article.year = yearPart[0] as number
          }
        }
      }

      const abstractText: string = (obj['abstract'] as string) ?? ''
      if (abstractText.length > 0) {
        article.summary = DoiService.stripHtmlTags(abstractText)
      }

      article.volume = (obj['volume'] as string) ?? ''
      article.issue = (obj['issue'] as string) ?? ''
      article.pages = (obj['page'] as string) ?? ''
      article.publisher = (obj['publisher'] as string) ?? ''

      const cslType: string = (obj['type'] as string) ?? ''
      article.itemType = DoiService.workType(cslType, String(obj['genre'] ?? ''))
      article.conference = String(obj['event-title'] ?? obj['event'] ?? '')
      article.place = String(obj['event-place'] ?? obj['publisher-place'] ?? '')
      article.edition = String(obj['edition'] ?? '')

      const linkObj: Record<string, Object> = obj['link'] as Record<string, Object>
      if (linkObj !== null && linkObj !== undefined) {
        article.link = (linkObj['URL'] as string) ?? ''
      } else {
        const urlVal: string = (obj['URL'] as string) ?? ''
        if (urlVal.length > 0) {
          article.link = urlVal
        }
      }
    } catch (e) {
      hilog.error(DOMAIN, TAG, `parseCslJsonResponse failed: ${(e as Error).message}`)
    }
    return article
  }

  static async fetchMetadataByDoiEnhanced(doi: string): Promise<LiteratureItem | null> {
    // DCN first (may get publisher-provided metadata), CrossRef REST API as fallback
    const csl: LiteratureItem | null = await DoiService.fetchMetadataByContentNegotiation(doi)
    const crossref: LiteratureItem | null = await DoiService.fetchMetadataByDoi(doi)

    if (csl === null && crossref === null) {
      return null
    }
    // Use DCN result as the base (more complete when publisher provides it directly)
    if (crossref === null) {
      return csl
    }
    if (csl === null) {
      return crossref
    }

    // Merge: DCN base, CrossRef fills gaps
    const merged: LiteratureItem = csl.clone()
    if (merged.title.length === 0 && crossref.title.length > 0) {
      merged.title = crossref.title
    }
    if (merged.author.length === 0 && crossref.author.length > 0) {
      merged.author = crossref.author
    }
    if (merged.publication.length === 0 && crossref.publication.length > 0) {
      merged.publication = crossref.publication
    }
    if (merged.year === 0 && crossref.year > 0) {
      merged.year = crossref.year
    }
    if (merged.summary.length === 0 && crossref.summary.length > 0) {
      merged.summary = crossref.summary
    }
    if (merged.link.length === 0 && crossref.link.length > 0) {
      merged.link = crossref.link
    }
    if (!merged.place) merged.place = crossref.place
    if (!merged.edition) merged.edition = crossref.edition
    if (!merged.conference) merged.conference = crossref.conference
    if ((!merged.itemType || merged.itemType === 'misc') && crossref.itemType.length > 0) {
      merged.itemType = crossref.itemType
    }
    if (merged.volume.length === 0 && crossref.volume.length > 0) {
      merged.volume = crossref.volume
    }
    if (merged.issue.length === 0 && crossref.issue.length > 0) {
      merged.issue = crossref.issue
    }
    if (merged.pages.length === 0 && crossref.pages.length > 0) {
      merged.pages = crossref.pages
    }
    if (merged.publisher.length === 0 && crossref.publisher.length > 0) {
      merged.publisher = crossref.publisher
    }
    merged.doi = doi
    return merged
  }

  static async fetchMetadataByDoiContentNegotiation(doi: string): Promise<LiteratureItem | null> {
    return DoiService.fetchMetadataByContentNegotiation(doi)
  }

  static async fetchArticleNumberByDoi(doi: string): Promise<string> {
    if (doi.length === 0) {
      return ''
    }
    const url: string = CROSSREF_API + encodeURIComponent(doi)
    try {
      const resultStr: string = await HttpClient.getText({
        url: url,
        headers: { 'Accept': 'application/json' },
        tag: TAG
      })
      const obj: Record<string, Object> = JSON.parse(resultStr) as Record<string, Object>
      const message: Record<string, Object> = obj['message'] as Record<string, Object>
      const articleNumber: string = (message['article-number'] as string) ?? ''
      if (articleNumber.length > 0) {
        return articleNumber
      }
      return ''
    } catch (e) {
      if (e instanceof HttpError) {
        hilog.warn(DOMAIN, TAG, `fetchArticleNumberByDoi: HTTP ${e.status}`)
      } else {
        hilog.error(DOMAIN, TAG, `fetchArticleNumberByDoi failed: ${(e as Error).message}`)
      }
      return ''
    }
  }

  static async searchDoiByQuery(query: string): Promise<string> {
    if (query.length === 0) {
      return ''
    }
    const url: string = CROSSREF_API + '?query=' + encodeURIComponent(query) + '&rows=1'
    try {
      const resultStr: string = await HttpClient.getText({
        url: url,
        headers: { 'Accept': 'application/json' },
        tag: TAG
      })
      const obj: Record<string, Object> = JSON.parse(resultStr) as Record<string, Object>
      const message: Record<string, Object> = obj['message'] as Record<string, Object>
      const items: Object[] = message['items'] as Object[]
      if (items !== null && items !== undefined && items.length > 0) {
        const first: Record<string, Object> = items[0] as Record<string, Object>
        const doi: string = (first['DOI'] as string) ?? ''
        if (doi.length > 0) {
          hilog.info(DOMAIN, TAG, `searchDoiByQuery: found DOI ${doi}`)
          return doi
        }
      }
      hilog.warn(DOMAIN, TAG, `searchDoiByQuery: no DOI found for query: ${query.substring(0, 80)}`)
      return ''
    } catch (e) {
      if (e instanceof HttpError) {
        hilog.warn(DOMAIN, TAG, `searchDoiByQuery: HTTP ${e.status}`)
      } else {
        hilog.error(DOMAIN, TAG, `searchDoiByQuery failed: ${(e as Error).message}`)
      }
      return ''
    }
  }

  /** Resolve a DOI only when Crossref returns an exact normalized title match. */
  static async searchDoiByExactTitle(title: string): Promise<string> {
    const expected: string = DoiService.normalizeTitleForMatch(title)
    if (expected.length < 12) {
      return ''
    }
    const url: string = CROSSREF_API + '?query.title=' + encodeURIComponent(title) + '&rows=5'
    let resultStr: string
    try {
      resultStr = await HttpClient.getText({
        url: url,
        headers: { 'Accept': 'application/json' },
        tag: TAG
      })
    } catch (e) {
      if (e instanceof HttpError) {
        hilog.warn(DOMAIN, TAG, `searchDoiByExactTitle: HTTP ${e.status}`)
      } else {
        hilog.error(DOMAIN, TAG, `searchDoiByExactTitle failed: ${(e as Error).message}`)
      }
      return ''
    }
    const obj: Record<string, Object> = JSON.parse(resultStr) as Record<string, Object>
    const message: Record<string, Object> = obj['message'] as Record<string, Object>
    const items: Object[] = message['items'] as Object[]
    if (items === null || items === undefined) {
      return ''
    }
    let match: string = ''
    for (let index: number = 0; index < items.length; index++) {
      const candidate: Record<string, Object> = items[index] as Record<string, Object>
      const titles: Object[] = candidate['title'] as Object[]
      const candidateTitle: string = titles !== null && titles !== undefined && titles.length > 0 ?
        titles[0] as string : ''
      if (DoiService.normalizeTitleForMatch(candidateTitle) === expected) {
        const doi: string = ((candidate['DOI'] as string) ?? '').trim()
        if (!doi || (match && match.toLowerCase() !== doi.toLowerCase())) return ''
        match = doi
      }
    }
    return match
  }

  private static normalizeTitleForMatch(title: string): string {
    // Retain all scripts, digits and symbols (including math operators).
    // Dropping non-ASCII text can collapse unrelated papers to one title.
    return title.normalize('NFC').trim().toLowerCase().replace(/\s+/g, ' ')
  }

  /**
   * Search Crossref for a DOI by article URL. Useful when Cloudflare blocks direct HTML
   * scraping — Crossref can often find the DOI from the URL itself.
   * Uses the Crossref query.bibliographic endpoint with URL-derived search terms.
   */
  static async searchDoiByUrl(articleUrl: string): Promise<string> {
    if (articleUrl.length === 0) {
      return ''
    }
    // Extract meaningful search terms from the URL path without using URL class
    let searchQuery: string = ''
    try {
      // Parse URL manually — extract hostname and pathname
      let hostname: string = ''
      let pathname: string = ''
      const afterProtocol: number = articleUrl.indexOf('://')
      if (afterProtocol >= 0) {
        const rest: string = articleUrl.substring(afterProtocol + 3)
        const slashIdx: number = rest.indexOf('/')
        if (slashIdx >= 0) {
          hostname = rest.substring(0, slashIdx)
          pathname = rest.substring(slashIdx)
        } else {
          hostname = rest
        }
      }
      // Extract the last meaningful path segment (article identifier)
      const segments: string[] = pathname.split('/').filter((s: string): boolean => s.length > 0)
      if (segments.length > 0) {
        const lastSegment: string = segments[segments.length - 1]
        // Extract publisher name from hostname (e.g. "nature" from nature.com)
        const domainParts: string[] = hostname.split('.')
        const publisherName: string = domainParts.length > 1 ? domainParts[0] : ''
        if (publisherName.length > 0 && publisherName !== 'www') {
          searchQuery = publisherName + ' ' + lastSegment
        } else {
          searchQuery = lastSegment
        }
      }
    } catch (_e) {
      // Manual parsing failed — fall back to the full URL
      searchQuery = articleUrl
    }
    if (searchQuery.length === 0) {
      return ''
    }
    // First try: Crossref URL filter (finds works where the publisher URL matches)
    const filterUrl: string = CROSSREF_API + '?filter=has-full-text:true,url:' +
      encodeURIComponent(articleUrl) + '&rows=1'
    try {
      const resultStr: string = await HttpClient.getText({
        url: filterUrl,
        connectTimeout: 10000,
        readTimeout: 10000,
        tag: TAG
      })
      const obj: Record<string, Object> = JSON.parse(resultStr) as Record<string, Object>
      const message: Record<string, Object> = obj['message'] as Record<string, Object>
      const items: Object[] = message['items'] as Object[]
      if (items !== null && items !== undefined && items.length > 0) {
        const first: Record<string, Object> = items[0] as Record<string, Object>
        const doi: string = (first['DOI'] as string) ?? ''
        if (doi.length > 0) {
          hilog.info(DOMAIN, TAG, `searchDoiByUrl: found DOI ${doi} via URL filter`)
          return doi
        }
      }
    } catch (_e) {
      // URL filter failed — try bibliographic query below
    }
    // Second try: bibliographic query with URL-derived terms
    if (searchQuery.length > 3) {
      return await DoiService.searchDoiByQuery(searchQuery)
    }
    return ''
  }
}
