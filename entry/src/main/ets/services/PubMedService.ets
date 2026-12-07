import { LiteratureItem } from '../model/LiteratureItem'
import { hilog } from '@kit.PerformanceAnalysisKit'
import { HttpClient, HttpError } from './HttpClient'

const DOMAIN: number = 0xA000
const TAG: string = 'PubMedService'
const EUTILS_BASE: string = 'https://eutils.ncbi.nlm.nih.gov/entrez/eutils/'

/**
 * PubMed/PMC 提取器
 *
 * 元数据获取：NCBI E-utilities API
 *   1. esummary (JSON, lightweight) — 获取标题/作者/期刊/卷期页码
 *   2. efetch (MEDLINE format) — 获取摘要 (esummary 不返回完整摘要)
 *
 * PDF URL：
 *   1. PMC Open Access: elink → PMC ID → PDF URL
 *   2. 出版商链接 (需 Unpaywall 兜底)
 *
 * ArkTS 适配：无 JSON.parse (用 regex 解析 esummary)、无可选链、无 any、无 interface
 */
export class PubMedService {
  static isPubMedUrl(url: string): boolean {
    const lower: string = url.toLowerCase()
    return lower.indexOf('ncbi.nlm.nih.gov/pubmed') >= 0 ||
           lower.indexOf('pubmed.ncbi.nlm.nih.gov') >= 0
  }

  /**
   * Extract PMID from URL.
   * https://pubmed.ncbi.nlm.nih.gov/12345678/ → 12345678
   */
  static extractPmid(url: string): string {
    const m1: RegExpMatchArray | null = url.match(/\/pubmed\/(\d+)/)
    if (m1 !== null && m1.length > 1) {
      return m1[1]
    }
    const m2: RegExpMatchArray | null = url.match(/pubmed\/(\d+)/)
    if (m2 !== null && m2.length > 1) {
      return m2[1]
    }
    return ''
  }

  /**
   * Fetch metadata via E-utilities esummary API.
   * GET esummary.fcgi?db=pubmed&id={PMID}&retmode=json
   *
   * ArkTS: esummary JSON is deeply nested with dynamic keys (PMID as key).
   * JSON.parse throws "Unexpected Object Prop in JSON" for dynamic keys.
   * Solution: regex-based extraction from the raw JSON string.
   */
  static async fetchMetadataByPmid(pmid: string): Promise<LiteratureItem | null> {
    if (pmid.length === 0) {
      return null
    }
    const apiUrl: string = EUTILS_BASE + 'esummary.fcgi?db=pubmed&id=' + pmid + '&retmode=json'
    try {
      const text: string = await HttpClient.getText({
        url: apiUrl,
        headers: { 'Accept': 'application/json' },
        tag: TAG
      })
      if (text.length === 0) {
        return null
      }
      // Extract fields via regex from raw JSON (avoid JSON.parse with dynamic keys)
      const item: LiteratureItem = new LiteratureItem()
      item.itemType = 'journalArticle'

      // Title: "title":"..."
      item.title = PubMedService.extractJsonString(text, 'title')

      // Source (journal): "source":"..."
      item.publication = PubMedService.extractJsonString(text, 'source')

      // Volume/Issue/Pages
      item.volume = PubMedService.extractJsonString(text, 'volume')
      item.issue = PubMedService.extractJsonString(text, 'issue')
      const pages: string = PubMedService.extractJsonString(text, 'pages')
      if (pages.length > 0) {
        item.pages = pages.replace(/–/g, '-')
      }

      // PubDate: "pubdate":"2023 Jan 15" (string) or year as numeric
      const pubdate: string = PubMedService.extractJsonString(text, 'pubdate')
      if (pubdate.length > 0) {
        item.year = PubMedService.parsePubmedYear(pubdate)
      }
      if (item.year === 0) {
        // PubMed esummary may return year as unquoted number: "year":2023
        const yearNum: string = PubMedService.extractJsonNumber(text, 'year')
        if (yearNum.length > 0) {
          item.year = parseInt(yearNum)
        }
      }

      // DOI from ids array: look for "idtype":"doi","value":"10.xxx/yyy"
      item.doi = PubMedService.extractDoiFromIds(text)

      // Authors: "authors":[{"name":"Smith J"},...]
      item.author = PubMedService.extractAuthors(text)

      if (item.title.length === 0) {
        return null
      }

      // Fetch abstract via efetch (esummary doesn't return abstract)
      const abstract: string = await PubMedService.fetchAbstract(pmid)
      if (abstract.length > 0) {
        item.summary = abstract
      }

      item.link = 'https://pubmed.ncbi.nlm.nih.gov/' + pmid + '/'
      hilog.info(DOMAIN, TAG, `PubMed esummary parsed: title=${item.title.substring(0, 60)}`)
      return item
    } catch (e) {
      if (e instanceof HttpError) {
        hilog.warn(DOMAIN, TAG, `PubMed esummary returned ${e.status}`)
      } else {
        hilog.error(DOMAIN, TAG, `PubMed esummary failed: ${(e as Error).message}`)
      }
      return null
    }
  }

