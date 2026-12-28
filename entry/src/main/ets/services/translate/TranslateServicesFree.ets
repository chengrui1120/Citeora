import { TranslateServiceDef, TranslateTask, TranslateExecContext } from './TranslateTypes'
import { PreferencesUtil } from '../../utils/PreferencesUtil'

/**
 * Free translation services ported 1:1 from zotero-pdf-translate 2.5.0-beta.2
 * (google/googleapi/bing/mymemory/youdao/haici/huoshanweb/tencenttransmart/
 *  deeplx/deeplcustom/libretranslate/mtranserver).
 */

function sleep(ms: number): Promise<void> {
  return new Promise<void>((resolve: (value: void) => void) => {
    setTimeout((): void => {
      resolve()
    }, ms)
  })
}

// ---------------------------------------------------------------------------
// google / googleapi
// ---------------------------------------------------------------------------

function googleRL(a: number, b: string): number {
  const t: string = 'a'
  const plus: string = '+'
  let d: number = 0
  for (let c: number = 0; c < b.length - 2; c += 3) {
    const ch: string = b.charAt(c + 2)
    d = ch >= t ? ch.charCodeAt(0) - 87 : Number(ch)
    d = b.charAt(c + 1) === plus ? (a >>> d) : (a << d)
    a = b.charAt(c) === plus ? (a + d) & 4294967295 : a ^ d
  }
  return a
}

/** Google translate tk token (bit-twiddling port from the web client). */
function googleTk(a: string): string {
  const b: number = 406644
  const b1: number = 3293161072
  const sep: string = '.'
  const k1: string = '+-a^+6'
  const k2: string = '+-3^+b+-f'
  const e: Array<number> = []
  for (let g: number = 0; g < a.length; g++) {
    let m: number = a.charCodeAt(g)
    if (m < 128) {
      e.push(m)
    } else if (m < 2048) {
      e.push((m >> 6) | 192)
      e.push((m & 63) | 128)
    } else {
      if ((m & 64512) === 55296 && g + 1 < a.length && (a.charCodeAt(g + 1) & 64512) === 56320) {
        m = 65536 + ((m & 1023) << 10) + (a.charCodeAt(g + 1) & 1023)
        g++
        e.push((m >> 18) | 240)
        e.push(((m >> 12) & 63) | 128)
      } else {
        e.push((m >> 12) | 224)
      }
      e.push(((m >> 6) & 63) | 128)
      e.push((m & 63) | 128)
    }
  }
  let acc: number = b
  for (let i: number = 0; i < e.length; i++) {
    acc += e[i]
    acc = googleRL(acc, k1)
  }
  acc = googleRL(acc, k2)
  acc = acc ^ b1
  if (acc < 0) {
    acc = (acc & 2147483647) + 2147483648
  }
  acc = acc % 1000000
  return acc.toString() + sep + (acc ^ b)
}

function googleMapLang(lang: string): string {
  // https://github.com/windingwind/zotero-pdf-translate/issues/997
  return lang === 'pt-BR' ? 'pt' : lang
}

function collectGoogleText(body: string): string {
  try {
    const parsed: Array<Object> = JSON.parse(body) as Array<Object>
    const segments: Array<Object> = parsed[0] as Array<Object>
    let out: string = ''
    for (let i: number = 0; i < segments.length; i++) {
      const seg: Object = segments[i]
      if (seg === null || seg === undefined) {
        continue
      }
      const parts: Array<Object> = seg as Array<Object>
      if (parts.length > 0 && typeof parts[0] === 'string') {
        out += parts[0] as string
      }
    }
    return out
  } catch (_e) {
    throw new Error(`Parse error: ${body.substring(0, 96)}`)
  }
}

