import { TranslateServiceDef, TranslateTask, TranslateExecContext, TranslateHttpResponse } from './TranslateTypes'
import { md5Hex, hmacSha1Base64, hmacSha256Base64, sha256Base64, utf8Base64Encode, aesEcbEncryptBase64, aesEcbDecryptBase64, randomTranslateString } from './TranslateCrypto'
import { PreferencesUtil } from '../../utils/PreferencesUtil'

/**
 * HMAC/AES signed translation services ported from zotero-pdf-translate
 * 2.5.0-beta.2 (tencent/aliyun/xftrans/cnki/iciba).
 *
 * All crypto goes through TranslateCrypto — services never touch
 * cryptoFramework directly.
 */

function sleep(ms: number): Promise<void> {
  return new Promise<void>((resolve: (value: void) => void) => {
    setTimeout((): void => {
      resolve()
    }, ms)
  })
}

async function withRetry<T>(fn: () => Promise<T>, retries: number, baseDelayMs: number): Promise<T> {
  let lastError: Error | null = null
  for (let attempt: number = 0; attempt <= retries; attempt++) {
    try {
      return await fn()
    } catch (e) {
      lastError = e as Error
      if (attempt === retries) {
        throw lastError
      }
      await sleep(baseDelayMs * (attempt + 1))
    }
  }
  throw lastError ?? new Error('retry failed')
}

// ---------------------------------------------------------------------------
// tencent (parameter sorting + HMAC-SHA1 signature + RFC5987 encoding)
// ---------------------------------------------------------------------------

interface TencentError {
  Code: string
  Message: string
}

interface TencentResponseData {
  Error?: TencentError
  TargetText?: string
}

interface TencentResponse {
  Response: TencentResponseData
}

function tencentRfc5987(str: string): string {
  return encodeURIComponent(str)
    .replace(/['()*]/g, (c: string): string => {
      return `%${c.charCodeAt(0).toString(16).toUpperCase()}`
    })
    .replace(/%20/g, '+')
}

function parseCommaList(input: string): Array<string> {
  return input
    .split(',')
    .map((id: string): string => {
      return id.trim()
    })
    .filter((id: string): boolean => {
      return id.length > 0
    })
}

async function tencentTranslate(task: TranslateTask, ctx: TranslateExecContext): Promise<void> {
  const secret: string = ctx.getSecret('tencent')
  const parts: Array<string> = secret.split('#')
  const secretId: string = parts[0]
  const secretKey: string = parts[1]
  let region: string = PreferencesUtil.getTencentRegion()
  let projectId: string = PreferencesUtil.getTencentProjectId()
  if (parts.length >= 3 && parts[2].length > 0) {
    region = parts[2]
  }
  if (parts.length >= 4 && parts[3].length > 0) {
    projectId = parts[3]
  }
  const termRepoList: Array<string> = parseCommaList(PreferencesUtil.getTencentTermRepoIdList())
  const sentRepoList: Array<string> = parseCommaList(PreferencesUtil.getTencentSentRepoIdList())

  // Build parameter map for proper sorting (SourceText uses the "#$#" placeholder).
  const params: Record<string, string> = {
    'Action': 'TextTranslate',
    'Language': 'zh-CN',
    'Nonce': '9744',
    'ProjectId': projectId,
    'Region': region,
    'SecretId': secretId,
    'Source': task.langfrom.split('-')[0],
    'SourceText': '#$#',
    'Target': task.langto.split('-')[0],
    'Timestamp': new Date().getTime().toString().substring(0, 10),
    'Version': '2018-03-21'
  }
  for (let i: number = 0; i < termRepoList.length; i++) {
    params[`TermRepoIDList.${i}`] = termRepoList[i]
  }
  for (let i: number = 0; i < sentRepoList.length; i++) {
    params[`SentRepoIDList.${i}`] = sentRepoList[i]
  }

  // Sort and build query string (required for Tencent Cloud signature).
  const keys: Array<string> = Object.keys(params).sort()
  const parts2: Array<string> = []
  for (const key of keys) {
    parts2.push(`${key}=${params[key]}`)
  }
  const rawStr: string = parts2.join('&')

  const sha1Str: string = tencentRfc5987(await hmacSha1Base64(
    `POSTtmt.tencentcloudapi.com/?${rawStr.replace('#$#', task.raw)}`,
    secretKey
  ))

  const resp = await ctx.http({
    url: 'https://tmt.tencentcloudapi.com',
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    // Spaces are encoded to '+'.
    body: `${rawStr.replace('#$#', tencentRfc5987(task.raw))}&Signature=${sha1Str}`
  })
  if (resp.status !== 200) {
    throw new Error(`Request error: ${resp.status}`)
  }
  const res: TencentResponse = JSON.parse(resp.body) as TencentResponse
  if (res.Response.Error !== undefined && res.Response.Error !== null) {
    throw new Error(`Service error: ${res.Response.Error.Code}:${res.Response.Error.Message}`)
  }
  task.result = res.Response.TargetText ?? ''
}