  /**
   * Fetch abstract via efetch API (MEDLINE format).
   * GET efetch.fcgi?db=pubmed&id={PMID}&rettype=medline&retmode=text
   * Parse AB field from MEDLINE text.
   */
  static async fetchAbstract(pmid: string): Promise<string> {
    const url: string = EUTILS_BASE + 'efetch.fcgi?db=pubmed&id=' + pmid + '&rettype=medline&retmode=text'
    try {
      const text: string = await HttpClient.getText({
        url: url,
        headers: { 'Accept': 'text/plain' },
        tag: TAG
      })
      return PubMedService.parseMedlineAbstract(text)
    } catch (e) {
      if (e instanceof HttpError) {
        hilog.warn(DOMAIN, TAG, `PubMed efetch abstract: HTTP ${e.status}`)
      } else {
        hilog.warn(DOMAIN, TAG, `PubMed efetch abstract failed: ${(e as Error).message}`)
      }
      return ''
    }
  }

  /**
   * Parse AB (abstract) field from MEDLINE format text.
   * MEDLINE format:
   *   AB  - Abstract text...
   *   AB  - continuation text
   * or:
   *        - continuation text
   */
  private static parseMedlineAbstract(text: string): string {
    const lines: string[] = text.split('\n')
    const abstractLines: string[] = []
    let inAbstract: boolean = false

    for (let i: number = 0; i < lines.length; i++) {
      const line: string = lines[i]
      if (line.match(/^AB\s+-/) !== null) {
        inAbstract = true
        abstractLines.push(line.replace(/^AB\s+-\s*/, ''))
      } else if (line.match(/^\s+-/) !== null && inAbstract) {
        abstractLines.push(line.replace(/^\s+-\s*/, ''))
      } else if (line.match(/^[A-Z]{2}\s+-/) !== null && inAbstract) {
        break
      }
    }
    return abstractLines.join(' ').trim()
  }

  /**
   * Fetch PMC PDF URL via elink API.
   * GET elink.fcgi?dbfrom=pubmed&db=pmc&id={PMID}
   * Extract PMC ID from XML response, construct PDF URL.
   */
  static async fetchPmcPdfUrl(pmid: string): Promise<string> {
    const linkUrl: string = EUTILS_BASE + 'elink.fcgi?dbfrom=pubmed&db=pmc&id=' + pmid
    try {
      const xml: string = await HttpClient.getText({
        url: linkUrl,
        tag: TAG
      })
      // Extract PMC ID from <Id>1234567</Id>
      const pmcIdMatch: RegExpMatchArray | null = xml.match(/<Id>(\d+)<\/Id>/)
      if (pmcIdMatch !== null && pmcIdMatch.length > 1) {
        const pmcId: string = pmcIdMatch[1]
        // Try to get precise PDF URL from PMC page meta tag
        const metaPdfUrl: string = await PubMedService.fetchPmcMetaPdf(pmcId)
        if (metaPdfUrl.length > 0) {
          return metaPdfUrl
        }
        return 'https://www.ncbi.nlm.nih.gov/pmc/articles/PMC' + pmcId + '/pdf/'
      }
      return ''
    } catch (e) {
      if (e instanceof HttpError) {
        hilog.warn(DOMAIN, TAG, `PMC elink: HTTP ${e.status}`)
      } else {
        hilog.warn(DOMAIN, TAG, `PMC elink failed: ${(e as Error).message}`)
      }
      return ''
    }
  }