async function googleTranslate(baseUrl: string, task: TranslateTask, ctx: TranslateExecContext): Promise<void> {
  const langfrom: string = googleMapLang(task.langfrom)
  const langto: string = googleMapLang(task.langto)
  const url: string = `${baseUrl}/translate_a/single?client=gtx&sl=${langfrom}&tl=${langto}` +
    `&hl=en&dt=at&dt=bd&dt=ex&dt=ld&dt=md&dt=qca&dt=rw&dt=rm&dt=ss&dt=t&source=bh&ssel=0&tsel=0` +
    `&kc=1&tk=${googleTk(task.raw)}&q=${encodeURIComponent(task.raw)}`
  const resp = await ctx.http({ url: url, method: 'GET' })
  if (resp.status !== 200) {
    throw new Error(`Request error: ${resp.status}`)
  }
  task.result = collectGoogleText(resp.body)
}

// ---------------------------------------------------------------------------
// bing (Edge endpoint)
// ---------------------------------------------------------------------------

interface BingItem {
  translations: Array<BingTranslation>
}

interface BingTranslation {
  text: string
}

async function bingTranslate(task: TranslateTask, ctx: TranslateExecContext): Promise<void> {
  const resp = await ctx.http({
    url: `https://edge.microsoft.com/translate/translatetext?from=${task.langfrom}&to=${task.langto}&isEnterpriseClient=false`,
    method: 'POST',
    headers: {
      'content-type': 'application/json',
      'User-Agent': 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/113.0.0.0 Safari/537.36 Edg/113.0.1774.42'
    },
    body: JSON.stringify([task.raw])
  })
  if (resp.status !== 200) {
    throw new Error(`Request error: ${resp.status}`)
  }
  try {
    const arr: Array<BingItem> = JSON.parse(resp.body) as Array<BingItem>
    task.result = arr[0].translations[0].text
  } catch (_e) {
    throw new Error(`Service error: ${resp.body.substring(0, 96)}`)
  }
}

// ---------------------------------------------------------------------------
// mymemory (450-char chunks, 1s pacing, optional de=email)
// ---------------------------------------------------------------------------

interface MyMemoryResponse {
  responseData?: MyMemoryResponseData
  responseDetails?: string
}

interface MyMemoryResponseData {
  translatedText?: string
}

function myMemoryTitleCase(text: string): string {
  if (text.length === 0 || text !== text.toUpperCase()) {
    return text
  }
  return text.toLowerCase().replace(/(^|\s)\S/g, (ch: string): string => {
    return ch.toUpperCase()
  })
}

async function myMemoryTranslate(task: TranslateTask, ctx: TranslateExecContext): Promise<void> {
  const userEmail: string = ctx.emailOverride ?? PreferencesUtil.getMymemoryEmail()
  const isValidEmail: boolean = /^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(userEmail)
  const deParam: string = isValidEmail ? `&de=${encodeURIComponent(userEmail)}` : ''

  const processChunk = async (text: string): Promise<string> => {
    let body: string = ''
    try {
      const resp = await ctx.http({
        url: `https://api.mymemory.translated.net/get?q=${encodeURIComponent(text)}` +
          `&langpair=${task.langfrom}|${task.langto}${deParam}`,
        method: 'POST'
      })
      if (resp.status !== 200) {
        throw new Error(`Request error: ${resp.status}`)
      }
      body = resp.body
    } catch (e) {
      const msg: string = (e as Error).message
      if (msg.indexOf('429') >= 0) {
        throw new Error(`${msg}\n\nHint: MyMemory allows 5k chars/day per IP. ` +
          'Add your email in Settings > Translation > MyMemory to raise the quota to 50k.')
      }
      throw e as Error
    }
    const res: MyMemoryResponse = JSON.parse(body) as MyMemoryResponse
    if (res.responseData === undefined || res.responseData === null ||
      res.responseData.translatedText === undefined) {
      throw new Error(myMemoryTitleCase(res.responseDetails ?? `Request error`))
    }
    return res.responseData.translatedText
  }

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
    if (currentChunk.length + sentenceWithPeriod.length > 450) {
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
    translatedText += (await processChunk(chunks[i])) + ' '
    task.result = translatedText.trim()
    ctx.onPartial(task.result)
    if (i < chunks.length - 1) {
      await sleep(1000)
    }
  }
}

// ---------------------------------------------------------------------------
// youdao (web demo API)
// ---------------------------------------------------------------------------