// ---------------------------------------------------------------------------
// aliyun (RPC signature: POST&%2F&encodeURIComponent(body), HMAC-SHA1 key+"&")
// ---------------------------------------------------------------------------

interface AliyunData {
  Translated: string
}

interface AliyunResponse {
  Code: string
  Message?: string
  Data?: AliyunData
}

function aliyunRfc3986(str: string): string {
  return encodeURIComponent(str).replace(
    /[!'()*]/g,
    (c: string): string => {
      return `%${c.charCodeAt(0).toString(16).toUpperCase()}`
    }
  )
}

function aliyunLanguageCode(str: string): string {
  const lower: string = str.toLowerCase()
  if (lower === 'zh-tw' || lower === 'zh-hk' || lower === 'zh-mo') {
    return 'zh-tw'
  }
  return lower.split('-')[0]
}

async function aliyunTranslate(task: TranslateTask, ctx: TranslateExecContext): Promise<void> {
  const secret: string = ctx.getSecret('aliyun')
  const parts: Array<string> = secret.split('#')
  const accessKeyId: string = parts[0]
  const accessKeySecret: string = parts[1]
  const endpoint: string = (parts.length > 2 && parts[2].length > 0)
    ? parts[2]
    : 'https://mt.aliyuncs.com/'
  const action: string = PreferencesUtil.getAliyunAction() || 'TranslateGeneral'
  const scene: string = PreferencesUtil.getAliyunScene() || 'general'

  const encodedBody: string = `AccessKeyId=${accessKeyId}&Action=${action}&Format=JSON` +
    `&FormatType=text&Scene=${scene}&SignatureMethod=HMAC-SHA1` +
    `&SignatureNonce=${encodeURIComponent(randomTranslateString(12))}` +
    `&SignatureVersion=1.0&SourceLanguage=auto&SourceText=${aliyunRfc3986(task.raw)}` +
    `&TargetLanguage=${aliyunLanguageCode(task.langto)}` +
    `&Timestamp=${encodeURIComponent(new Date().toISOString())}&Version=2018-10-12`

  const stringToSign: string = `POST&%2F&${encodeURIComponent(encodedBody)}`
  const signature: string = await hmacSha1Base64(stringToSign, `${accessKeySecret}&`)

  const resp = await ctx.http({
    url: endpoint,
    method: 'POST',
    headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
    body: `${encodedBody}&Signature=${encodeURIComponent(signature)}`
  })
  if (resp.status !== 200) {
    throw new Error(`Request error: ${resp.status}`)
  }
  const res: AliyunResponse = JSON.parse(resp.body) as AliyunResponse
  if (res.Code !== '200') {
    throw new Error(`Service error: ${res.Code}:${res.Message ?? ''}`)
  }
  if (res.Data === undefined || res.Data === null) {
    throw new Error(`Service error: ${resp.body.substring(0, 96)}`)
  }
  task.result = res.Data.Translated
}

// ---------------------------------------------------------------------------
// xftrans (Digest SHA-256 + HMAC-SHA256 Authorization, itrans/ntrans engines)
// ---------------------------------------------------------------------------

interface XftransTransResult {
  dst: string
}

interface XftransResult {
  trans_result: XftransTransResult
}

interface XftransData {
  result: XftransResult
}

interface XftransResponse {
  data: XftransData
}

class XftransCommon {
  app_id: string = ''
}

class XftransBusiness {
  from: string = ''
  to: string = ''
}

class XftransPayload {
  text: string = ''
}

class XftransRequestBody {
  common: XftransCommon = new XftransCommon()
  business: XftransBusiness = new XftransBusiness()
  data: XftransPayload = new XftransPayload()
}

function xftransMapLang(lang: string, useNiutrans: boolean): string {
  if (useNiutrans) {
    if (lang === 'zh-CN' || lang === 'zh-SG' || lang === 'zh') {
      return 'cn'
    }
    if (lang === 'zh-HK' || lang === 'zh-MO' || lang === 'zh-TW') {
      return 'cht'
    }
    return lang.split('-')[0]
  }
  // itrans maps every zh variant to "cn".
  if (/^zh([-_]\w+)?$/.test(lang)) {
    return 'cn'
  }
  return lang.split('-')[0]
}

async function xftransTranslate(task: TranslateTask, ctx: TranslateExecContext): Promise<void> {
  const secret: string = ctx.getSecret('xftrans')
  const parts: Array<string> = secret.split('#')
  const appid: string = parts[0]
  const apiSecret: string = parts[1]
  const apiKey: string = parts[2]
  const useNiutrans: boolean = PreferencesUtil.getXftransEngine() === 'niutrans'
  const host: string = useNiutrans ? 'ntrans.xfyun.cn' : 'itrans.xfyun.cn'
  const uri: string = useNiutrans ? '/v2/ots' : '/v2/its'
  const hostUrl: string = useNiutrans ? 'https://ntrans.xfyun.cn/v2/ots' : 'https://itrans.xfyun.cn/v2/its'

  const body: XftransRequestBody = new XftransRequestBody()
  body.common.app_id = appid
  body.business.from = xftransMapLang(task.langfrom, useNiutrans)
  body.business.to = xftransMapLang(task.langto, useNiutrans)
  body.data.text = utf8Base64Encode(task.raw)
  const postBody: string = JSON.stringify(body)

  const date: string = new Date().toUTCString()
  const digest: string = `SHA-256=${await sha256Base64(postBody)}`
  const signatureOrigin: string = `host: ${host}\ndate: ${date}\nPOST ${uri} HTTP/1.1\ndigest: ${digest}`
  const signature: string = await hmacSha256Base64(signatureOrigin, apiSecret)
  const authorization: string = `api_key="${apiKey}", algorithm="hmac-sha256", ` +
    `headers="host date request-line digest", signature="${signature}"`

  const resp = await ctx.http({
    url: hostUrl,
    method: 'POST',
    headers: {
      'Content-Type': 'application/json',
      'Accept': 'application/json,version=1.0',
      'Host': host,
      'Date': date,
      'Digest': digest,
      'Authorization': authorization
    },
    body: postBody
  })
  if (resp.status !== 200) {
    throw new Error(`Request error: ${resp.status}`)
  }
  const res: XftransResponse = JSON.parse(resp.body) as XftransResponse
  task.result = res.data.result.trans_result.dst
}

// ---------------------------------------------------------------------------
// cnki (AES-ECB words + 300s token cache + 800-char split + 2 retries)
// ---------------------------------------------------------------------------

interface CnkiData {
  isInputVerificationCode?: boolean
  mResult?: string
}

interface CnkiResponse {
  data?: CnkiData
}

interface CnkiTokenResponse {
  code: number
  data: string
}

class CnkiRequestBody {
  words: string = ''
  translateType: string | null = null
}

async function cnkiGetToken(ctx: TranslateExecContext): Promise<string> {
  let token: string = ''
  let doRefresh: boolean = true
  try {
    const raw: string = PreferencesUtil.getCnkiToken()
    if (raw.length > 0) {
      const obj: Record<string, Object> = JSON.parse(raw) as Record<string, Object>
      const cached: Object = obj['token']
      const t: Object = obj['t']
      if (typeof cached === 'string' && typeof t === 'number' &&
        new Date().getTime() - (t as number) < 300 * 1000) {
        token = cached as string
        doRefresh = false
      }
    }
  } catch (_e) {
    // Fall through to refresh.
  }
  if (doRefresh) {
    const resp: TranslateHttpResponse = await withRetry<TranslateHttpResponse>(
      async (): Promise<TranslateHttpResponse> => {
        return await ctx.http({
          url: 'https://dict.cnki.net/fyzs-front-api/getToken',
          method: 'GET'
        })
      }, 2, 300)
    const res: CnkiTokenResponse = JSON.parse(resp.body) as CnkiTokenResponse
    if (res.code === 200) {
      token = res.data
      const payload: Record<string, Object> = { 't': new Date().getTime(), 'token': token }
      PreferencesUtil.setCnkiToken(JSON.stringify(payload))
    }
  }
  return token
}

async function cnkiGetWord(text: string): Promise<string> {
  const encrypted: string = await aesEcbEncryptBase64(text, '4e87183cfd3a45fe')
  return encrypted.replace(/\//g, '_').replace(/\+/g, '-')
}

async function cnkiProcessChunk(text: string, ctx: TranslateExecContext): Promise<string> {
  const token: string = await cnkiGetToken(ctx)
  const body: CnkiRequestBody = new CnkiRequestBody()
  body.words = await cnkiGetWord(text)
  const resp: TranslateHttpResponse = await withRetry<TranslateHttpResponse>(
    async (): Promise<TranslateHttpResponse> => {
      return await ctx.http({
        url: 'https://dict.cnki.net/fyzs-front-api/translate/literaltranslation',
        method: 'POST',
        headers: {
          'Content-Type': 'application/json;charset=UTF-8',
          'Token': token
        },
        body: JSON.stringify(body)
      })
    }, 2, 500)
  const res: CnkiResponse = JSON.parse(resp.body) as CnkiResponse
  if (res.data !== undefined && res.data !== null &&
    res.data.isInputVerificationCode === true) {
    throw new Error('Your access is temporarily banned by the CNKI service. ' +
      'Go to https://dict.cnki.net/, translate manually and pass human verification.')
  }
  let tgt: string = res.data?.mResult ?? ''
  return tgt.replace(new RegExp(PreferencesUtil.getCnkiRegex(), 'g'), '')
}

async function cnkiTranslate(task: TranslateTask, ctx: TranslateExecContext): Promise<void> {
  const useSplit: boolean = PreferencesUtil.getCnkiUseSplit()
  const splitSecond: number = PreferencesUtil.getCnkiSplitSecond()
  if (useSplit) {
    const sentences: Array<string> = task.raw
      .split(/[.?!]/)
      .map((s: string): string => {
        return s.trim()
      })
      .filter((s: string): boolean => {
        return s.length > 0
      })
    const chunks: Array<string> = []
    let currentChunk: string = ''
    for (const sentence of sentences) {
      const sentenceWithPeriod: string = sentence + '. '
      if (currentChunk.length + sentenceWithPeriod.length > 800) {
        chunks.push(currentChunk)
        currentChunk = sentenceWithPeriod
      } else {
        currentChunk += sentenceWithPeriod
      }
    }
    if (currentChunk.length > 0) {
      chunks.push(currentChunk)
    }
    let translatedText: string = ''
    for (let i: number = 0; i < chunks.length; i++) {
      translatedText += (await cnkiProcessChunk(chunks[i], ctx)) + ' '
      task.result = translatedText.trim()
      ctx.onPartial(task.result)
      if (i < chunks.length - 1) {
        await sleep(splitSecond * 1000)
      }
    }
  } else {
    let raw: string = task.raw
    if (raw.length > 800) {
      raw = raw.substring(0, 800)
    }
    task.result = await cnkiProcessChunk(raw, ctx)
  }
}

// ---------------------------------------------------------------------------
// iciba (MD5 seed + differential-decoded AES key + encrypted sign/response,
//        3000-char chunks + 3 retries)
// ---------------------------------------------------------------------------

interface IcibaResponse {
  status?: number
  content?: string
  message?: string
  error?: string
}

interface IcibaOut {
  out?: string
}

const ICIBA_LI: string = '6dVjYLFyzfkFkk'
const ICIBA_AUTH_USER: string = 'key_web_new_fanyi'
const ICIBA_CLIENT: string = '6'
const ICIBA_CHUNK_SIZE: number = 3000

function icibaDecodeKey(value: string): string {
  const decoded: string = decodeURIComponent(value)
  if (decoded.length === 0) {
    return ''
  }
  const result: Array<string> = [String.fromCharCode(decoded.charCodeAt(0) - decoded.length)]
  for (let i: number = 1; i < decoded.length; i++) {
    result.push(String.fromCharCode(decoded.charCodeAt(i) - result[i - 1].charCodeAt(0)))
  }
  return result.join('')
}

async function icibaEncryptSign(value: string): Promise<string> {
  const key: string = icibaDecodeKey(
    '%5C%C2%80%C2%9A%C2%A8%C2%B6%C2%B8y%C2%9B%C2%B2%C2%8F%7C%7F%C2%97%C3%88%C2%A9d'
  )
  return await aesEcbEncryptBase64(value, key)
}

function icibaLanguageCode(lang: string): string {
  if (lang.length === 0 || lang === 'auto') {
    return 'auto'
  }
  return lang.toLowerCase().split('-')[0]
}

async function icibaTranslateChunk(text: string, langFrom: string, langTo: string,
  ctx: TranslateExecContext): Promise<string> {
  const signSeed: string = (await md5Hex(
    `${ICIBA_CLIENT}${ICIBA_AUTH_USER}${ICIBA_LI}${text}`
  )).substring(0, 16)
  const sign: string = await icibaEncryptSign(signSeed)
  const body: string = `from=${encodeURIComponent(langFrom)}&to=${encodeURIComponent(langTo)}` +
    `&q=${encodeURIComponent(text)}`
  const resp: TranslateHttpResponse = await withRetry<TranslateHttpResponse>(
    async (): Promise<TranslateHttpResponse> => {
      return await ctx.http({
        url: `https://ifanyi.iciba.com/index.php?c=trans&m=fy&client=${ICIBA_CLIENT}` +
          `&auth_user=${ICIBA_AUTH_USER}&sign=${encodeURIComponent(sign)}`,
        method: 'POST',
        headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
        body: body
      })
    }, 3, 500)
  const res: IcibaResponse = JSON.parse(resp.body) as IcibaResponse
  if (res.status !== 1) {
    throw new Error(`Service error: ${res.message ?? res.error ?? resp.body.substring(0, 96)}`)
  }
  if (typeof res.content !== 'string') {
    throw new Error(`Unexpected response: ${resp.body.substring(0, 96)}`)
  }
  const decrypted: string = await aesEcbDecryptBase64(res.content, 'aahc3TfyfCEmER33')
  const out: IcibaOut = JSON.parse(decrypted) as IcibaOut
  if (out.out === undefined || out.out === null) {
    throw new Error(`Unexpected response content: ${decrypted.substring(0, 96)}`)
  }
  return out.out
}

async function icibaTranslate(task: TranslateTask, ctx: TranslateExecContext): Promise<void> {
  const query: string = task.raw.trim()
  const from: string = icibaLanguageCode(task.langfrom)
  const to: string = icibaLanguageCode(task.langto)
  if (query.length === 0) {
    task.result = ''
    return
  }
  if (query.length <= ICIBA_CHUNK_SIZE) {
    task.result = await icibaTranslateChunk(query, from, to, ctx)
    return
  }
  let translated: string = ''
  for (let i: number = 0; i < query.length; i += ICIBA_CHUNK_SIZE) {
    translated += await icibaTranslateChunk(query.substring(i, i + ICIBA_CHUNK_SIZE), from, to, ctx)
    task.result = translated
    ctx.onPartial(task.result)
  }
}

// ---------------------------------------------------------------------------
// Service definitions
// ---------------------------------------------------------------------------

const TENCENT_DEF: TranslateServiceDef = {
  id: 'tencent',
  nameKey: 'translate_service_tencent',
  requiresSecret: true,
  secretPlaceholderKey: 'translate_secret_ph_tencent',
  secretFormatHint: 'secretId#secretKey[#region][#projectId]',
  category: 'signed',
  translate: tencentTranslate
}

const ALIYUN_DEF: TranslateServiceDef = {
  id: 'aliyun',
  nameKey: 'translate_service_aliyun',
  requiresSecret: true,
  secretPlaceholderKey: 'translate_secret_ph_aliyun',
  secretFormatHint: 'accessKeyId#accessKeySecret[#endpoint]',
  category: 'signed',
  translate: aliyunTranslate
}

const XFTRANS_DEF: TranslateServiceDef = {
  id: 'xftrans',
  nameKey: 'translate_service_xftrans',
  requiresSecret: true,
  secretPlaceholderKey: 'translate_secret_ph_xftrans',
  secretFormatHint: 'AppID#ApiSecret#ApiKey',
  category: 'signed',
  translate: xftransTranslate
}

const CNKI_DEF: TranslateServiceDef = {
  id: 'cnki',
  nameKey: 'translate_service_cnki',
  requiresSecret: false,
  secretPlaceholderKey: '',
  secretFormatHint: '',
  category: 'signed',
  translate: cnkiTranslate
}

const ICIBA_DEF: TranslateServiceDef = {
  id: 'iciba',
  nameKey: 'translate_service_iciba',
  requiresSecret: false,
  secretPlaceholderKey: '',
  secretFormatHint: '',
  category: 'signed',
  translate: icibaTranslate
}

/** All HMAC/AES-signed services. */
export const SIGNED_TRANSLATE_SERVICES: Array<TranslateServiceDef> = [
  TENCENT_DEF,
  ALIYUN_DEF,
  XFTRANS_DEF,
  CNKI_DEF,
  ICIBA_DEF
]
