import { util } from '@kit.ArkTS'
import { ServiceMsg } from '../utils/ServiceMsg'
import { fileIo as fs } from '@kit.CoreFileKit'
import { hilog } from '@kit.PerformanceAnalysisKit'

const DOMAIN: number = 0xA000
const TAG: string = 'PdfValidator'

/** PDF 验证结果 */
export class PdfValidationResult {
  valid: boolean = false
  error: string = ''
  details: PdfDetails = new PdfDetails()
}

/** PDF 详细信息 */
export class PdfDetails {
  /** 文件大小（字节） */
  size: number = 0
  /** PDF 版本（如 1.7） */
  version: string = ''
  /** 是否有 %%EOF 尾部 */
  hasEof: boolean = false
  /** 是否有 xref 交叉引用表 */
  hasXref: boolean = false
  /** 是否为 HTML（ScienceDirect 常见） */
  isHtml: boolean = false
  /** 是否为 gzip 压缩 */
  isGzipped: boolean = false
  /** 前 200 字节的文本预览 */
  headerPreview: string = ''
  /** 尾部 200 字节的文本预览 */
  footerPreview: string = ''
}

/**
 * PdfValidator - PDF 文件完整性验证
 *
 * 解决 ScienceDirect 的 "Invalid PDF structure" 问题：
 *
 * 根因分析：
 *   ScienceDirect 的 PDF URL（如 /pii/xxx/pdfft）不是直接 PDF，
 *   而是一个重定向页面，需要：
 *   1. 服务器端 302 重定向到 CDN URL
 *   2. CDN 返回的 PDF 可能被 gzip 压缩
 *   3. 如果 cookie/referer 不对，CDN 返回 HTML 错误页（HTTP 200！）
 *   4. 如果下载超时，PDF 被截断（缺 %%EOF 尾部）
 *
 * 验证流程（6 项检查）：
 *   1. 文件大小检查（太小的肯定是错误页）
 *   2. HTML 内容检测（ScienceDirect 常返回 HTML 而不是 PDF）
 *   3. gzip 检测（未解压的压缩内容）
 *   4. 魔数检查：%PDF- 头部
 *   5. EOF 尾部检查：%%EOF 标记（截断检测）
 *   6. xref 交叉引用表检查
 */
export class PdfValidator {
  /** 最小 PDF 大小（一个最简单的 PDF 至少 500 字节） */
  private static readonly MIN_PDF_SIZE: number = 500
  /** PDF 头部魔数 */
  private static readonly PDF_MAGIC: string = '%PDF-'
  /** PDF 尾部标记 */
  private static readonly PDF_EOF: string = '%%EOF'
  /** HTML 标记 */
  private static readonly HTML_MARKERS: string[] = ['<!doctype', '<html', '<!DOCTYPE', '<HTML']

  /**
   * 全面验证 PDF 文件
   */
  validate(buf: ArrayBuffer): PdfValidationResult {
    const result: PdfValidationResult = new PdfValidationResult()
    const details: PdfDetails = this.inspect(buf)
    result.details = details
    return this.validateDetails(result)
  }

  /** Validate a PDF from small head/tail windows without loading it into heap. */
  validateFile(path: string): PdfValidationResult {
    const result: PdfValidationResult = new PdfValidationResult()
    const details: PdfDetails = new PdfDetails()
    result.details = details
    let file: fs.File | null = null
    try {
      details.size = fs.statSync(path).size
      if (details.size <= 0) return this.validateDetails(result)
      file = fs.openSync(path, fs.OpenMode.READ_ONLY)
      const headerLength: number = Math.min(200, details.size)
      const headerBuffer: ArrayBuffer = new ArrayBuffer(headerLength)
      const headerCount: number = fs.readSync(file.fd, headerBuffer)
      const headerBytes: Uint8Array = new Uint8Array(headerBuffer, 0, headerCount)
      details.headerPreview = PdfValidator.bytesToText(headerBytes)

      const tailLength: number = Math.min(4096, details.size)
      fs.lseek(file.fd, details.size - tailLength, fs.WhenceType.SEEK_SET)
      const tailBuffer: ArrayBuffer = new ArrayBuffer(tailLength)
      const tailCount: number = fs.readSync(file.fd, tailBuffer)
      const tailBytes: Uint8Array = new Uint8Array(tailBuffer, 0, tailCount)
      const tailText: string = PdfValidator.bytesToText(tailBytes)
      details.footerPreview = tailText.substring(Math.max(0, tailText.length - 200))
      this.hydrateDetails(details, headerBytes, tailText)
      return this.validateDetails(result)
    } catch (e) {
      result.valid = false
      result.error = ServiceMsg.format('pv_read_failed', [(e as Error).message])
      return result
    } finally {
      if (file !== null) {
        try {
          fs.closeSync(file.fd)
        } catch (_e) {
        }
      }
    }
  }

