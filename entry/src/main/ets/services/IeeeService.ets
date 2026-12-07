import { webview } from '@kit.ArkWeb'
import { LiteratureItem } from '../model/LiteratureItem'
import { BibtexParser } from './BibtexParser'
import { HtmlMetaParser } from './HtmlMetaParser'
import { CookieManager } from './CookieManager'
import { HttpClient, HttpError } from './HttpClient'
import { hilog } from '@kit.PerformanceAnalysisKit'

const DOMAIN: number = 0xA000
const TAG: string = 'IeeeService'
const IEEE_BASE: string = 'https://ieeexplore.ieee.org'
const USER_AGENT: string = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36'

export class IeeeService {
  static getCanonicalDocumentUrl(arnumber: string): string {
    return arnumber.length > 0 ? IEEE_BASE + '/document/' + arnumber : IEEE_BASE
  }

  static extractArnumber(url: string): string {
    const arIdx: number = url.indexOf('arnumber=')
    if (arIdx >= 0) {
      const start: number = arIdx + 9
      let end: number = start
      while (end < url.length && url.charAt(end) >= '0' && url.charAt(end) <= '9') {
        end++
      }
      if (end > start) {
        return url.substring(start, end)
      }
    }
    const docIdx: number = url.indexOf('/document/')
    if (docIdx >= 0) {
      const start: number = docIdx + 10
      let end: number = start
      while (end < url.length && url.charAt(end) >= '0' && url.charAt(end) <= '9') {
        end++
      }
      if (end > start) {
        return url.substring(start, end)
      }
    }
    const absIdx: number = url.indexOf('/abstract/')
    if (absIdx >= 0) {
      const start: number = absIdx + 10
      let end: number = start
      while (end < url.length && url.charAt(end) >= '0' && url.charAt(end) <= '9') {
        end++
      }
      if (end > start) {
        return url.substring(start, end)
      }
    }
    return ''
  }

  static isIeeeUrl(url: string): boolean {
    const lower: string = url.toLowerCase()
    return lower.indexOf('ieeexplore.ieee.org') >= 0
  }

  static async fetchMetadataByArnumber(arnumber: string): Promise<LiteratureItem | null> {
    if (arnumber.length === 0) {
      return null
    }
    const bibtexUrl: string = IEEE_BASE + '/rest/search/citation/format?recordIds=' +
      arnumber + '&fromPage=&citations-format=citation-abstract&download-format=download-bibtex'
    hilog.info(DOMAIN, TAG, `fetchMetadataByArnumber: requesting BibTeX for arnumber=${arnumber}`)

    try {
      const headers: Record<string, string> = {
        'User-Agent': USER_AGENT,
        'Accept': 'application/json',
        'Referer': IeeeService.getCanonicalDocumentUrl(arnumber)
      }
      const cookies: string = CookieManager.getCookiesForUrl(IEEE_BASE)
      if (cookies.length > 0) {
        headers['Cookie'] = cookies
      }
      const resultStr: string = await HttpClient.getText({
        url: bibtexUrl,
        headers: headers,
        tag: TAG
      })
      return IeeeService.parseBibtexResponse(resultStr, arnumber)
    } catch (e) {
      if (e instanceof HttpError) {
        hilog.warn(DOMAIN, TAG, `fetchMetadataByArnumber: HTTP ${e.status}`)
      } else {
        hilog.error(DOMAIN, TAG, `fetchMetadataByArnumber failed: ${(e as Error).message}`)
      }
      return null
    }
  }

  private static parseBibtexResponse(jsonStr: string, arnumber: string): LiteratureItem | null {
    try {
      const obj: Record<string, Object> = JSON.parse(jsonStr) as Record<string, Object>
      // IEEE BibTeX API returns { "data": "bibtex_string" } on success.
      // The data field may be missing when the API returns an error or an
      // unexpected format.  ArkTS Record<string,Object> index access returns
      // type Object at compile time, but the value can be undefined at runtime
      // when the key is absent — accessing .length on undefined crashes.
      // ArkTS restricts hasOwnProperty — use Object.keys().includes() instead.
      const keys: string[] = Object.keys(obj)
      if (!keys.includes('data')) {
        hilog.warn(DOMAIN, TAG, `parseBibtexResponse: no data field, keys=${keys.join(',')}`)
        return null
      }
      // Try to interpret the data field as a BibTeX string.
      // JSON.parse produces primitive strings; `as string` is safe here
      // because we already confirmed the key exists. Validate it's actually
      // a string by checking typeof at runtime.
      const rawData: Object = obj['data']
      let bibtex: string = ''
      if (typeof rawData === 'string') {
        bibtex = IeeeService.unescapeHtml(rawData as string)
      } else {
        hilog.warn(DOMAIN, TAG, 'parseBibtexResponse: data field is not a string')
        return null
      }
      if (bibtex.length === 0) {
        hilog.warn(DOMAIN, TAG, 'parseBibtexResponse: data field is empty after unescape')
        return null
      }

      if (bibtex.indexOf('@') < 0) {
        hilog.warn(DOMAIN, TAG, 'parseBibtexResponse: no @ entry found in bibtex')
        return null
      }
      const atIdx: number = bibtex.indexOf('@')
      bibtex = bibtex.substring(atIdx + 1)

      const article: LiteratureItem = BibtexParser.parse(bibtex)

      if (article.title.length === 0) {
        hilog.warn(DOMAIN, TAG, 'parseBibtexResponse: no title after parsing')
        return null
      }

      // Keep the stable document page rather than a temporary PDF or citations sub-page.
      article.link = IeeeService.getCanonicalDocumentUrl(arnumber)

      hilog.info(DOMAIN, TAG, `parseBibtexResponse: title=${article.title.substring(0, 50)}, doi=${article.doi}`)
      return article
    } catch (e) {
      hilog.error(DOMAIN, TAG, `parseBibtexResponse failed: ${(e as Error).message}`)
      return null
    }
  }

