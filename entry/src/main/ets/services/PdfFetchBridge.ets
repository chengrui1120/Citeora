import { common } from '@kit.AbilityKit'
import { fileIo as fs } from '@kit.CoreFileKit'
import { PdfExtractor } from './PdfExtractor'
import { StorageService } from './StorageService'
import { PdfValidator, PdfValidationResult } from './PdfValidator'
import { hilog } from '@kit.PerformanceAnalysisKit'

const DOMAIN: number = 0xA000
const TAG: string = 'PdfFetchBridge'
const TIMEOUT_MS: number = 30000
const MAX_CHUNKS: number = 256
const MAX_PDF_BYTES: number = 24 * 1024 * 1024
const MAX_BASE64_CHUNK_LENGTH: number = 270 * 1024

export class PdfFetchBridge {
  sessionId: string = ''
  totalChunks: number = 0
  receivedChunks: number = 0
  receivedByteLength: number = 0
  status: string = 'idle' // idle, receiving, complete, error
  lastChunkTime: number = 0
  pdfUrl: string = ''
  hexId: string = ''
  targetItemId: number = 0

  onTransferComplete: ((relativePath: string, hexId: string) => void) | null = null
  onTransferError: ((message: string) => void) | null = null
  // Store the latest result for callers that observe transfer state through AppStorage.
  lastSavedFilePath: string = ''
  lastSavedHexId: string = ''
  lastErrorMessage: string = ''

  private timeoutTimerId: number = -1
  private context: common.UIAbilityContext | null = null
  private transferFile: fs.File | null = null
  private transferTempPath: string = ''

  sendPdfChunk(sessionId: string, chunkIndex: number, totalChunks: number, data: string): void {
    // Validate session
    if (this.sessionId.length > 0 && sessionId !== this.sessionId) {
      hilog.warn(DOMAIN, TAG, `sendPdfChunk: sessionId mismatch, expected=${this.sessionId}, got=${sessionId}`)
      return
    }

    if (this.status === 'idle' || this.status === 'receiving') {
      if (totalChunks < 0 || totalChunks > MAX_CHUNKS ||
        data.length <= 0 || data.length > MAX_BASE64_CHUNK_LENGTH) {
        this.failTransfer('PDF 数据分块参数无效')
        return
      }
      if (this.totalChunks === 0 && totalChunks > 0) {
        this.totalChunks = totalChunks
      } else if (totalChunks > 0 && totalChunks !== this.totalChunks) {
        this.failTransfer('PDF 数据分块总数不一致')
        return
      }
      this.status = 'receiving'
      this.lastChunkTime = Date.now()

      if (chunkIndex === this.receivedChunks && chunkIndex < MAX_CHUNKS) {
        const decoded: Uint8Array = PdfExtractor.base64ToUint8Array(data)
        if (decoded.length <= 0) {
          this.failTransfer('PDF 数据分块无法解码')
          return
        }
        const nextLength: number = this.receivedByteLength + decoded.length
        if (nextLength > MAX_PDF_BYTES) {
          this.failTransfer('PDF 文件超过 WebView 导入上限')
          return
        }
        if (!this.ensureTransferFile()) {
          this.failTransfer('无法创建 PDF 临时文件')
          return
        }
        try {
          fs.writeSync((this.transferFile as fs.File).fd, decoded.buffer as ArrayBuffer)
          this.receivedChunks++
          this.receivedByteLength = nextLength
        } catch (e) {
          this.failTransfer(`PDF 分块写入失败: ${(e as Error).message}`)
          return
        }
        hilog.info(DOMAIN, TAG, `sendPdfChunk: received chunk ${chunkIndex}/${totalChunks}, dataLen=${data.length}`)
      } else {
        this.failTransfer(`PDF 分块顺序无效: expected=${this.receivedChunks}, actual=${chunkIndex}`)
        return
      }

      // Start or reset timeout detection
      this.resetTimeoutChecker()
    }
  }