  private validateDetails(result: PdfValidationResult): PdfValidationResult {
    const details: PdfDetails = result.details

    // 1. 大小检查
    if (details.size < PdfValidator.MIN_PDF_SIZE) {
      result.valid = false
      result.error = ServiceMsg.format('pv_file_too_small', [String(details.size)])
      return result
    }

    // 2. HTML 检测（ScienceDirect 最常见问题）
    if (details.isHtml) {
      result.valid = false
      result.error = ServiceMsg.format('pv_is_html')
      return result
    }

    // 3. gzip 检测（未解压）
    if (details.isGzipped) {
      result.valid = false
      result.error = ServiceMsg.format('pv_is_gzip')
      return result
    }

    // 4. 魔数检查
    if (!details.headerPreview.startsWith(PdfValidator.PDF_MAGIC)) {
      result.valid = false
      result.error = ServiceMsg.format('pv_magic_mismatch', [details.headerPreview.substring(0, 20)])
      return result
    }

    // 5. EOF 尾部检查（截断检测）
    if (!details.hasEof) {
      result.valid = false
      result.error = ServiceMsg.format('pv_missing_eof')
      return result
    }

    // 6. xref 检查
    if (!details.hasXref) {
      result.valid = false
      result.error = ServiceMsg.format('pv_missing_xref')
      return result
    }

    result.valid = true
    return result
  }

  /**
   * 提取 PDF 详细信息
   */
  inspect(buf: ArrayBuffer): PdfDetails {
    const details: PdfDetails = new PdfDetails()
    const size: number = buf.byteLength
    details.size = size
    const bytes: Uint8Array = new Uint8Array(buf)

    // 头部预览（前 200 字节）
    const headerLen: number = Math.min(200, size)
    const headerBytes: Uint8Array = bytes.slice(0, headerLen)
    details.headerPreview = PdfValidator.bytesToText(headerBytes)

    // 尾部预览（后 200 字节）
    const footerLen: number = Math.min(200, size)
    const footerStart: number = Math.max(0, size - footerLen)
    const footerBytes: Uint8Array = bytes.slice(footerStart)
    details.footerPreview = PdfValidator.bytesToText(footerBytes)

    const tailLen: number = Math.min(2000, size)
    const tailStart: number = Math.max(0, size - tailLen)
    const tailBytes: Uint8Array = bytes.slice(tailStart)
    const tailText: string = PdfValidator.bytesToText(tailBytes)
    this.hydrateDetails(details, bytes, tailText)
    return details
  }

  private hydrateDetails(details: PdfDetails, headerBytes: Uint8Array, tailText: string): void {
    // PDF 版本
    const versionMatch: RegExpMatchArray | null = details.headerPreview.match(/%PDF-(\d+\.\d+)/)
    if (versionMatch !== null && versionMatch.length > 1) {
      details.version = versionMatch[1]
    }

    // HTML 检测
    const headerLower: string = details.headerPreview.toLowerCase()
    for (let i: number = 0; i < PdfValidator.HTML_MARKERS.length; i++) {
      if (headerLower.indexOf(PdfValidator.HTML_MARKERS[i].toLowerCase()) >= 0) {
        details.isHtml = true
        break
      }
    }

    // gzip 魔数：1f 8b
    if (headerBytes.length >= 2 && headerBytes[0] === 0x1f && headerBytes[1] === 0x8b) {
      details.isGzipped = true
    }

    // EOF 检查（在尾部 200 字节里找 %%EOF）
    if (details.footerPreview.indexOf(PdfValidator.PDF_EOF) >= 0) {
      details.hasEof = true
    }

    // xref 检查（只扫描尾部窗口）
    if (tailText.indexOf('startxref') >= 0 && tailText.indexOf('xref') >= 0) {
      details.hasXref = true
    }
  }

  /**
   * 快速检查（只查头部魔数，用于下载中断时快速判断）
   */
  quickCheck(buf: ArrayBuffer): boolean {
    if (buf.byteLength < 5) {
      return false
    }
    const bytes: Uint8Array = new Uint8Array(buf, 0, 5)
    const header: string = PdfValidator.bytesToText(bytes)
    return header === PdfValidator.PDF_MAGIC
  }

  /**
   * 尝试修复简单的 PDF 问题
   * - 截断的 PDF：补 %%EOF
   * - 这只对非常接近完整的 PDF 有效，严重截断无法修复
   */
  tryRepair(buf: ArrayBuffer): ArrayBuffer | null {
    const details: PdfDetails = this.inspect(buf)

    // 只处理魔数正确但缺尾部的 PDF
    if (!details.headerPreview.startsWith(PdfValidator.PDF_MAGIC)) {
      return null
    }

    if (details.hasEof && details.hasXref) {
      return buf // 不需要修复
    }

    // 补 %%EOF 尾部
    if (!details.hasEof) {
      hilog.warn(DOMAIN, TAG, 'tryRepair: appending %%EOF to truncated PDF')
      const eofBytes: Uint8Array = PdfValidator.strToUint8Array('\n%%EOF\n')
      const repaired: ArrayBuffer = new ArrayBuffer(buf.byteLength + eofBytes.byteLength)
      const view: Uint8Array = new Uint8Array(repaired)
      view.set(new Uint8Array(buf), 0)
      view.set(eofBytes, buf.byteLength)
      return repaired
    }

    return null
  }