  private static unescapeHtml(s: string): string {
    return HtmlMetaParser.decodeHtmlEntities(s)
  }

  static async fetchPdfUrl(arnumber: string): Promise<string> {
    if (arnumber.length === 0) {
      return ''
    }

    const stampUrl: string = IEEE_BASE + '/stamp/stamp.jsp?tp=&arnumber=' + arnumber
    hilog.info(DOMAIN, TAG, `fetchPdfUrl: fetching stamp.jsp for arnumber=${arnumber}`)

    try {
      const headers: Record<string, string> = {
        'User-Agent': USER_AGENT,
        'Accept': 'text/html,application/xhtml+xml',
        'Referer': IeeeService.getCanonicalDocumentUrl(arnumber)
      }
      const cookies: string = CookieManager.getCookiesForUrl(IEEE_BASE)
      if (cookies.length > 0) {
        headers['Cookie'] = cookies
      }
      const html: string = await HttpClient.getText({
        url: stampUrl,
        headers: headers,
        tag: TAG
      })
      hilog.info(DOMAIN, TAG, `fetchPdfUrl: stamp.jsp returned ${html.length} chars`)
      hilog.info(DOMAIN, TAG, `fetchPdfUrl: stamp.jsp preview: ${html.substring(0, 500)}`)
      const pdfUrl: string = IeeeService.extractPdfUrlFromStampHtml(html, arnumber)
      if (pdfUrl.length > 0) {
        hilog.info(DOMAIN, TAG, `fetchPdfUrl: extracted PDF URL from stamp.jsp: ${pdfUrl}`)
        return pdfUrl
      }
      hilog.warn(DOMAIN, TAG, 'fetchPdfUrl: could not extract PDF URL from stamp.jsp HTML')
    } catch (e) {
      if (e instanceof HttpError) {
        hilog.warn(DOMAIN, TAG, `fetchPdfUrl: stamp.jsp returned HTTP ${e.status}`)
      } else {
        hilog.error(DOMAIN, TAG, `fetchPdfUrl stamp.jsp failed: ${(e as Error).message}`)
      }
    }

    const fallbackUrl: string = IeeeService.buildGetPdfUrl(arnumber)
    hilog.info(DOMAIN, TAG, `fetchPdfUrl: falling back to getPDF.jsp: ${fallbackUrl}`)
    return fallbackUrl
  }

