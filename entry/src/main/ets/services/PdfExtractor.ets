import { webview } from '@kit.ArkWeb'
import { common } from '@kit.AbilityKit'
import { PdfFetchBridge } from './PdfFetchBridge'
import { hilog } from '@kit.PerformanceAnalysisKit'

const DOMAIN: number = 0xA000
const TAG: string = 'PdfExtractor'

export class PdfExtractor {
  /**
   * Extract PDF via WebView fetch + WebMessagePort (postMessage) transfer.
   * WebMessagePort avoids injecting a non-standard proxy into publisher pages.
   * WebMessagePort uses standard window.addEventListener('message',...) + postMessage
   * which CF does not flag.
   *
   * The injected script stores the h5Port from the '__init_port__' message and uses
   * h5Port.postMessage(JSON.stringify({...})) to send chunk/result data back to ArkTS.
   */
  static extractPdfViaMessagePort(
    controller: webview.WebviewController,
    bridge: PdfFetchBridge,
    pdfUrl: string,
    context: common.UIAbilityContext,
    hexId: string = '',
    itemId: number = 0,
    h5PortReady: boolean = false
  ): Promise<string> {
    return new Promise<string>((resolve: (value: string) => void): void => {
      if (pdfUrl.length === 0) {
        hilog.warn(DOMAIN, TAG, 'extractPdfViaMessagePort: pdfUrl is empty')
        resolve('')
        return
      }

      if (!h5PortReady) {
        hilog.error(DOMAIN, TAG, 'extractPdfViaMessagePort: h5Port not ready, cannot extract PDF')
        resolve('')
        return
      }

      const sessionId: string = Date.now().toString()
      const useHexId: string = hexId.length > 0 ? hexId : ''
      bridge.startSession(sessionId, pdfUrl, useHexId, itemId)
      bridge.setContext(context)

      bridge.onTransferComplete = (relativePath: string, savedHexId: string): void => {
        hilog.info(DOMAIN, TAG, `extractPdfViaMessagePort: transfer complete, relativePath=${relativePath}, hexId=${savedHexId}`)
        resolve(relativePath)
      }

      bridge.onTransferError = (message: string): void => {
        hilog.error(DOMAIN, TAG, `extractPdfViaMessagePort: transfer error: ${message}`)
        resolve('')
      }

      // Inject script that uses h5Port.postMessage instead of window.PdfFetchBridge
      // The h5Port was set up by the '__init_port__' message in the H5 page
      const jsScript: string =
        '(async function() {' +
        '  var port = (typeof __citeoraH5Port !== "undefined") ? __citeoraH5Port : null;' +
        '  var safePost = function(payload) {' +
        '    if (port) { port.postMessage(JSON.stringify(payload)); return true; }' +
        '    return false;' +
        '  };' +
        '  try {' +
        '    var url = "' + PdfExtractor.escapeJsString(pdfUrl) + '";' +
        '    var sessionId = "' + sessionId + '";' +
        '    if (!port) {' +
        '      return;' +
        '    }' +
        '    var resp = await fetch(url, {credentials: "include", headers: {"Accept": "application/pdf,*/*", "Accept-Encoding": "identity"}});' +
        '    if (!resp.ok) {' +
        '      safePost({type:"result",sessionId:sessionId,status:"error",message:"HTTP " + resp.status});' +
        '      return;' +
        '    }' +
        '    var MAX_PDF_BYTES = 25165824;' +
        '    var contentLengthText = resp.headers.get("content-length") || "";' +
        '    var contentLength = contentLengthText ? parseInt(contentLengthText, 10) : 0;' +
        '    if (contentLength > MAX_PDF_BYTES) {' +
        '      if (resp.body) { try { await resp.body.cancel(); } catch (_) {} }' +
        '      safePost({type:"result",sessionId:sessionId,status:"error",message:"PDF exceeds the 24 MiB WebView import limit"});' +
        '      return;' +
        '    }' +
        '    if (!resp.body || typeof resp.body.getReader !== "function") {' +
        '      safePost({type:"result",sessionId:sessionId,status:"error",message:"Streaming response body is unavailable"});' +
        '      return;' +
        '    }' +
        '    var reader = resp.body.getReader();' +
        '    var BINARY_CHUNK_SIZE = 196608;' +
        '    var chunkIndex = 0;' +
        '    var receivedBytes = 0;' +
        '    while (true) {' +
        '      var readResult = await reader.read();' +
        '      if (readResult.done) { break; }' +
        '      var value = readResult.value;' +
        '      if (!value || value.length === 0) { continue; }' +
        '      receivedBytes += value.length;' +
        '      if (receivedBytes > MAX_PDF_BYTES) {' +
        '        try { await reader.cancel(); } catch (_) {}' +
        '        safePost({type:"result",sessionId:sessionId,status:"error",message:"PDF exceeds the 24 MiB WebView import limit"});' +
        '        return;' +
        '      }' +
        '      for (var start = 0; start < value.length; start += BINARY_CHUNK_SIZE) {' +
        '        var chunk = value.subarray(start, Math.min(start + BINARY_CHUNK_SIZE, value.length));' +
        '        var binary = "";' +
        '        for (var j = 0; j < chunk.length; j += 8192) {' +
        '          var slice = chunk.subarray(j, Math.min(j + 8192, chunk.length));' +
        '          binary += String.fromCharCode.apply(null, slice);' +
        '        }' +
        '        if (!safePost({type:"chunk",sessionId:sessionId,chunkIndex:String(chunkIndex),totalChunks:"0",data:btoa(binary)})) { return; }' +
        '        chunkIndex++;' +
        '      }' +
        '    }' +
        '    if (receivedBytes <= 0) {' +
        '      safePost({type:"result",sessionId:sessionId,status:"error",message:"Empty PDF response"});' +
        '      return;' +
        '    }' +
        '    safePost({type:"result",sessionId:sessionId,status:"ok",message:String(receivedBytes)});' +
        '  } catch(e) {' +
        '    safePost({type:"result",sessionId:sessionId,status:"error",message:(e && e.message) ? e.message : "unknown"});' +
        '  }' +
        '})()'

      hilog.info(DOMAIN, TAG, `extractPdfViaMessagePort: injecting script for url=${pdfUrl}, sessionId=${sessionId}`)

      try {
        controller.runJavaScript(jsScript, (err: Error, result: string): void => {
          if (err) {
            hilog.error(DOMAIN, TAG, `runJavaScript error: ${err.message}`)
            resolve('')
            return
          }
          hilog.info(DOMAIN, TAG, `extractPdfViaMessagePort: JS script started executing`)
        })
      } catch (e) {
        hilog.error(DOMAIN, TAG, `runJavaScript call failed: ${(e as Error).message}`)
        resolve('')
      }
    })
  }

