import { http } from '@kit.NetworkKit'
import { LiteratureItem } from '../model/LiteratureItem'
import { hilog } from '@kit.PerformanceAnalysisKit'
import { HttpClient, HttpError } from './HttpClient'

const DOMAIN: number = 0xA000
const TAG: string = 'CnkiService'

/**
 * 知网 (CNKI) 提取器
 *
 * 元数据获取：RefWorks POST 导出 → DOM 正则兜底
 * PDF URL：两步式 download.aspx（需 Web 组件 cookie）
 *
 * ArkTS 适配：无 JSON.parse、无可选链、无 interface/type
 */
export class CnkiService {
  /**
   * Check if a URL belongs to CNKI.
   */
  static isCnkiUrl(url: string): boolean {
    const lower: string = url.toLowerCase()
    return lower.indexOf('cnki.net') >= 0 || lower.indexOf('cnki.com.cn') >= 0
  }

  /**
   * Extract CNKI article params (dbcode, filename, dbname) from URL.
   */
  static extractCnkiParams(url: string): CnkiParams {
    const params: CnkiParams = new CnkiParams()
    // From URL query string
    const qIdx: number = url.indexOf('?')
    if (qIdx >= 0) {
      const query: string = url.substring(qIdx + 1)
      const pairs: string[] = query.split('&')
      for (let i: number = 0; i < pairs.length; i++) {
        const eqIdx: number = pairs[i].indexOf('=')
        if (eqIdx >= 0) {
          const key: string = pairs[i].substring(0, eqIdx).toLowerCase()
          const val: string = decodeURIComponent(pairs[i].substring(eqIdx + 1))
          if (key === 'dbcode') {
            params.dbcode = val
          } else if (key === 'filename') {
            params.filename = val
          } else if (key === 'dbname') {
            params.dbname = val
          }
        }
      }
    }
    return params
  }

  /**
   * Fetch metadata via CNKI RefWorks export API.
   * POST https://kns.cnki.net/kcms8s/Export/ExportArticle
   */
  static async fetchRefWorksMetadata(params: CnkiParams, refererUrl: string): Promise<LiteratureItem | null> {
    if (params.filename.length === 0 || params.dbcode.length === 0) {
      return null
    }
    const exportUrl: string = 'https://kns.cnki.net/kcms8s/Export/ExportArticle'
    const body: string = 'filename=' + encodeURIComponent(params.filename) +
      '&dbcode=' + encodeURIComponent(params.dbcode) +
      '&dbname=' + encodeURIComponent(params.dbname.length > 0 ? params.dbname : params.dbcode) +
      '&format=Refworks'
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
        return CnkiService.parseRefWorks(text, params)
      }
      hilog.warn(DOMAIN, TAG, 'CNKI RefWorks: response has no RefWorks markers')
      return null
    } catch (e) {
      if (e instanceof HttpError) {
        hilog.warn(DOMAIN, TAG, `CNKI RefWorks returned ${e.status}`)
      } else {
        hilog.error(DOMAIN, TAG, `CNKI RefWorks failed: ${(e as Error).message}`)
      }
      return null
    }
  }

  /**
   * Parse RefWorks format text into LiteratureItem.
   * CNKI RefWorks: RT/TI/AU/JO/PD/VL/IS/PS/AB/KW/DO
   */
  static parseRefWorks(text: string, params: CnkiParams): LiteratureItem | null {
    const item: LiteratureItem = new LiteratureItem()
    const lines: string[] = text.split('\n')
    let currentField: string = ''
    let currentValue: string = ''
    const fields: Record<string, string> = {}

    for (let i: number = 0; i < lines.length; i++) {
      const line: string = lines[i].trim()
      const m: RegExpMatchArray | null = line.match(/^([A-Z]{2})\s+(.*)/)
      if (m !== null && m.length > 2) {
        currentField = m[1]
        currentValue = m[2]
        fields[currentField] = currentValue
      } else if (line.length > 0 && currentField.length > 0) {
        fields[currentField] = fields[currentField] + ' ' + line
      }
    }

    item.title = CnkiService.getField(fields, 'TI')
    item.author = CnkiService.parseCnkiAuthors(CnkiService.getField(fields, 'AU'))
    item.publication = CnkiService.getField(fields, 'JO').length > 0 ?
      CnkiService.getField(fields, 'JO') : CnkiService.getField(fields, 'JF')
    item.year = CnkiService.extractYear(CnkiService.getField(fields, 'PD'))
    item.volume = CnkiService.getField(fields, 'VL')
    item.issue = CnkiService.getField(fields, 'IS')
    item.pages = CnkiService.getField(fields, 'PS').replace(/--/g, '-')
    item.summary = CnkiService.getField(fields, 'AB')
    item.keywords = CnkiService.getField(fields, 'KW')
    item.doi = CnkiService.getField(fields, 'DO')

    // Determine itemType from dbcode
    if (params.dbcode === 'CDFD' || params.dbcode === 'CMFD') {
      item.itemType = 'thesis'
    } else if (params.dbcode === 'CPFD') {
      item.itemType = 'conferencePaper'
    } else {
      const rt: string = CnkiService.getField(fields, 'RT')
      if (rt.indexOf('Dissertation') >= 0 || rt.indexOf('Thesis') >= 0) {
        item.itemType = 'thesis'
      } else if (rt.indexOf('Conference') >= 0) {
        item.itemType = 'conferencePaper'
      } else {
        item.itemType = 'journalArticle'
      }
    }

    if (item.title.length === 0) {
      return null
    }
    hilog.info(DOMAIN, TAG, `CNKI RefWorks parsed: title=${item.title.substring(0, 60)}`)
    return item
  }

  /**
   * Parse CNKI author string (semicolon-separated, Chinese names as-is).
   */
  private static parseCnkiAuthors(auStr: string): string {
    if (auStr.length === 0) {
      return ''
    }
    const names: string[] = auStr.split(';')
    const trimmed: string[] = []
    for (let i: number = 0; i < names.length; i++) {
      const n: string = names[i].trim()
      if (n.length > 0) {
        trimmed.push(n)
      }
    }
    return trimmed.join('; ')
  }

  /**
   * Extract year from date string like "2023-01-15" or "2023".
   */
  private static extractYear(dateStr: string): number {
    if (dateStr.length === 0) {
      return 0
    }
    const m: RegExpMatchArray | null = dateStr.match(/(\d{4})/)
    if (m !== null && m.length > 1) {
      return parseInt(m[1])
    }
    return 0
  }

  private static getField(fields: Record<string, string>, key: string): string {
    const val: string = fields[key]
    return val !== undefined && val.length > 0 ? val.trim() : ''
  }

  /**
   * Construct CNKI PDF download URL.
   * Note: CNKI PDF download is two-step; this returns the first-step URL.
   * In HarmonyOS, WebView DownloadDelegate handles the actual download.
   */
  static buildPdfUrl(params: CnkiParams): string {
    if (params.filename.length === 0 || params.dbcode.length === 0) {
      return ''
    }
    let url: string = 'https://kns.cnki.net/kcms8s/download.aspx?filename=' +
      encodeURIComponent(params.filename) +
      '&dbcode=' + encodeURIComponent(params.dbcode) +
      '&dbname=' + encodeURIComponent(params.dbname.length > 0 ? params.dbname : params.dbcode)
    if (params.filename.endsWith('.pdf') === false) {
      url = url + '&format=pdf'
    }
    return url
  }
}

/**
 * CNKI article parameters (ArkTS class — no interface/type keywords).
 */
export class CnkiParams {
  dbcode: string = ''
  filename: string = ''
  dbname: string = ''
}
