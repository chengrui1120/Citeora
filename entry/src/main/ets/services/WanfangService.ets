import { http } from '@kit.NetworkKit'
import { LiteratureItem } from '../model/LiteratureItem'
import { hilog } from '@kit.PerformanceAnalysisKit'
import { HttpClient, HttpError } from './HttpClient'

const DOMAIN: number = 0xA000
const TAG: string = 'WanfangService'

/**
 * 万方数据 提取器
 *
 * 元数据获取：
 *   1. RefWorks POST 导出 (downExport.do)
 *   2. 页面 DOM + citation_* meta 标签
 *
 * PDF 下载：需要登录 + 机构权限，通过 WebView DownloadDelegate 处理
 *
 * ArkTS 适配：无 JSON.parse、无可选链、无 interface/type、无 as const
 */
export class WanfangService {
  static isWanfangUrl(url: string): boolean {
    const lower: string = url.toLowerCase()
    return lower.indexOf('wanfangdata.com.cn') >= 0
  }

  /**
   * Extract article ID from URL or HTML.
   * URL formats:
   *   https://d.wanfangdata.com.cn/periodical/{journal}/{issue}/{article}
   *   https://d.wanfangdata.com.cn/thesis/{thesisId}
   *   https://kns.wanfangdata.com.cn/...
   */
  static extractArticleId(url: string, html: string): string {
    // From URL path
    const pathPatterns: string[] = ['periodical', 'thesis', 'conference', 'patent', 'standard']
    for (let i: number = 0; i < pathPatterns.length; i++) {
      const idx: number = url.indexOf('/' + pathPatterns[i] + '/')
      if (idx >= 0) {
        const after: string = url.substring(idx + pathPatterns[i].length + 2)
        const slashIdx: number = after.indexOf('/')
        const qIdx: number = after.indexOf('?')
        const hashIdx: number = after.indexOf('#')
        let end: number = after.length
        if (slashIdx >= 0 && slashIdx < end) end = slashIdx
        if (qIdx >= 0 && qIdx < end) end = qIdx
        if (hashIdx >= 0 && hashIdx < end) end = hashIdx
        // For periodical, the ID is the last segment
        if (pathPatterns[i] === 'periodical') {
          const segments: string[] = after.substring(0, end).split('/')
          if (segments.length > 0) {
            return segments[segments.length - 1]
          }
        } else {
          return after.substring(0, end)
        }
      }
    }

    // From HTML meta tag
    const metaMatch: RegExpMatchArray | null = html.match(/<meta\s+name=["'](?:wanfang|article)[-_]id["']\s+content=["']([^"']+)["']/i)
    if (metaMatch !== null && metaMatch.length > 1) {
      return metaMatch[1]
    }

    // From JS variable
    const jsMatch: RegExpMatchArray | null = html.match(/(?:articleId|thesisId|documentId)\s*=\s*['"]([^'"]+)['"]/i)
    if (jsMatch !== null && jsMatch.length > 1) {
      return jsMatch[1]
    }

    return ''
  }

  /**
   * Fetch metadata via Wanfang RefWorks export API.
   * POST https://www.wanfangdata.com.cn/oa/export/downExport.do
   */
  static async fetchRefWorksMetadata(articleId: string, refererUrl: string): Promise<LiteratureItem | null> {
    if (articleId.length === 0) {
      return null
    }
    const exportUrl: string = 'https://www.wanfangdata.com.cn/oa/export/downExport.do'
    const body: string = 'id=' + encodeURIComponent(articleId) + '&format=refworks&language=zh'
    try {
      const text: string = await HttpClient.getText({
        url: exportUrl,
        method: http.RequestMethod.POST,
        headers: {
          'Content-Type': 'application/x-www-form-urlencoded',
          'Accept': 'text/plain, */*',
          'Referer': refererUrl
        },
        body: body,
        tag: TAG
      })
      if (text.indexOf('RT ') >= 0 || text.indexOf('TI ') >= 0) {
        return WanfangService.parseRefWorks(text)
      }
      hilog.warn(DOMAIN, TAG, 'Wanfang RefWorks: response has no RefWorks markers')
      return null
    } catch (e) {
      if (e instanceof HttpError) {
        hilog.warn(DOMAIN, TAG, `Wanfang RefWorks returned ${e.status}`)
      } else {
        hilog.error(DOMAIN, TAG, `Wanfang RefWorks failed: ${(e as Error).message}`)
      }
      return null
    }
  }

  /**
   * Parse Wanfang RefWorks format text.
   * Fields: RT/TI/TIE/AU/JO/PD/VL/IS/PS/AB/KW/DO
   */
  private static parseRefWorks(text: string): LiteratureItem | null {
    const item: LiteratureItem = new LiteratureItem()
    const lines: string[] = text.split('\n')
    let currentField: string = ''
    const fields: Record<string, string> = {}

    for (let i: number = 0; i < lines.length; i++) {
      const line: string = lines[i].trim()
      const m: RegExpMatchArray | null = line.match(/^([A-Z]{2,3})\s+(.*)/)
      if (m !== null && m.length > 2) {
        currentField = m[1]
        fields[currentField] = m[2]
      } else if (line.length > 0 && currentField.length > 0) {
        fields[currentField] = fields[currentField] + ' ' + line
      }
    }

    item.title = WanfangService.getField(fields, 'TI')
    item.author = WanfangService.parseCnkiAuthors(WanfangService.getField(fields, 'AU'))
    const jo: string = WanfangService.getField(fields, 'JO')
    const jf: string = WanfangService.getField(fields, 'JF')
    item.publication = jo.length > 0 ? jo : jf
    item.year = WanfangService.extractYear(WanfangService.getField(fields, 'PD'))
    item.volume = WanfangService.getField(fields, 'VL')
    item.issue = WanfangService.getField(fields, 'IS')
    item.pages = WanfangService.getField(fields, 'PS').replace(/--/g, '-')
    item.summary = WanfangService.getField(fields, 'AB')
    item.keywords = WanfangService.getField(fields, 'KW').split(/[;；]/).map((s: string) => s.trim()).filter((s: string) => s.length > 0).join('; ')
    item.doi = WanfangService.getField(fields, 'DO')

    const rt: string = WanfangService.getField(fields, 'RT').toLowerCase()
    if (rt.indexOf('dissertation') >= 0 || rt.indexOf('thesis') >= 0) {
      item.itemType = 'thesis'
    } else if (rt.indexOf('conference') >= 0) {
      item.itemType = 'conferencePaper'
    } else {
      item.itemType = 'journalArticle'
    }

    if (item.title.length === 0) {
      return null
    }
    hilog.info(DOMAIN, TAG, `Wanfang RefWorks parsed: title=${item.title.substring(0, 60)}`)
    return item
  }

  /**
   * Extract metadata from Wanfang HTML DOM.
   * Wanfang new version supports citation_* meta tags.
   * Old version uses div-based layout.
   */
  static extractFromDom(html: string, url: string): LiteratureItem | null {
    // Try citation_* meta tags first (new version)
    const citationTitle: string = WanfangService.matchMeta(html, 'citation_title')
    if (citationTitle.length > 0) {
      return WanfangService.extractFromMetaTags(html, url)
    }

    // Old version DOM extraction
    const domTitle: string = WanfangService.matchOne(html, [
      /<h1[^>]*>([\s\S]*?)<\/h1>/i,
    ])
    if (domTitle.length === 0) {
      return null
    }

    const item: LiteratureItem = new LiteratureItem()
    item.title = domTitle.replace(/<[^>]+>/g, '').trim()
    item.itemType = 'journalArticle'

    // Authors
    const authorStr: string = WanfangService.matchOne(html, [
      /<[^>]*class=["'][^"']*author[^"']*["'][^>]*>([\s\S]*?)<\/[^>]+>/i,
    ])
    if (authorStr.length > 0) {
      item.author = authorStr.replace(/<[^>]+>/g, '').split(/[;，,]/).map((s: string) => s.trim())
        .filter((s: string) => s.length > 0).join('; ')
    }

    // Journal info
    const journalStr: string = WanfangService.matchOne(html, [
      /<[^>]*class=["'][^"']*(?:source|journal)[^"']*["'][^>]*>([\s\S]*?)<\/[^>]+>/i,
    ])
    if (journalStr.length > 0) {
      item.publication = journalStr.replace(/<[^>]+>/g, '').trim()
    }

    // Year
    const dateMatch: RegExpMatchArray | null = html.match(/(\d{4})[-/年]/)
    if (dateMatch !== null && dateMatch.length > 1) {
      item.year = parseInt(dateMatch[1])
    }

    // Abstract
    const abstract: string = WanfangService.matchOne(html, [
      /<[^>]*class=["'][^"']*abstract[^"']*["'][^>]*>([\s\S]*?)<\/[^>]+>/i,
    ])
    if (abstract.length > 0) {
      item.summary = abstract.replace(/<[^>]+>/g, '').trim()
    }

    // Keywords
    const kwStr: string = WanfangService.matchOne(html, [
      /<[^>]*class=["'][^"']*keyword[^"']*["'][^>]*>([\s\S]*?)<\/[^>]+>/i,
    ])
    if (kwStr.length > 0) {
      item.keywords = kwStr.replace(/<[^>]+>/g, '').split(/[;；,，]/).map((s: string) => s.trim())
        .filter((s: string) => s.length > 0).join('; ')
    }

    // DOI
    const doi: string = WanfangService.matchOne(html, [
      /\b(10\.[0-9]{4,}\/[^\s"'<>&]+)\b/,
    ])
    if (doi.length > 0) {
      item.doi = doi
    }

    item.link = url
    return item
  }

  /**
   * Extract from Wanfang citation_* meta tags (new version).
   */
  private static extractFromMetaTags(html: string, url: string): LiteratureItem | null {
    const item: LiteratureItem = new LiteratureItem()
    item.itemType = 'journalArticle'

    item.title = WanfangService.matchMeta(html, 'citation_title')
    if (item.title.length === 0) {
      return null
    }

    // Authors (multiple citation_author tags)
    const authors: string[] = []
    const authorMatches: RegExpMatchArray | null = html.match(/<meta\s+name=["']citation_author["']\s+content=["']([^"']+)["']/gi)
    if (authorMatches !== null) {
      for (let i: number = 0; i < authorMatches.length; i++) {
        const valMatch: RegExpMatchArray | null = authorMatches[i].match(/content=["']([^"']+)["']/i)
        if (valMatch !== null && valMatch.length > 1) {
          authors.push(valMatch[1])
        }
      }
    }
    item.author = authors.join('; ')

    item.publication = WanfangService.matchMeta(html, 'citation_journal_title')
    const dateStr: string = WanfangService.matchMeta(html, 'citation_date')
    if (dateStr.length > 0) {
      item.year = WanfangService.extractYear(dateStr)
    }
    item.volume = WanfangService.matchMeta(html, 'citation_volume')
    item.issue = WanfangService.matchMeta(html, 'citation_issue')
    const firstPage: string = WanfangService.matchMeta(html, 'citation_firstpage')
    const lastPage: string = WanfangService.matchMeta(html, 'citation_lastpage')
    if (firstPage.length > 0 && lastPage.length > 0) {
      item.pages = firstPage + '-' + lastPage
    } else if (firstPage.length > 0) {
      item.pages = firstPage
    }
    item.summary = WanfangService.matchMeta(html, 'citation_abstract')
    item.doi = WanfangService.matchMeta(html, 'citation_doi')
    item.link = url

    const kwStr: string = WanfangService.matchMeta(html, 'citation_keywords')
    if (kwStr.length > 0) {
      item.keywords = kwStr.split(/[;；,，]/).map((s: string) => s.trim())
        .filter((s: string) => s.length > 0).join('; ')
    }

    return item
  }

  /**
   * Extract PDF URL from Wanfang HTML.
   */
  static extractPdfUrl(html: string, articleId: string): string {
    // From JS variable
    const jsMatch: RegExpMatchArray | null = html.match(/(?:pdfUrl|pdfURL|downloadUrl)\s*=\s*['"]([^'"]+\.pdf[^'"]*)['"]/i)
    if (jsMatch !== null && jsMatch.length > 1) {
      return jsMatch[1]
    }
    // From citation_pdf_url meta
    const metaMatch: RegExpMatchArray | null = html.match(/<meta\s+name=["']citation_pdf_url["']\s+content=["']([^"']+)["']/i)
    if (metaMatch !== null && metaMatch.length > 1) {
      return metaMatch[1]
    }
    // From <a> tag
    const aMatch: RegExpMatchArray | null = html.match(/<a[^>]*href=["']([^"']*\.pdf[^"']*)["']/i)
    if (aMatch !== null && aMatch.length > 1) {
      const href: string = aMatch[1]
      if (href.indexOf('http') === 0) {
        return href
      }
      return 'https://www.wanfangdata.com.cn' + href
    }
    return ''
  }

  private static parseCnkiAuthors(auStr: string): string {
    if (auStr.length === 0) return ''
    return auStr.split(';').map((s: string) => s.trim()).filter((s: string) => s.length > 0).join('; ')
  }

  private static extractYear(dateStr: string): number {
    if (dateStr.length === 0) return 0
    const m: RegExpMatchArray | null = dateStr.match(/(\d{4})/)
    if (m !== null && m.length > 1) return parseInt(m[1])
    return 0
  }

  private static getField(fields: Record<string, string>, key: string): string {
    const val: string = fields[key]
    return val !== undefined && val.length > 0 ? val.trim() : ''
  }

  private static matchMeta(html: string, name: string): string {
    // Search for <meta name="NAME" content="VALUE"> or <meta name='NAME' content='VALUE'>
    // Use indexOf-based approach to avoid new RegExp with mixed quotes
    const searchDouble: string = '<meta name="' + name + '" content="'
    const searchSingle: string = "<meta name='" + name + "' content='"

    let valueStart: number = -1
    let quoteChar: string = '"'
    let idx: number = html.indexOf(searchDouble)
    if (idx >= 0) {
      valueStart = idx + searchDouble.length
      quoteChar = '"'
    } else {
      idx = html.indexOf(searchSingle)
      if (idx >= 0) {
        valueStart = idx + searchSingle.length
        quoteChar = "'"
      }
    }

    if (valueStart < 0) return ''
    const endIdx: number = html.indexOf(quoteChar, valueStart)
    if (endIdx < 0) return ''
    return html.substring(valueStart, endIdx).trim()
  }

  private static matchOne(html: string, patterns: RegExp[]): string {
    for (let i: number = 0; i < patterns.length; i++) {
      const m: RegExpMatchArray | null = html.match(patterns[i])
      if (m !== null && m.length > 1) {
        return m[1].trim()
      }
    }
    return ''
  }
}