  static base64ToUint8Array(base64: string): Uint8Array {
    const lookup: string = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/'
    const len: number = base64.length
    let byteLen: number = len * 3 / 4
    if (len >= 2 && base64.charAt(len - 1) === '=') {
      byteLen--
    }
    if (len >= 2 && base64.charAt(len - 2) === '=') {
      byteLen--
    }
    const bytes: Uint8Array = new Uint8Array(byteLen)
    let byteIdx: number = 0
    for (let i: number = 0; i < len; i += 4) {
      const c0: number = PdfExtractor.charIndex(lookup, base64.charAt(i))
      const c1: number = PdfExtractor.charIndex(lookup, base64.charAt(i + 1))
      const c2: number = i + 2 < len ? PdfExtractor.charIndex(lookup, base64.charAt(i + 2)) : 0
      const c3: number = i + 3 < len ? PdfExtractor.charIndex(lookup, base64.charAt(i + 3)) : 0
      if (byteIdx < byteLen) {
        bytes[byteIdx++] = (c0 << 2) | (c1 >> 4)
      }
      if (byteIdx < byteLen) {
        bytes[byteIdx++] = ((c1 & 0x0F) << 4) | (c2 >> 2)
      }
      if (byteIdx < byteLen) {
        bytes[byteIdx++] = ((c2 & 0x03) << 6) | c3
      }
    }
    return bytes
  }

  private static charIndex(lookup: string, ch: string): number {
    for (let i: number = 0; i < lookup.length; i++) {
      if (lookup.charAt(i) === ch) {
        return i
      }
    }
    return 0
  }

  private static escapeJsString(s: string): string {
    let result: string = ''
    for (let i: number = 0; i < s.length; i++) {
      const ch: string = s.charAt(i)
      if (ch === '\\') {
        result += '\\\\'
      } else if (ch === '"') {
        result += '\\"'
      } else if (ch === '\'') {
        result += "\\'"
      } else if (ch === '\n') {
        result += '\\n'
      } else if (ch === '\r') {
        result += '\\r'
      } else {
        result += ch
      }
    }
    return result
  }
}