  private static extractPdfUrlFromStampHtml(html: string, arnumber: string): string {
    const lower: string = html.toLowerCase()

    // Check for <frame src="...">
    const frameSrcStart: number = lower.indexOf('frame src="')
    if (frameSrcStart >= 0) {
      const urlStart: number = frameSrcStart + 10
      const urlEnd: number = html.indexOf('"', urlStart)
      if (urlEnd > urlStart) {
        const rawUrl: string = html.substring(urlStart, urlEnd)
        if (rawUrl.indexOf('.pdf') >= 0 || rawUrl.indexOf('getPDF.jsp') >= 0 ||
          rawUrl.indexOf('stampPDF') >= 0 || rawUrl.indexOf('ielx') >= 0 ||
          rawUrl.indexOf('stamp/') >= 0) {
          return IeeeService.resolveUrl(rawUrl, arnumber)
        }
      }
    }

    // Check for <iframe src="...">
    const iframeSrcStart: number = lower.indexOf('iframe src="')
    if (iframeSrcStart >= 0) {
      const urlStart: number = iframeSrcStart + 12
      const urlEnd: number = html.indexOf('"', urlStart)
      if (urlEnd > urlStart) {
        const rawUrl: string = html.substring(urlStart, urlEnd)
        if (rawUrl.indexOf('.pdf') >= 0 || rawUrl.indexOf('getPDF.jsp') >= 0 ||
          rawUrl.indexOf('stampPDF') >= 0 || rawUrl.indexOf('ielx') >= 0 ||
          rawUrl.indexOf('stamp/') >= 0) {
          return IeeeService.resolveUrl(rawUrl, arnumber)
        }
      }
    }

    // Check for single-quoted variants: frame src='...' or iframe src='...'
    const frameSrcSingle: number = lower.indexOf("frame src='")
    if (frameSrcSingle >= 0) {
      const urlStart: number = frameSrcSingle + 11
      const urlEnd: number = html.indexOf("'", urlStart)
      if (urlEnd > urlStart) {
        const rawUrl: string = html.substring(urlStart, urlEnd)
        if (rawUrl.indexOf('.pdf') >= 0 || rawUrl.indexOf('getPDF.jsp') >= 0 ||
          rawUrl.indexOf('stampPDF') >= 0 || rawUrl.indexOf('ielx') >= 0) {
          return IeeeService.resolveUrl(rawUrl, arnumber)
        }
      }
    }

    const iframeSrcSingle: number = lower.indexOf("iframe src='")
    if (iframeSrcSingle >= 0) {
      const urlStart: number = iframeSrcSingle + 12
      const urlEnd: number = html.indexOf("'", urlStart)
      if (urlEnd > urlStart) {
        const rawUrl: string = html.substring(urlStart, urlEnd)
        if (rawUrl.indexOf('.pdf') >= 0 || rawUrl.indexOf('getPDF.jsp') >= 0 ||
          rawUrl.indexOf('stampPDF') >= 0 || rawUrl.indexOf('ielx') >= 0) {
          return IeeeService.resolveUrl(rawUrl, arnumber)
        }
      }
    }

    // Check for <meta HTTP-EQUIV="REFRESH" content="0; url=...">
    const refreshStart: number = lower.indexOf('http-equiv="refresh"')
    if (refreshStart >= 0) {
      const contentStart: number = lower.indexOf('url=', refreshStart)
      if (contentStart >= 0) {
        const urlStart: number = contentStart + 4
        let urlEnd: number = html.indexOf('"', urlStart)
        if (urlEnd < 0) {
          urlEnd = html.indexOf("'", urlStart)
        }
        if (urlEnd > urlStart) {
          const rawUrl: string = html.substring(urlStart, urlEnd).trim()
          if (rawUrl.indexOf('.pdf') >= 0 || rawUrl.indexOf('getPDF.jsp') >= 0) {
            return IeeeService.resolveUrl(rawUrl, arnumber)
          }
        }
      }
    }

    // Check for <embed src="...">
    const embedSrcStart: number = lower.indexOf('embed')
    if (embedSrcStart >= 0) {
      const srcIdx: number = lower.indexOf('src="', embedSrcStart)
      if (srcIdx >= 0 && srcIdx < embedSrcStart + 100) {
        const urlStart: number = srcIdx + 5
        const urlEnd: number = html.indexOf('"', urlStart)
        if (urlEnd > urlStart) {
          const rawUrl: string = html.substring(urlStart, urlEnd)
          if (rawUrl.indexOf('.pdf') >= 0 || rawUrl.indexOf('getPDF.jsp') >= 0) {
            return IeeeService.resolveUrl(rawUrl, arnumber)
          }
        }
      }
    }

    // Check for <a href="...pdf..."> download link
    const hrefIdx: number = lower.indexOf('href="')
    let searchFrom: number = 0
    while (searchFrom < lower.length) {
      const aHref: number = lower.indexOf('href="', searchFrom)
      if (aHref < 0) {
        break
      }
      const urlStart: number = aHref + 6
      const urlEnd: number = html.indexOf('"', urlStart)
      if (urlEnd > urlStart) {
        const rawUrl: string = html.substring(urlStart, urlEnd)
        if (rawUrl.indexOf('.pdf') >= 0 && rawUrl.indexOf('ieeexplore') >= 0) {
          return IeeeService.resolveUrl(rawUrl, arnumber)
        }
      }
      searchFrom = urlEnd + 1
    }

    // Last resort: check for any URL containing arnumber and .pdf
    const arnumberPdfIdx: number = lower.indexOf('arnumber=' + arnumber)
    if (arnumberPdfIdx >= 0) {
      const pdfIdx: number = lower.indexOf('.pdf', arnumberPdfIdx)
      if (pdfIdx >= 0 && pdfIdx < arnumberPdfIdx + 300) {
        const urlStart: number = lower.lastIndexOf('http', pdfIdx)
        if (urlStart >= 0 && urlStart > arnumberPdfIdx - 200) {
          const urlEnd: number = html.indexOf('"', urlStart)
          if (urlEnd > urlStart) {
            const rawUrl: string = html.substring(urlStart, urlEnd)
            if (rawUrl.indexOf('.pdf') >= 0) {
              return rawUrl
            }
          }
        }
      }
    }

    return ''
  }