interface YoudaoResponse {
  errorCode?: string
  translation?: Array<string>
}

function youdaoMapLang(lang: string): string {
  if (lang === 'zh-CN') {
    return 'zh-CHS'
  }
  if (lang === 'zh-TW' || lang === 'zh-HK' || lang === 'zh-MO') {
    return 'zh-CHT'
  }
  return lang.split('-')[0]
}

async function youdaoTranslate(task: TranslateTask, ctx: TranslateExecContext): Promise<void> {
  const body: string = `from=${encodeURIComponent(youdaoMapLang(task.langfrom))}` +
    `&to=${encodeURIComponent(youdaoMapLang(task.langto))}&q=${encodeURIComponent(task.raw)}`
  const resp = await ctx.http({
    url: 'https://aidemo.youdao.com/trans',
    method: 'POST',
    headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
    body: body
  })
  if (resp.status !== 200) {
    throw new Error(`Request error: ${resp.status}`)
  }
  const res: YoudaoResponse = JSON.parse(resp.body) as YoudaoResponse
  if (res.errorCode !== undefined && res.errorCode !== '0') {
    throw new Error(`Youdao error code: ${res.errorCode}`)
  }
  if (res.translation === undefined || res.translation === null || res.translation.length === 0) {
    throw new Error('No result found error')
  }
  task.result = res.translation.join('\n')
}

// ---------------------------------------------------------------------------
// haici (appId cached 1h from capi.dict.cn, Microsoft TranslateArray)
// ---------------------------------------------------------------------------

interface HaiciItem {
  TranslatedText: string
}

async function haiciGetAppId(ctx: TranslateExecContext): Promise<string> {
  let appId: string = ''
  let doRefresh: boolean = true
  try {
    const raw: string = PreferencesUtil.getHaiciAppId()
    if (raw.length > 0) {
      const obj: Record<string, Object> = JSON.parse(raw) as Record<string, Object>
      const cached: Object = obj['appId']
      const t: Object = obj['t']
      if (typeof cached === 'string' && typeof t === 'number' &&
        new Date().getTime() - (t as number) < 60 * 60 * 1000) {
        appId = cached as string
        doRefresh = false
      }
    }
  } catch (_e) {
    // Fall through to refresh.
  }
  if (doRefresh) {
    const resp = await ctx.http({
      url: 'http://capi.dict.cn/fanyi.php',
      method: 'GET',
      headers: { 'Referer': 'http://fanyi.dict.cn/' }
    })
    const match: RegExpMatchArray | null = resp.body.match(/"(.+)"/)
    if (match !== null && match.length > 1) {
      appId = match[1]
      const payload: Record<string, Object> = { 't': new Date().getTime(), 'appId': appId }
      PreferencesUtil.setHaiciAppId(JSON.stringify(payload))
    }
  }
  return appId
}

