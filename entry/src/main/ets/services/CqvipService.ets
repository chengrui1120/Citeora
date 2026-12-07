import { http } from '@kit.NetworkKit'
import { LiteratureItem } from '../model/LiteratureItem'
import { hilog } from '@kit.PerformanceAnalysisKit'
import { HttpClient, HttpError } from './HttpClient'

const DOMAIN: number = 0xA000
const TAG: string = 'CqvipService'

/**
 * 维普期刊 (CQVIP) 提取器
 *
 * 元数据获取：
 *   1. RefWorks POST 导出 (需登录)
 *   2. 页面 DOM 提取（结构化数据）
 *
 * PDF 下载：需登录 + 机构权限，通过 WebView DownloadDelegate
 *
 * ArkTS 适配：无 JSON.parse、无可选链、无 interface/type、无 Object.assign
 */
export class CqvipService {
  static isCqvipUrl(url: string): boolean {
    const lower: string = url.toLowerCase()
    return lower.indexOf('qikan.cqvip.com') >= 0 || lower.indexOf('cqvip.com') >= 0
  }

  /**
   * Extract article ID from URL.
   * http://qikan.cqvip.com/Qikan/Article/Article?id=123456 → 123456
   */
  static extractArticleId(url: string): string {
    const m: RegExpMatchArray | null = url.match(/[?&]id=([^&]+)/)
    return m !== null && m.length > 1 ? m[1] : ''
  }

  /**
   * Fetch metadata via CQVIP RefWorks export API (requires login).
   * POST http://qikan.cqvip.com/Qikan/Article/Export
   */
  static async fetchRefWorksMetadata(articleId: string, refererUrl: string): Promise<LiteratureItem | null> {
    if (articleId.length === 0) {
      return null
    }
    const exportUrl: string = 'https://qikan.cqvip.com/Qikan/Article/Export'
    const body: string = 'id=' + encodeURIComponent(articleId) + '&format=refworks'
    try {
      const text: string = await HttpClient.getText({
        url: exportUrl,
        method: http.RequestMethod.POST,
        headers: {
          'Content-Type': 'application/x-www-form-urlencoded',
          'Referer': refererUrl
        },
        body: body,
        tag: TAG
      })
      if (text.indexOf('TI') >= 0 || text.indexOf('T1') >= 0) {
        return CqvipService.parseRefWorks(text)
      }
      hilog.warn(DOMAIN, TAG, 'CQVIP RefWorks: response has no RefWorks markers')
      return null
    } catch (e) {
      if (e instanceof HttpError) {
        hilog.warn(DOMAIN, TAG, `CQVIP RefWorks returned ${e.status}`)
      } else {
        hilog.warn(DOMAIN, TAG, `CQVIP RefWorks failed: ${(e as Error).message}`)
      }
      return null
    }
  }

  /**
   * Parse CQVIP RefWorks format.
   * Uses 2-letter codes + dash format: "AU  - Author Name"
   */
  private static parseRefWorks(text: string): LiteratureItem | null {
    const item: LiteratureItem = new LiteratureItem()
    const lines: string[] = text.split('\n')
    let currentField: string = ''
    const fields: Record<string, string> = {}

    for (let i: number = 0; i < lines.length; i++) {
      const line: string = lines[i].trim()
      const m: RegExpMatchArray | null = line.match(/^(\w{2})\s+-\s*(.*)/)
      if (m !== null && m.length > 2) {
        currentField = m[1]
        fields[currentField] = m[2]
      } else if (line.length > 0 && currentField.length > 0) {
        fields[currentField] = fields[currentField] + ' ' + line
      }
    }

    if (fields['TI'] === undefined && fields['T1'] === undefined) {
      return null
    }

    item.title = CqvipService.getField(fields, 'TI').length > 0 ?
      CqvipService.getField(fields, 'TI') : CqvipService.getField(fields, 'T1')
    item.author = CqvipService.parseCqvipAuthors(
      CqvipService.getField(fields, 'AU').length > 0 ?
        CqvipService.getField(fields, 'AU') : CqvipService.getField(fields, 'A1')
    )
    const vn: string = CqvipService.getField(fields, 'VN')
    const jo: string = CqvipService.getField(fields, 'JO')
    const jf: string = CqvipService.getField(fields, 'JF')
    item.publication = vn.length > 0 ? vn : (jo.length > 0 ? jo : jf)
    const dateStr: string = CqvipService.getField(fields, 'PY').length > 0 ?
      CqvipService.getField(fields, 'PY') : (
        CqvipService.getField(fields, 'YR').length > 0 ?
          CqvipService.getField(fields, 'YR') : CqvipService.getField(fields, 'DT')
      )
    if (dateStr.length > 0) {
      const ym: RegExpMatchArray | null = dateStr.match(/(\d{4})/)
      if (ym !== null && ym.length > 1) {
        item.year = parseInt(ym[1])
      }
    }
    item.volume = CqvipService.getField(fields, 'VL')
    item.issue = CqvipService.getField(fields, 'IS')
    const sp: string = CqvipService.getField(fields, 'SP')
    const ep: string = CqvipService.getField(fields, 'EP')
    if (sp.length > 0) {
      item.pages = ep.length > 0 ? sp + '-' + ep : sp
    }
    const ab: string = CqvipService.getField(fields, 'AB')
    const n2: string = CqvipService.getField(fields, 'N2')
    item.summary = ab.length > 0 ? ab : n2
    item.itemType = 'journalArticle'

    if (item.title.length === 0) {
      return null
    }
    hilog.info(DOMAIN, TAG, `CQVIP RefWorks parsed: title=${item.title.substring(0, 60)}`)
    return item
  }