  /**
   * Fetch citation_pdf_url from PMC article page HTML.
   */
  private static async fetchPmcMetaPdf(pmcId: string): Promise<string> {
    const pmcUrl: string = 'https://www.ncbi.nlm.nih.gov/pmc/articles/PMC' + pmcId + '/'
    try {
      const html: string = await HttpClient.getText({
        url: pmcUrl,
        headers: { 'Accept': 'text/html' },
        tag: TAG
      })
      const metaMatch: RegExpMatchArray | null = html.match(
        /<meta\s+name=["']citation_pdf_url["']\s+content=["']([^"']+)["']/i
      )
      if (metaMatch !== null && metaMatch.length > 1) {
        return metaMatch[1]
      }
      return ''
    } catch (_e) {
      return ''
    }
  }

  // ---- JSON string extraction helpers (avoid JSON.parse with dynamic keys) ----

  /**
   * Extract a string value from JSON by key using regex.
   * Scopes search to "result":{"PMID":{...}} section to avoid header matches.
   * Matches "key":"value" pattern.
   */
  private static extractJsonString(json: string, key: string): string {
    // Scope to the "result" section — PubMed esummary has a header section
    // with its own "title":"PubMed" etc. that we must skip.
    let searchScope: string = json
    const resultIdx: number = json.indexOf('"result"')
    if (resultIdx >= 0) {
      // Find the second '{' after "result" — that's the per-PMID object
      let braceCount: number = 0
      let objStart: number = -1
      for (let i: number = resultIdx; i < json.length; i++) {
        if (json.charAt(i) === '{') {
          braceCount++
          if (braceCount === 2) {
            objStart = i
            break
          }
        }
      }
      if (objStart >= 0) {
        // Find matching closing brace at depth 2
        let depth: number = 2
        let objEnd: number = objStart + 1
        for (let i: number = objStart + 1; i < json.length; i++) {
          if (json.charAt(i) === '{') depth++
          else if (json.charAt(i) === '}') {
            depth--
            if (depth === 1) {
              objEnd = i
              break
            }
          }
        }
        searchScope = json.substring(objStart, objEnd + 1)
      }
    }

    const pattern: string = '"' + key + '"\\s*:\\s*"((?:[^"\\\\]|\\\\.)*)\"'
    const m: RegExpMatchArray | null = searchScope.match(new RegExp(pattern))
    if (m !== null && m.length > 1) {
      return m[1].replace(/\\n/g, '\n').replace(/\\t/g, '\t').replace(/\\"/g, '"').replace(/\\\\/g, '\\')
    }
    return ''
  }

  /**
   * Extract a numeric value from JSON by key.
   * PubMed esummary returns "year":2023 (unquoted number).
   */
  private static extractJsonNumber(json: string, key: string): string {
    let searchScope: string = json
    const resultIdx: number = json.indexOf('"result"')
    if (resultIdx >= 0) {
      let braceCount: number = 0
      let objStart: number = -1
      for (let i: number = resultIdx; i < json.length; i++) {
        if (json.charAt(i) === '{') {
          braceCount++
          if (braceCount === 2) {
            objStart = i
            break
          }
        }
      }
      if (objStart >= 0) {
        let depth: number = 2
        let objEnd: number = objStart + 1
        for (let i: number = objStart + 1; i < json.length; i++) {
          if (json.charAt(i) === '{') depth++
          else if (json.charAt(i) === '}') {
            depth--
            if (depth === 1) {
              objEnd = i
              break
            }
          }
        }
        searchScope = json.substring(objStart, objEnd + 1)
      }
    }
    const pattern: string = '"' + key + '"\\s*:\\s*(\\d+)'
    const m: RegExpMatchArray | null = searchScope.match(new RegExp(pattern))
    if (m !== null && m.length > 1) {
      return m[1]
    }
    return ''
  }

  /**
   * Extract DOI from PubMed ids array.
   * Pattern: "idtype":"doi","value":"10.xxx/yyy"
   */
  private static extractDoiFromIds(json: string): string {
    const m: RegExpMatchArray | null = json.match(/"idtype"\s*:\s*"doi"\s*,\s*"value"\s*:\s*"([^"]+)"/)
    if (m !== null && m.length > 1) {
      return m[1]
    }
    // Also try "type":"doi","value":"10.xxx/yyy"
    const m2: RegExpMatchArray | null = json.match(/"type"\s*:\s*"doi"\s*,\s*"value"\s*:\s*"([^"]+)"/)
    if (m2 !== null && m2.length > 1) {
      return m2[1]
    }
    return ''
  }

  /**
   * Extract author names from PubMed JSON.
   * Pattern: "authors":[{"name":"Smith J"},{"name":"Doe A"}]
   */
  private static extractAuthors(json: string): string {
    // Find the authors array
    const authorsMatch: RegExpMatchArray | null = json.match(/"authors"\s*:\s*\[([\s\S]*?)\]/)
    if (authorsMatch === null || authorsMatch.length < 2) {
      return ''
    }
    const authorsArray: string = authorsMatch[1]
    // Extract all "name":"..." values using matchAll alternative
    const names: string[] = []
    // Use match() with global flag — returns all matches as string[]
    const allNameMatches: RegExpMatchArray | null = authorsArray.match(/"name"\s*:\s*"([^"]+)"/g)
    if (allNameMatches !== null) {
      for (let i: number = 0; i < allNameMatches.length; i++) {
        // Each match is like "name":"Smith J" — extract the value part
        const valMatch: RegExpMatchArray | null = allNameMatches[i].match(/"name"\s*:\s*"([^"]+)"/)
        if (valMatch !== null && valMatch.length > 1) {
          names.push(valMatch[1].trim())
        }
      }
    }
    return names.join('; ')
  }

  /**
   * Parse year from PubMed date string.
   * "2023 Jan 15" → 2023
   */
  private static parsePubmedYear(date: string): number {
    if (date.length === 0) return 0
    const m: RegExpMatchArray | null = date.match(/(\d{4})/)
    if (m !== null && m.length > 1) return parseInt(m[1])
    return 0
  }
}