async function haiciTranslate(task: TranslateTask, ctx: TranslateExecContext): Promise<void> {
  const appId: string = await haiciGetAppId(ctx)
  const escaped: string = task.raw.replace(/"/g, '\\"')
  const resp = await ctx.http({
    url: `http://api.microsofttranslator.com/V2/Ajax.svc/TranslateArray?appId=${appId}` +
      `&from=${task.langfrom}&to=${task.langto}&texts=["${encodeURIComponent(escaped)}"]`,
    method: 'GET'
  })
  if (resp.status !== 200) {
    throw new Error(`Request error: ${resp.status}`)
  }
  try {
    const arr: Array<HaiciItem> = JSON.parse(resp.body) as Array<HaiciItem>
    let tgt: string = ''
    for (let i: number = 0; i < arr.length; i++) {
      tgt += arr[i].TranslatedText
    }
    task.result = tgt
  } catch (_e) {
    throw new Error(`Service error: ${resp.body.substring(0, 96)}`)
  }
}

// ---------------------------------------------------------------------------
// huoshanweb (volcengine crx endpoint)
// ---------------------------------------------------------------------------

interface HuoshanWebResponse {
  translation?: string
}

class HuoshanWebRequest {
  source_language: string = ''
  target_language: string = ''
  text: string = ''
}

async function huoshanWebTranslate(task: TranslateTask, ctx: TranslateExecContext): Promise<void> {
  const body: HuoshanWebRequest = new HuoshanWebRequest()
  body.source_language = task.langfrom.split('-')[0]
  body.target_language = task.langto.split('-')[0]
  body.text = task.raw
  const resp = await ctx.http({
    url: 'https://translate.volcengine.com/crx/translate/v1/',
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify(body)
  })
  if (resp.status !== 200) {
    throw new Error(`Request error: ${resp.status}`)
  }
  const res: HuoshanWebResponse = JSON.parse(resp.body) as HuoshanWebResponse
  if (res.translation === undefined || res.translation === null) {
    throw new Error(resp.body.substring(0, 96))
  }
  task.result = res.translation
}

// ---------------------------------------------------------------------------
// tencenttransmart (transmart.qq.com/api/imt)
// ---------------------------------------------------------------------------

interface TransmartResponse {
  auto_translation?: Array<string>
}

class TransmartHeader {
  fn: string = 'auto_translation'
  client_key: string = 'browser-chrome-110.0.0-Mac OS-df4bd4c5-a65d-44b2-a40f-42f34f3535f2-1677486696487'
}

class TransmartSource {
  lang: string = ''
  text_list: Array<string> = []
}

class TransmartTarget {
  lang: string = ''
}

class TransmartRequest {
  header: TransmartHeader = new TransmartHeader()
  type: string = 'plain'
  model_category: string = 'normal'
  source: TransmartSource = new TransmartSource()
  target: TransmartTarget = new TransmartTarget()
}

async function transmartTranslate(task: TranslateTask, ctx: TranslateExecContext): Promise<void> {
  const body: TransmartRequest = new TransmartRequest()
  body.source.lang = task.langfrom.split('-')[0]
  body.source.text_list = [task.raw]
  body.target.lang = task.langto.split('-')[0]
  const resp = await ctx.http({
    url: 'https://transmart.qq.com/api/imt',
    method: 'POST',
    headers: {
      'Content-Type': 'application/json',
      'user-agent': 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/110.0.0.0 Safari/537.36',
      'referer': 'https://transmart.qq.com/zh-CN/index'
    },
    body: JSON.stringify(body)
  })
  if (resp.status !== 200) {
    throw new Error(`Request error: ${resp.status}`)
  }
  const res: TransmartResponse = JSON.parse(resp.body) as TransmartResponse
  if (res.auto_translation === undefined || res.auto_translation === null) {
    throw new Error(resp.body.substring(0, 96))
  }
  task.result = res.auto_translation.join('\n').trim()
}

// ---------------------------------------------------------------------------
// deeplx (jsonrpc LMT_handle_texts with anti-crawl timestamp & space trick)
// ---------------------------------------------------------------------------

interface DeeplxTextResult {
  text: string
}

interface DeeplxResult {
  texts: Array<DeeplxTextResult>
}

interface DeeplxResponse {
  result: DeeplxResult
}

class DeeplxText {
  text: string = ''
  requestAlternatives: number = 3
}

class DeeplxLang {
  source_lang_user_selected: string = ''
  target_lang: string = ''
}

class DeeplxCommonJobParams {
  wasSpoken: boolean = false
  transcribe_as: string = ''
}

class DeeplxParams {
  texts: Array<DeeplxText> = []
  splitting: string = 'newlines'
  lang: DeeplxLang = new DeeplxLang()
  timestamp: number = 0
  commonJobParams: DeeplxCommonJobParams = new DeeplxCommonJobParams()
}

class DeeplxRequest {
  jsonrpc: string = '2.0'
  method: string = 'LMT_handle_texts'
  id: number = 0
  params: DeeplxParams = new DeeplxParams()
}

function deeplxMapLang(lang: string): string {
  if (lang === 'pt-BR') {
    return 'PT-BR'
  }
  if (lang === 'pt-PT') {
    return 'PT-PT'
  }
  if (lang === 'zh-CN' || lang === 'zh-SG') {
    return 'ZH-HANS'
  }
  if (lang === 'zh-HK' || lang === 'zh-MO' || lang === 'zh-TW') {
    return 'ZH-HANT'
  }
  return lang.split('-')[0].toUpperCase()
}

async function deeplxTranslate(task: TranslateTask, ctx: TranslateExecContext): Promise<void> {
  const id: number = 1000 * (Math.floor(Math.random() * 99999) + 8300000) + 1
  const url: string = (ctx.endpointOverride ?? PreferencesUtil.getDeeplxEndpoint()) || 'https://www2.deepl.com/jsonrpc'
  const t: string = task.raw
  const iCounts: number = (t.match(/i/g) ?? []).length + 1
  const ts: number = Date.now()

  const req: DeeplxRequest = new DeeplxRequest()
  req.id = id
  req.params.texts = [new DeeplxText()]
  req.params.texts[0].text = t
  req.params.lang.source_lang_user_selected = deeplxMapLang(task.langfrom)
  req.params.lang.target_lang = deeplxMapLang(task.langto)
  req.params.timestamp = ts - (ts % iCounts) + iCounts

  let reqBody: string = JSON.stringify(req)
  if ((id + 5) % 29 === 0 || (id + 3) % 13 === 0) {
    reqBody = reqBody.replace('"method":"', '"method" : "')
  } else {
    reqBody = reqBody.replace('"method":"', '"method": "')
  }
  const resp = await ctx.http({
    url: `${url}?client=chrome-extension,1.28.0&method=LMT_handle_jobs`,
    method: 'POST',
    headers: {
      'Accept': '*/*',
      'Authorization': 'None',
      'Cache-Control': 'no-cache',
      'Accept-Language': 'en-US,en;q=0.9,zh-CN;q=0.8,zh-TW;q=0.7,zh-HK;q=0.6,zh;q=0.5',
      'Content-Type': 'application/json',
      'DNT': '1',
      'Origin': 'chrome-extension://cofdbpoegempjloogbagkncekinflcnj',
      'Pragma': 'no-cache',
      'Priority': 'u=1, i',
      'Referer': 'https://www.deepl.com/',
      'Sec-Fetch-Dest': 'empty',
      'Sec-Fetch-Mode': 'cors',
      'Sec-Fetch-Site': 'none',
      'Sec-GPC': '1',
      'User-Agent': 'DeepLBrowserExtension/1.28.0 Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/127.0.0.0 Safari/537.36'
    },
    body: reqBody
  })
  if (resp.status !== 200) {
    throw new Error(`Request error: ${resp.status}`)
  }
  const res: DeeplxResponse = JSON.parse(resp.body) as DeeplxResponse
  task.result = res.result.texts[0].text
}

// ---------------------------------------------------------------------------
// deeplcustom (user-hosted simple JSON endpoint)
// ---------------------------------------------------------------------------

interface DeeplCustomResponse {
  data: string
}

class DeeplCustomRequest {
  text: string = ''
  source_lang: string = ''
  target_lang: string = ''
}

async function deeplCustomTranslate(task: TranslateTask, ctx: TranslateExecContext): Promise<void> {
  const url: string = ctx.endpointOverride ?? PreferencesUtil.getDeeplcustomEndpoint()
  if (url.length === 0) {
    throw new Error('DeepL custom endpoint is not configured. Set it in Settings > Translation.')
  }
  const body: DeeplCustomRequest = new DeeplCustomRequest()
  body.text = task.raw
  body.source_lang = task.langfrom.split('-')[0].toUpperCase()
  body.target_lang = task.langto.split('-')[0].toUpperCase()
  const resp = await ctx.http({
    url: url,
    method: 'POST',
    headers: { 'Content-Type': 'application/json; charset=utf-8' },
    body: JSON.stringify(body)
  })
  if (resp.status !== 200) {
    throw new Error(`Request error: ${resp.status}`)
  }
  const res: DeeplCustomResponse = JSON.parse(resp.body) as DeeplCustomResponse
  task.result = res.data
}

// ---------------------------------------------------------------------------
// libretranslate (self-hosted, optional api_key)
// ---------------------------------------------------------------------------

interface LibreTranslateResponse {
  translatedText?: string
  error?: string
}

class LibreTranslateRequest {
  q: string = ''
  source: string = ''
  target: string = ''
  format: string = 'text'
  api_key?: string
}

async function libreTranslateTranslate(task: TranslateTask, ctx: TranslateExecContext): Promise<void> {
  const endpoint: string = (ctx.endpointOverride ?? PreferencesUtil.getLibretranslateEndpoint()) || 'http://localhost:5000'
  const apiKey: string = ctx.getSecret('libretranslate')
  const body: LibreTranslateRequest = new LibreTranslateRequest()
  body.q = task.raw
  body.source = task.langfrom.split('-')[0]
  body.target = task.langto.split('-')[0]
  if (apiKey.length > 0) {
    body.api_key = apiKey
  }
  const resp = await ctx.http({
    url: `${endpoint}/translate`,
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify(body)
  })
  if (resp.status !== 200) {
    throw new Error(`Request error: ${resp.status}`)
  }
  const res: LibreTranslateResponse = JSON.parse(resp.body) as LibreTranslateResponse
  if (res.error !== undefined) {
    throw new Error(`Service error: ${res.error}`)
  }
  task.result = res.translatedText ?? ''
}

// ---------------------------------------------------------------------------
// mtranserver (self-hosted MTranServer)
// ---------------------------------------------------------------------------

interface MtranserverResponse {
  result?: string
}

class MtranserverRequest {
  text: string = ''
  from: string = ''
  to: string = ''
}

function mtranserverMapLang(lang: string): string {
  const versionlabel: boolean = PreferencesUtil.getMtranserverVersionlabel()
  if (versionlabel) {
    if (lang === 'zh' || lang === 'zh-CN' || lang === 'zh-SG') {
      return 'zh-Hans'
    }
    if (lang === 'zh-HK' || lang === 'zh-MO' || lang === 'zh-TW') {
      return 'zh-Hant'
    }
  }
  return lang.split('-')[0]
}

async function mtranserverTranslate(task: TranslateTask, ctx: TranslateExecContext): Promise<void> {
  const url: string = (ctx.endpointOverride ?? PreferencesUtil.getMtranserverEndpoint()) || 'http://localhost:8989/translate'
  const body: MtranserverRequest = new MtranserverRequest()
  body.text = task.raw
  body.from = mtranserverMapLang(task.langfrom)
  body.to = mtranserverMapLang(task.langto)
  const headers: Record<string, string> = { 'content-type': 'application/json' }
  const token: string = ctx.getSecret('mtranserver')
  if (token.length > 0) {
    headers['authorization'] = token
  }
  const resp = await ctx.http({
    url: url,
    method: 'POST',
    headers: headers,
    body: JSON.stringify(body)
  })
  if (resp.status !== 200) {
    throw new Error(`Request error: ${resp.status}`)
  }
  const res: MtranserverResponse = JSON.parse(resp.body) as MtranserverResponse
  if (res.result === undefined || res.result === null) {
    throw new Error(`Service error: ${resp.body.substring(0, 96)}`)
  }
  task.result = res.result
}

// ---------------------------------------------------------------------------
// Service definitions
// ---------------------------------------------------------------------------

const GOOGLE_DEF: TranslateServiceDef = {
  id: 'google',
  nameKey: 'translate_service_google',
  requiresSecret: false,
  secretPlaceholderKey: 'translate_secret_ph_google',
  secretFormatHint: '',
  category: 'free',
  translate: async (task: TranslateTask, ctx: TranslateExecContext): Promise<void> => {
    // Optional secret = mirror URL override.
    const mirror: string = ctx.getSecret('google')
    await googleTranslate(mirror.length > 0 ? mirror : 'https://translate.google.com', task, ctx)
  }
}

const GOOGLEAPI_DEF: TranslateServiceDef = {
  id: 'googleapi',
  nameKey: 'translate_service_googleapi',
  requiresSecret: false,
  secretPlaceholderKey: '',
  secretFormatHint: '',
  category: 'free',
  translate: async (task: TranslateTask, ctx: TranslateExecContext): Promise<void> => {
    await googleTranslate('https://translate.googleapis.com', task, ctx)
  }
}

const BING_DEF: TranslateServiceDef = {
  id: 'bing',
  nameKey: 'translate_service_bing',
  requiresSecret: false,
  secretPlaceholderKey: '',
  secretFormatHint: '',
  category: 'free',
  translate: bingTranslate
}

const MYMEMORY_DEF: TranslateServiceDef = {
  id: 'mymemory',
  nameKey: 'translate_service_mymemory',
  requiresSecret: false,
  secretPlaceholderKey: '',
  secretFormatHint: '',
  category: 'free',
  translate: myMemoryTranslate
}

const YOUDAO_DEF: TranslateServiceDef = {
  id: 'youdao',
  nameKey: 'translate_service_youdao',
  requiresSecret: false,
  secretPlaceholderKey: '',
  secretFormatHint: '',
  category: 'free',
  translate: youdaoTranslate
}

const HAICI_DEF: TranslateServiceDef = {
  id: 'haici',
  nameKey: 'translate_service_haici',
  requiresSecret: false,
  secretPlaceholderKey: '',
  secretFormatHint: '',
  category: 'free',
  translate: haiciTranslate
}

const HUOSHANWEB_DEF: TranslateServiceDef = {
  id: 'huoshanweb',
  nameKey: 'translate_service_huoshanweb',
  requiresSecret: false,
  secretPlaceholderKey: '',
  secretFormatHint: '',
  category: 'free',
  translate: huoshanWebTranslate
}

const TENCENTTRANSMART_DEF: TranslateServiceDef = {
  id: 'tencenttransmart',
  nameKey: 'translate_service_tencenttransmart',
  requiresSecret: false,
  secretPlaceholderKey: '',
  secretFormatHint: '',
  category: 'free',
  translate: transmartTranslate
}

const DEEPLX_DEF: TranslateServiceDef = {
  id: 'deeplx',
  nameKey: 'translate_service_deeplx',
  requiresSecret: false,
  secretPlaceholderKey: '',
  secretFormatHint: '',
  category: 'free',
  translate: deeplxTranslate
}

const DEEPLCUSTOM_DEF: TranslateServiceDef = {
  id: 'deeplcustom',
  nameKey: 'translate_service_deeplcustom',
  requiresSecret: false,
  secretPlaceholderKey: '',
  secretFormatHint: '',
  category: 'free',
  translate: deeplCustomTranslate
}

const LIBRETRANSLATE_DEF: TranslateServiceDef = {
  id: 'libretranslate',
  nameKey: 'translate_service_libretranslate',
  requiresSecret: false,
  secretPlaceholderKey: 'translate_secret_ph_libretranslate',
  secretFormatHint: '',
  category: 'free',
  translate: libreTranslateTranslate
}

const MTRANSERVER_DEF: TranslateServiceDef = {
  id: 'mtranserver',
  nameKey: 'translate_service_mtranserver',
  requiresSecret: false,
  secretPlaceholderKey: 'translate_secret_ph_mtranserver',
  secretFormatHint: '',
  category: 'free',
  translate: mtranserverTranslate
}

/** All free services (no key required; optional secrets are mirror URLs / tokens). */
export const FREE_TRANSLATE_SERVICES: Array<TranslateServiceDef> = [
  GOOGLE_DEF,
  GOOGLEAPI_DEF,
  BING_DEF,
  MYMEMORY_DEF,
  YOUDAO_DEF,
  HAICI_DEF,
  HUOSHANWEB_DEF,
  TENCENTTRANSMART_DEF,
  DEEPLX_DEF,
  DEEPLCUSTOM_DEF,
  LIBRETRANSLATE_DEF,
  MTRANSERVER_DEF
]