  /**
   * 从 HTML 响应中提取真实 PDF URL
   *
   * ScienceDirect 在以下情况返回 HTML 而不是 PDF：
   * 1. Cloudflare 验证页面
   * 2. 需要确认的 interstitial 页面
   * 3. 登录页面
   * 4. "正在下载" 跳转页面
   *
   * 这些页面里可能包含真实 PDF 的 URL：
   *   <meta http-equiv="refresh" content="0;url=...">
   *   <a href="...pdf" ...>Download</a>
   *   window.location = "..."
   *   <iframe src="...pdf">
   */
  static extractRealPdfUrlFromHtml(buf: ArrayBuffer, baseUrl: string): string {
    try {
      const size: number = buf.byteLength
      const text: string = PdfValidator.bytesToText(new Uint8Array(buf, 0, Math.min(size, 50000)))

      // 1. meta refresh
      const metaMatch: RegExpMatchArray | null = text.match(new RegExp('<meta[^>]*http-equiv=["\']refresh["\'][^>]*content=["\'][^;]*;\\s*url=([^"\']+)["\']', 'i'))
      if (metaMatch !== null && metaMatch.length > 1) {
        return PdfValidator.resolveUrl(metaMatch[1].trim(), baseUrl)
      }

      // 2. <a href="...pdf">
      const aMatch: RegExpMatchArray | null = text.match(new RegExp('<a[^>]*href=["\']([^"\']+\\.pdf[^"\']*)["\']', 'i'))
      if (aMatch !== null && aMatch.length > 1) {
        return PdfValidator.resolveUrl(aMatch[1], baseUrl)
      }

      // 3. window.location = "..."
      const jsMatch: RegExpMatchArray | null = text.match(new RegExp('(?:window\\.)?location(?:\\.href)?\\s*=\\s*["\']([^"\']+)["\']', 'i'))
      if (jsMatch !== null && jsMatch.length > 1) {
        return PdfValidator.resolveUrl(jsMatch[1], baseUrl)
      }

      // 4. <iframe src="...">
      const iframeMatch: RegExpMatchArray | null = text.match(new RegExp('<iframe[^>]*src=["\']([^"\']+)["\']', 'i'))
      if (iframeMatch !== null && iframeMatch.length > 1) {
        return PdfValidator.resolveUrl(iframeMatch[1], baseUrl)
      }

      // 5. ScienceDirect 特有：JSON 中的 pdfUrl
      const jsonMatch: RegExpMatchArray | null = text.match(new RegExp('"(?:pdfUrl|pdf_url|downloadUrl)"\\s*:\\s*"([^"]+)"'))
      if (jsonMatch !== null && jsonMatch.length > 1) {
        return PdfValidator.resolveUrl(jsonMatch[1], baseUrl)
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, `extractRealPdfUrlFromHtml failed: ${(e as Error).message}`)
    }

    return ''
  }

  /**
   * 解析相对 URL
   */
  static resolveUrl(url: string, baseUrl: string): string {
    if (url.indexOf('http') === 0) {
      return url
    }
    // 提取 baseUrl 的 origin
    const protoEnd: number = baseUrl.indexOf('://')
    if (protoEnd < 0) {
      return url
    }
    const afterProto: string = baseUrl.substring(protoEnd + 3)
    const slashIdx: number = afterProto.indexOf('/')
    const origin: string = protoEnd >= 0 ? baseUrl.substring(0, protoEnd + 3) + (slashIdx >= 0 ? afterProto.substring(0, slashIdx) : afterProto) : baseUrl

    if (url.indexOf('/') === 0) {
      return origin + url
    }
    // 相对路径
    const lastSlash: number = baseUrl.lastIndexOf('/')
    const basePath: string = lastSlash >= 0 ? baseUrl.substring(0, lastSlash) : baseUrl
    return basePath + '/' + url
  }

  /**
   * Uint8Array → 文本
   */
  private static bytesToText(bytes: Uint8Array): string {
    try {
      const decoder: util.TextDecoder = util.TextDecoder.create('utf-8')
      return decoder.decodeToString(bytes)
    } catch (e) {
      // Fallback: char-by-char
      let result: string = ''
      for (let i: number = 0; i < bytes.length; i++) {
        result += String.fromCharCode(bytes[i])
      }
      return result
    }
  }

  /**
   * 字符串 → Uint8Array
   */
  private static strToUint8Array(str: string): Uint8Array {
    const encoder: util.TextEncoder = new util.TextEncoder()
    return encoder.encodeInto(str)
  }
}