  static buildGetPdfUrl(arnumber: string): string {
    const referer: string = IeeeService.getCanonicalDocumentUrl(arnumber)
    const refBase64: string = IeeeService.base64Encode(referer)
    return IEEE_BASE + '/stampPDF/getPDF.jsp?tp=&arnumber=' + arnumber + '&ref=' + refBase64
  }

  private static base64Encode(s: string): string {
    const chars: string = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/='
    let result: string = ''
    let i: number = 0
    while (i < s.length) {
      const byte1: number = s.charCodeAt(i)
      i++
      const byte2: number = i < s.length ? s.charCodeAt(i) : 0
      i++
      const byte3: number = i < s.length ? s.charCodeAt(i) : 0
      i++
      const enc1: number = byte1 >> 2
      const enc2: number = ((byte1 & 3) << 4) | (byte2 >> 4)
      let enc3: number = ((byte2 & 15) << 2) | (byte3 >> 6)
      let enc4: number = byte3 & 63
      if (byte2 === 0 && byte3 === 0) {
        enc3 = 64
        enc4 = 64
      } else if (byte3 === 0) {
        enc4 = 64
      }
      result += chars.charAt(enc1) + chars.charAt(enc2) + chars.charAt(enc3) + chars.charAt(enc4)
    }
    return result
  }

  private static resolveUrl(rawUrl: string, arnumber: string): string {
    if (rawUrl.indexOf('http://') === 0 || rawUrl.indexOf('https://') === 0) {
      return rawUrl
    }
    if (rawUrl.charAt(0) === '/') {
      return IEEE_BASE + rawUrl
    }
    return IEEE_BASE + '/' + rawUrl
  }

  /**
   * Extract PDF URL from the stamp.jsp page currently loaded in the WebView.
   * Uses runJavaScript to find iframe/frame src containing getPDF.jsp,
   * extracts arnumber and ref parameters, and builds the full PDF URL.
   * Returns the PDF URL, or '' if extraction fails.
   */
  static extractPdfUrlFromStampPage(controller: webview.WebviewController): Promise<string> {
    const jsScript: string =
      '(function() {' +
      '  var frames = document.querySelectorAll("iframe, frame");' +
      '  for (var i = 0; i < frames.length; i++) {' +
      '    var src = frames[i].getAttribute("src") || "";' +
      '    if (src.indexOf("getPDF.jsp") >= 0 || src.indexOf("stampPDF") >= 0 || src.indexOf(".pdf") >= 0) {' +
      '      return src;' +
      '    }' +
      '  }' +
      '  var embeds = document.querySelectorAll("embed");' +
      '  for (var j = 0; j < embeds.length; j++) {' +
      '    var esrc = embeds[j].getAttribute("src") || "";' +
      '    if (esrc.indexOf("getPDF.jsp") >= 0 || esrc.indexOf("stampPDF") >= 0 || esrc.indexOf(".pdf") >= 0) {' +
      '      return esrc;' +
      '    }' +
      '  }' +
      '  var links = document.querySelectorAll("a");' +
      '  for (var k = 0; k < links.length; k++) {' +
      '    var href = links[k].getAttribute("href") || "";' +
      '    if (href.indexOf("getPDF.jsp") >= 0 || (href.indexOf(".pdf") >= 0 && href.indexOf("ieeexplore") >= 0)) {' +
      '      return href;' +
      '    }' +
      '  }' +
      '  return "";' +
      '})()'

    return new Promise<string>((resolve: (value: string) => void): void => {
      try {
        controller.runJavaScript(jsScript, (err: Error, result: string): void => {
          if (err) {
            hilog.error(DOMAIN, TAG, `extractPdfUrlFromStampPage runJavaScript error: ${err.message}`)
            resolve('')
            return
          }
          if (result.length === 0) {
            hilog.warn(DOMAIN, TAG, 'extractPdfUrlFromStampPage: no PDF URL found in page')
            resolve('')
            return
          }
          hilog.info(DOMAIN, TAG, `extractPdfUrlFromStampPage: found URL=${result}`)
          // Resolve relative URLs
          let pdfUrl: string = result
          if (pdfUrl.indexOf('http://') !== 0 && pdfUrl.indexOf('https://') !== 0) {
            if (pdfUrl.charAt(0) === '/') {
              pdfUrl = IEEE_BASE + pdfUrl
            } else {
              pdfUrl = IEEE_BASE + '/' + pdfUrl
            }
          }
          resolve(pdfUrl)
        })
      } catch (e) {
        hilog.error(DOMAIN, TAG, `extractPdfUrlFromStampPage failed: ${(e as Error).message}`)
        resolve('')
      }
    })
  }
}