  notifyFetchResult(sessionId: string, status: string, message: string): void {
    if (this.status === 'complete' || this.status === 'error') return
    hilog.info(DOMAIN, TAG, `notifyFetchResult: sessionId=${sessionId}, status=${status}, message=${message}`)

    if (this.sessionId.length > 0 && sessionId !== this.sessionId) {
      hilog.warn(DOMAIN, TAG, `notifyFetchResult ignored stale session ${sessionId}`)
      return
    }

    // Clear timeout timer
    if (this.timeoutTimerId !== -1) {
      clearInterval(this.timeoutTimerId)
      this.timeoutTimerId = -1
    }

    if (status === 'ok') {
      // Validate received chunks
      if (this.receivedChunks <= 0 ||
        (this.totalChunks > 0 && this.receivedChunks !== this.totalChunks)) {
        const errMsg: string = `Chunk count mismatch: received=${this.receivedChunks}, expected=${this.totalChunks}`
        hilog.error(DOMAIN, TAG, errMsg)
        this.status = 'error'
        this.lastErrorMessage = errMsg
        AppStorage.setOrCreate<string>('pdfFetchResult', 'error')
        if (this.onTransferError !== null) {
          this.onTransferError(errMsg)
        }
        this.releaseTransferBuffer()
        return
      }
      this.status = 'complete'
      this.savePdf()
    } else {
      // status is 'error' or 'not_pdf'
      this.status = 'error'
      this.lastErrorMessage = message.length > 0 ? message : `PDF fetch failed: ${status}`
      AppStorage.setOrCreate<string>('pdfFetchResult', 'error')
      if (this.onTransferError !== null) {
        this.onTransferError(this.lastErrorMessage)
      }
      this.releaseTransferBuffer()
    }
  }

  reset(): void {
    // Clear timeout timer
    if (this.timeoutTimerId !== -1) {
      clearInterval(this.timeoutTimerId)
      this.timeoutTimerId = -1
    }
    this.releaseTransferBuffer()
    this.sessionId = ''
    this.totalChunks = 0
    this.receivedChunks = 0
    this.receivedByteLength = 0
    this.status = 'idle'
    this.lastChunkTime = 0
    this.pdfUrl = ''
    this.hexId = ''
    this.targetItemId = 0
  }

  setContext(context: common.UIAbilityContext): void {
    this.context = context
  }

  startSession(sessionId: string, pdfUrl: string, hexId: string = '', itemId: number = 0): void {
    this.reset()
    this.sessionId = sessionId
    this.pdfUrl = pdfUrl
    this.hexId = hexId
    this.targetItemId = itemId
    this.status = 'idle'
    this.lastChunkTime = Date.now()
    this.resetTimeoutChecker()
    hilog.info(DOMAIN, TAG, `startSession: sessionId=${sessionId}, pdfUrl=${pdfUrl}, hexId=${hexId}`)
  }

  private resetTimeoutChecker(): void {
    if (this.timeoutTimerId !== -1) {
      clearInterval(this.timeoutTimerId)
    }
    this.timeoutTimerId = setInterval(() => {
      const elapsed: number = Date.now() - this.lastChunkTime
      if (elapsed > TIMEOUT_MS && (this.status === 'idle' || this.status === 'receiving')) {
        hilog.error(DOMAIN, TAG, `Timeout: no chunk received for ${elapsed}ms`)
        this.failTransfer('PDF 下载超时，30秒内未收到数据')
        if (this.timeoutTimerId !== -1) {
          clearInterval(this.timeoutTimerId)
          this.timeoutTimerId = -1
        }
      }
    }, 5000)
  }