  /**
   * Extract metadata from CQVIP article page HTML.
   */
  static extractFromDom(html: string, url: string): LiteratureItem | null {
    // Title
    const title: string = CqvipService.matchOne(html, [
      /<h1[^>]*class=["'][^"']*article-title[^"']*["'][^>]*>([\s\S]*?)<\/h1>/i,
      /<title>([^<]+)<\/title>/i,
    ])
    if (title.length === 0) {
      return null
    }

    const item: LiteratureItem = new LiteratureItem()
    item.itemType = 'journalArticle'
    item.title = title.replace(/<[^>]+>/g, '').trim()

    // Authors
    const authorStr: string = CqvipService.matchOne(html, [
      /<[^>]*class=["'][^"']*author[^"']*["'][^>]*>([\s\S]*?)<\/[^>]+>/i,
    ])
    if (authorStr.length > 0) {
      item.author = authorStr.replace(/<[^>]+>/g, '').split(/[,，;；]/).map((s: string) => s.trim())
        .filter((s: string) => s.length > 0).join('; ')
    }

    // Journal info — "期刊名 | 2023年 | 第45卷 | 第3期 | 12-15页"
    const journalInfo: string = CqvipService.matchOne(html, [
      /<[^>]*class=["'][^"']*journal[^"']*["'][^>]*>([\s\S]*?)<\/[^>]+>/i,
    ])
    if (journalInfo.length > 0) {
      const parts: string[] = journalInfo.split('|').map((s: string) => s.trim())
      if (parts.length > 0 && parts[0].length > 0) {
        item.publication = parts[0].replace(/年$/, '')
      }
      for (let i: number = 0; i < parts.length; i++) {
        const part: string = parts[i]
        if (item.year === 0) {
          const yearMatch: RegExpMatchArray | null = part.match(/(\d{4})/)
          if (yearMatch !== null && yearMatch.length > 1) {
            item.year = parseInt(yearMatch[1])
          }
        }
        if (item.volume.length === 0) {
          const volMatch: RegExpMatchArray | null = part.match(/第?\s*(\d+)\s*卷/)
          if (volMatch !== null && volMatch.length > 1) {
            item.volume = volMatch[1]
          }
        }
        if (item.issue.length === 0) {
          const issueMatch: RegExpMatchArray | null = part.match(/第?\s*(\d+)\s*期/)
          if (issueMatch !== null && issueMatch.length > 1) {
            item.issue = issueMatch[1]
          }
        }
        if (item.pages.length === 0) {
          const pageMatch: RegExpMatchArray | null = part.match(/(\d+[-–]\d+)\s*页?/)
          if (pageMatch !== null && pageMatch.length > 1) {
            item.pages = pageMatch[1]
          }
        }
      }
    }

    // Abstract
    const abstract: string = CqvipService.matchOne(html, [
      /<[^>]*class=["'][^"']*abstract[^"']*["'][^>]*>([\s\S]*?)<\/[^>]+>/i,
    ])
    if (abstract.length > 0) {
      item.summary = abstract.replace(/<[^>]+>/g, '').trim()
    }

    // Keywords
    const kwStr: string = CqvipService.matchOne(html, [
      /<[^>]*class=["'][^"']*keywords?[^"']*["'][^>]*>([\s\S]*?)<\/[^>]+>/i,
    ])
    if (kwStr.length > 0) {
      item.keywords = kwStr.replace(/<[^>]+>/g, '').split(/[;；,，]/).map((s: string) => s.trim())
        .filter((s: string) => s.length > 0).join('; ')
    }

    item.link = url
    return item
  }

  /**
   * Construct CQVIP PDF download URL.
   * http://qikan.cqvip.com/Qikan/Article/Download?id={id}&type=pdf
   */
  static buildPdfUrl(articleId: string): string {
    if (articleId.length === 0) {
      return ''
    }
    return 'https://qikan.cqvip.com/Qikan/Article/Download?id=' + articleId + '&type=pdf'
  }

  private static parseCqvipAuthors(auStr: string): string {
    if (auStr.length === 0) return ''
    return auStr.split(/[,，;；]/).map((s: string) => s.trim()).filter((s: string) => s.length > 0).join('; ')
  }

  private static getField(fields: Record<string, string>, key: string): string {
    const val: string = fields[key]
    return val !== undefined && val.length > 0 ? val.trim() : ''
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