  private async savePdf(): Promise<void> {
    if (this.context === null) {
      hilog.error(DOMAIN, TAG, 'savePdf: context is null')
      this.failTransfer('Internal error: no context')
      return
    }

    if (this.receivedByteLength <= 0 || this.receivedByteLength > MAX_PDF_BYTES) {
      this.failTransfer('PDF 文件为空或超过可导入大小')
      return
    }

    this.closeTransferFile()
    if (this.transferTempPath.length === 0) {
      this.failTransfer('PDF 临时文件不存在')
      return
    }
    hilog.info(DOMAIN, TAG, `savePdf: received ${this.receivedByteLength} bytes`)

    // Validate from bounded head/tail windows; never duplicate the whole PDF
    // on the ArkTS heap.
    const validator: PdfValidator = new PdfValidator()
    const validation: PdfValidationResult = validator.validateFile(this.transferTempPath)
    if (!validation.valid) {
      hilog.warn(DOMAIN, TAG, `savePdf: validation failed: ${validation.error}`)
      hilog.warn(DOMAIN, TAG, `  size=${validation.details.size}, isHtml=${validation.details.isHtml}, ` +
        `hasEof=${validation.details.hasEof}, hasXref=${validation.details.hasXref}`)

      this.failTransfer(`PDF 验证失败: ${validation.error}`)
      return
    }

    // A valid attachment ID must match the Storage/HEXID directory used by
    // the database row created after this transfer completes.
    const useHexId: string = new RegExp('^[0-9a-fA-F]{8}$').test(this.hexId) ?
      this.hexId : await StorageService.generateHexId()
    this.hexId = useHexId

    const importDir: string = StorageService.ensureHexDirForImport(useHexId, this.context)
    const directPath: string = importDir.length > 0 ? importDir + '/original.pdf' : ''
    const publishTempPath: string = importDir.length > 0 ?
      importDir + '/.original.' + this.sessionId + '.part' : ''
    let publishedByThisTransfer: boolean = false

    try {
      if (directPath.length === 0 || publishTempPath.length === 0) {
        throw new Error('Unable to create configured PDF storage directory')
      }
      if (fs.accessSync(directPath) || fs.accessSync(publishTempPath)) {
        throw new Error('Attachment target already exists')
      }
      fs.moveFileSync(this.transferTempPath, publishTempPath)
      this.transferTempPath = publishTempPath
      fs.moveFileSync(publishTempPath, directPath)
      this.transferTempPath = ''
      publishedByThisTransfer = true
      const publishedValidation: PdfValidationResult = validator.validateFile(directPath)
      if (!publishedValidation.valid) {
        throw new Error(`Published PDF validation failed: ${publishedValidation.error}`)
      }
      const savedAttachment = await StorageService.saveFileToHexStorage(
        useHexId, directPath, 'original.pdf', this.targetItemId, this.context
      )
      if (savedAttachment === null) {
        throw new Error('Unable to save PDF to configured storage')
      }
      const relativePath: string = savedAttachment.relativePath
      hilog.info(DOMAIN, TAG, `savePdf: saved ${this.receivedByteLength} bytes to ${relativePath}`)
      this.lastSavedFilePath = relativePath
      this.lastSavedHexId = useHexId
      // Signal completion via AppStorage for WebView and dialog observers.
      // Format: complete:relativePath:hexId
      AppStorage.setOrCreate<string>('pdfFetchResult', 'complete:' + relativePath + ':' + useHexId)
      if (this.onTransferComplete !== null) {
        this.onTransferComplete(relativePath, useHexId)
      }
    } catch (e) {
      hilog.error(DOMAIN, TAG, `savePdf failed: ${(e as Error).message}`)
      if (publishedByThisTransfer) {
        try {
          if (directPath.length > 0 && fs.accessSync(directPath)) fs.unlinkSync(directPath)
        } catch (_cleanupError) {
        }
      }
      this.status = 'error'
      this.lastErrorMessage = 'PDF 文件保存失败'
      AppStorage.setOrCreate<string>('pdfFetchResult', 'error')
      if (this.onTransferError !== null) {
        this.onTransferError('PDF 文件保存失败')
      }
    } finally {
      this.releaseTransferBuffer()
    }
  }

  private failTransfer(message: string): void {
    if (this.timeoutTimerId !== -1) {
      clearInterval(this.timeoutTimerId)
      this.timeoutTimerId = -1
    }
    this.status = 'error'
    this.lastErrorMessage = message
    AppStorage.setOrCreate<string>('pdfFetchResult', 'error')
    if (this.onTransferError !== null) {
      this.onTransferError(message)
    }
    this.releaseTransferBuffer()
  }

  private releaseTransferBuffer(): void {
    this.closeTransferFile()
    if (this.transferTempPath.length > 0) {
      try {
        if (fs.accessSync(this.transferTempPath)) fs.unlinkSync(this.transferTempPath)
      } catch (e) {
        hilog.warn(DOMAIN, TAG, `Could not remove PDF transfer file: ${(e as Error).message}`)
      }
      this.transferTempPath = ''
    }
    this.totalChunks = 0
    this.receivedChunks = 0
    this.receivedByteLength = 0
  }

  private ensureTransferFile(): boolean {
    if (this.transferFile !== null) return true
    if (this.context === null || this.sessionId.length === 0) return false
    try {
      const transferDir: string = StorageService.getTransientImportDirectory(this.context)
      if (transferDir.length === 0) return false
      this.transferTempPath = transferDir + '/webview-' + this.sessionId + '.pdf.part'
      this.transferFile = fs.openSync(
        this.transferTempPath, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC)
      return true
    } catch (e) {
      hilog.error(DOMAIN, TAG, `Could not open PDF transfer file: ${(e as Error).message}`)
      this.transferFile = null
      this.transferTempPath = ''
      return false
    }
  }

  private closeTransferFile(): void {
    if (this.transferFile === null) return
    try {
      fs.closeSync(this.transferFile.fd)
    } catch (e) {
      hilog.warn(DOMAIN, TAG, `Could not close PDF transfer file: ${(e as Error).message}`)
    }
    this.transferFile = null
  }
}
