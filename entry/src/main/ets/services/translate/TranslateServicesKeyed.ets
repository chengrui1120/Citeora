import { TranslateServiceDef, TranslateTask, TranslateExecContext } from './TranslateTypes'
import { md5Hex, sha256Hex } from './TranslateCrypto'
import { PreferencesUtil } from '../../utils/PreferencesUtil'

/**
 * API-key translation services ported from zotero-pdf-translate 2.5.0-beta.2
 * (microsoft/deeplfree/deeplpro/niutranspro/caiyun/youdaozhiyun/baidu/baidufield).
 */

// ---------------------------------------------------------------------------
// microsoft (Azure Translator text API, key#region)
// ---------------------------------------------------------------------------

interface MicrosoftTranslation {
  text: string
}

interface MicrosoftItem {
  translations: Array<MicrosoftTranslation>
}

class MicrosoftTextItem {
  Text: string = ''
}

async function microsoftTranslate(task: TranslateTask, ctx: TranslateExecContext): Promise<void> {
  const secret: string = ctx.getSecret('microsoft')
  const parts: Array<string> = secret.split('#')
  const secretKey: string = parts[0]
  const headers: Record<string, string> = {
    'Content-Type': 'application/json',
    'Ocp-Apim-Subscription-Key': secretKey
  }
  // Sometimes the Microsoft translator service needs a region parameter.
  // The region string is lower case without spaces. East Asia -> eastasia.
  if (parts.length > 1 && parts[1].length > 0) {
    const region: string = parts[1].replace(/ /g, '').toLowerCase()
    if (parts[1] !== 'global') {
      headers['Ocp-Apim-Subscription-Region'] = region
    }
  }
  const item: MicrosoftTextItem = new MicrosoftTextItem()
  item.Text = task.raw
  const resp = await ctx.http({
    url: `https://api.cognitive.microsofttranslator.com/translate?api-version=3.0&to=${task.langto}`,
    method: 'POST',
    headers: headers,
    body: JSON.stringify([item])
  })
  if (resp.status !== 200) {
    throw new Error(`Request error: ${resp.status}`)
  }
  const arr: Array<MicrosoftItem> = JSON.parse(resp.body) as Array<MicrosoftItem>
  const result: string = arr[0].translations[0].text
  if (result.length === 0) {
    throw new Error(`Parse error: ${resp.body.substring(0, 96)}`)
  }
  task.result = result
}

// ---------------------------------------------------------------------------
// deepl free / pro (official API, DeepL-Auth-Key, ZH-HANS/ZH-HANT mapping)
// ---------------------------------------------------------------------------

interface DeeplTranslation {
  text: string
}

interface DeeplResponse {
  translations: Array<DeeplTranslation>
}

class DeeplRequestBody {
  text: Array<string> = []
  source_lang?: string
  target_lang: string = ''
  glossary_id?: string
}

function deeplMapLang(lang: string): string {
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

async function deeplTranslate(task: TranslateTask, ctx: TranslateExecContext, isPro: boolean): Promise<void> {
  const secret: string = ctx.getSecret(isPro ? 'deeplpro' : 'deeplfree')
  let url: string
  if (!isPro) {
    url = 'https://api-free.deepl.com/v2/translate'
  } else {
    // See https://github.com/windingwind/zotero-pdf-translate/issues/579
    url = secret.endsWith('dp')
      ? 'https://api.deepl-pro.com/v2/translate'
      : 'https://api.deepl.com/v2/translate'
  }
  const parts: Array<string> = secret.split('#')
  const key: string = parts[0]
  const glossaryId: string = parts.length > 1 ? parts[1] : ''
  const body: DeeplRequestBody = new DeeplRequestBody()
  body.text = [task.raw]
  // Improvement over the plugin: omit source_lang for auto-detect instead of
  // sending an invalid "AUTO" code (DeepL API rejects unknown source_lang).
  if (task.langfrom !== 'auto' && task.langfrom.length > 0) {
    body.source_lang = deeplMapLang(task.langfrom)
  }
  body.target_lang = deeplMapLang(task.langto)
  if (glossaryId.length > 0) {
    body.glossary_id = glossaryId
  }
  const resp = await ctx.http({
    url: url,
    method: 'POST',
    headers: {
      'Content-Type': 'application/json',
      'Authorization': `DeepL-Auth-Key ${key}`,
      'User-Agent': 'Citeora-Translate/1.0'
    },
    body: JSON.stringify(body)
  })
  if (resp.status !== 200) {
    throw new Error(`Request error: ${resp.status}: ${resp.body.substring(0, 96)}`)
  }
  const res: DeeplResponse = JSON.parse(resp.body) as DeeplResponse
  task.result = res.translations[0].text
}

// ---------------------------------------------------------------------------
// niutranspro (standard NiuTrans cloud + NEU dual branch)
// ---------------------------------------------------------------------------

interface NiutransNeuData {
  sentences: Array<NiutransNeuSentence>
}

interface NiutransNeuSentence {
  data: string
}

interface NiutransData {
  tgt_text: string
}

interface NiutransResponse {
  code: number
  msg?: string
  data: Object
}

class NiutransRequestBody {
  from: string = ''
  to: string = ''
  termDictionaryLibraryId: string = ''
  translationMemoryLibraryId: string = ''
  realmCode: number = 99
  source: string = 'zotero'
  src_text: string = ''
  caller_id: string = 'citeora'
}

class NiutransNeuRequestBody {
  from: string = ''
  to: string = ''
  src_text: string = ''
}

const NIUTRANS_NEU_HOST: string = 'trans.neu.edu.cn'

async function niutransTranslate(task: TranslateTask, ctx: TranslateExecContext): Promise<void> {
  const apikey: string = ctx.getSecret('niutranspro')
  const endpoint: string = PreferencesUtil.getNiutransEndpoint() || 'https://niutrans.com/niuInterface'
  const isNeu: boolean = endpoint.indexOf(NIUTRANS_NEU_HOST) >= 0
  let requestUrl: string
  let requestBody: Object
  if (isNeu) {
    requestUrl = `https://${NIUTRANS_NEU_HOST}/niutrans/textTranslation?apikey=${apikey}`
    const body: NiutransNeuRequestBody = new NiutransNeuRequestBody()
    body.from = task.langfrom.split('-')[0]
    body.to = task.langto.split('-')[0]
    body.src_text = task.raw
    requestBody = body
  } else {
    requestUrl = `${endpoint}/textTranslation?pluginType=zotero&apikey=${apikey}`
    const body: NiutransRequestBody = new NiutransRequestBody()
    body.from = task.langfrom.split('-')[0]
    body.to = task.langto.split('-')[0]
    body.termDictionaryLibraryId = PreferencesUtil.getNiutransDictNo()
    body.translationMemoryLibraryId = PreferencesUtil.getNiutransMemoryNo()
    body.src_text = task.raw
    requestBody = body
  }
  const resp = await ctx.http({
    url: requestUrl,
    method: 'POST',
    headers: {
      'content-type': 'application/json',
      'accept': 'application/json, text/plain, */*'
    },
    body: JSON.stringify(requestBody)
  })
  if (resp.status !== 200) {
    throw new Error(`Request error: ${resp.status}`)
  }
  const res: NiutransResponse = JSON.parse(resp.body) as NiutransResponse
  if (res.code !== 200) {
    if (res.code === 13001) {
      throw new Error(`Insufficient balance (code 13001): ${res.msg ?? ''}. Recharge at https://niutrans.com/price`)
    }
    throw new Error(`Service error: ${res.code}:${res.msg ?? ''}`)
  }
  if (isNeu) {
    const data: NiutransNeuData = res.data as NiutransNeuData
    let tgt: string = ''
    for (let i: number = 0; i < data.sentences.length; i++) {
      tgt += data.sentences[i].data
    }
    task.result = tgt
  } else {
    const data: NiutransData = res.data as NiutransData
    task.result = data.tgt_text
  }
}

// ---------------------------------------------------------------------------
// caiyun (x-authorization token, trans_type "from2to")
// ---------------------------------------------------------------------------

interface CaiyunResponse {
  target?: Array<string>
}

class CaiyunRequestBody {
  source: Array<string> = []
  trans_type: string = ''
  request_id: number = 0
  detect: boolean = true
}

function caiyunMapLang(lang: string): string {
  if (lang === 'zh-HK' || lang === 'zh-MO' || lang === 'zh-TW') {
    return 'zh-Hant'
  }
  return lang.split('-')[0]
}

async function caiyunTranslate(task: TranslateTask, ctx: TranslateExecContext): Promise<void> {
  const secret: string = ctx.getSecret('caiyun')
  const body: CaiyunRequestBody = new CaiyunRequestBody()
  body.source = [task.raw]
  body.trans_type = `${caiyunMapLang(task.langfrom)}2${caiyunMapLang(task.langto)}`
  body.request_id = new Date().getTime() / 10000
  const resp = await ctx.http({
    url: 'http://api.interpreter.caiyunai.com/v1/translator',
    method: 'POST',
    headers: {
      'content-type': 'application/json',
      'x-authorization': `token ${secret}`
    },
    body: JSON.stringify(body)
  })
  if (resp.status !== 200) {
    throw new Error(`Request error: ${resp.status}`)
  }
  const res: CaiyunResponse = JSON.parse(resp.body) as CaiyunResponse
  if (res.target === undefined || res.target === null || res.target.length === 0) {
    throw new Error(`Service error: ${resp.body.substring(0, 96)}`)
  }
  task.result = res.target[0]
}

// ---------------------------------------------------------------------------
// youdaozhiyun (v3 signature: sha256(appid+truncate(q)+salt+curtime+key))
// ---------------------------------------------------------------------------

interface YoudaoZhiyunResponse {
  errorCode: string
  translation?: Array<string>
}

function rfc5987Encode(str: string): string {
  return encodeURIComponent(str)
    .replace(/['()]/g, (c: string): string => {
      return `%${c.charCodeAt(0).toString(16).toUpperCase()}`
    })
    .replace(/\*/g, '%2A')
    .replace(/%20/g, '+')
}

function youdaoZhiyunTruncate(q: string): string {
  const len: number = q.length
  if (len <= 20) {
    return q
  }
  return q.substring(0, 10) + len + q.substring(len - 10, len)
}

async function youdaoZhiyunTranslate(task: TranslateTask, ctx: TranslateExecContext): Promise<void> {
  const secret: string = ctx.getSecret('youdaozhiyun')
  const parts: Array<string> = secret.split('#')
  const appid: string = parts[0]
  const key: string = parts[1]
  const vocabId: string = parts.length > 2 ? parts[2] : ''
  const salt: number = new Date().getTime()
  const curtime: number = Math.round(new Date().getTime() / 1000)
  const query: string = task.raw
  const str1: string = appid + youdaoZhiyunTruncate(query) + salt + curtime + key
  const sign: string = await sha256Hex(str1)
  const domain: string = PreferencesUtil.getYoudaozhiyunDomain()
  const resp = await ctx.http({
    url: `https://openapi.youdao.com/api?q=${rfc5987Encode(query)}&appKey=${appid}` +
      `&salt=${salt}&from=${task.langfrom}&to=${task.langto}&sign=${sign}` +
      `&signType=v3&curtime=${curtime}&vocabId=${vocabId}&domain=${domain}`,
    method: 'GET',
    headers: { 'Content-Type': 'application/x-www-form-urlencoded' }
  })
  if (resp.status !== 200) {
    throw new Error(`Request error: ${resp.status}`)
  }
  const res: YoudaoZhiyunResponse = JSON.parse(resp.body) as YoudaoZhiyunResponse
  if (parseInt(res.errorCode) !== 0) {
    throw new Error(`Service error: ${res.errorCode}`)
  }
  if (res.translation === undefined || res.translation === null) {
    throw new Error('No result found error')
  }
  task.result = res.translation.join('')
}

// ---------------------------------------------------------------------------
// baidu (MD5(appid+raw+salt+key) vip translate) / baidufield (fieldtranslate)
// ---------------------------------------------------------------------------

interface BaiduResultItem {
  dst: string
}

interface BaiduResponse {
  error_code?: string
  error_msg?: string
  trans_result?: Array<BaiduResultItem>
}

async function baiduCollect(task: TranslateTask, respBody: string): Promise<void> {
  const res: BaiduResponse = JSON.parse(respBody) as BaiduResponse
  if (res.error_code !== undefined) {
    throw new Error(`Service error: ${res.error_code}:${res.error_msg ?? ''}`)
  }
  if (res.trans_result === undefined || res.trans_result === null) {
    throw new Error(`Service error: ${respBody.substring(0, 96)}`)
  }
  let tgt: string = ''
  for (let i: number = 0; i < res.trans_result.length; i++) {
    tgt += res.trans_result[i].dst
  }
  task.result = tgt
}

async function baiduTranslate(task: TranslateTask, ctx: TranslateExecContext): Promise<void> {
  const secret: string = ctx.getSecret('baidu')
  const parts: Array<string> = secret.split('#')
  const appid: string = parts[0]
  const key: string = parts[1]
  let action: string = '0'
  if (parts.length >= 3) {
    action = parts[2]
  }
  const salt: number = new Date().getTime()
  const sign: string = await md5Hex(appid + task.raw + salt + key)
  const resp = await ctx.http({
    url: `http://api.fanyi.baidu.com/api/trans/vip/translate?q=${encodeURIComponent(task.raw)}` +
      `&appid=${appid}&from=${task.langfrom.split('-')[0]}&to=${task.langto.split('-')[0]}` +
      `&salt=${salt}&sign=${sign}&action=${action}&needIntervene=1`,
    method: 'GET'
  })
  if (resp.status !== 200) {
    throw new Error(`Request error: ${resp.status}`)
  }
  await baiduCollect(task, resp.body)
}

async function baiduFieldTranslate(task: TranslateTask, ctx: TranslateExecContext): Promise<void> {
  const secret: string = ctx.getSecret('baidufield')
  const parts: Array<string> = secret.split('#')
  const appid: string = parts[0]
  const key: string = parts[1]
  const domain: string = parts[2]
  const salt: number = new Date().getTime()
  const sign: string = await md5Hex(appid + task.raw + salt + domain + key)
  const resp = await ctx.http({
    url: `http://api.fanyi.baidu.com/api/trans/vip/fieldtranslate?q=${encodeURIComponent(task.raw)}` +
      `&appid=${appid}&from=${task.langfrom.split('-')[0]}&to=${task.langto.split('-')[0]}` +
      `&domain=${domain}&salt=${salt}&sign=${sign}`,
    method: 'GET'
  })
  if (resp.status !== 200) {
    throw new Error(`Request error: ${resp.status}`)
  }
  await baiduCollect(task, resp.body)
}

// ---------------------------------------------------------------------------
// Service definitions
// ---------------------------------------------------------------------------

const MICROSOFT_DEF: TranslateServiceDef = {
  id: 'microsoft',
  nameKey: 'translate_service_microsoft',
  requiresSecret: true,
  secretPlaceholderKey: 'translate_secret_ph_microsoft',
  secretFormatHint: 'key#region',
  category: 'keyed',
  translate: microsoftTranslate
}

const DEEPLFREE_DEF: TranslateServiceDef = {
  id: 'deeplfree',
  nameKey: 'translate_service_deeplfree',
  requiresSecret: true,
  secretPlaceholderKey: 'translate_secret_ph_deeplfree',
  secretFormatHint: '>=36 chars, optional #glossaryId',
  category: 'keyed',
  translate: async (task: TranslateTask, ctx: TranslateExecContext): Promise<void> => {
    await deeplTranslate(task, ctx, false)
  }
}

const DEEPLPRO_DEF: TranslateServiceDef = {
  id: 'deeplpro',
  nameKey: 'translate_service_deeplpro',
  requiresSecret: true,
  secretPlaceholderKey: 'translate_secret_ph_deeplpro',
  secretFormatHint: '>=36 chars, optional #glossaryId',
  category: 'keyed',
  translate: async (task: TranslateTask, ctx: TranslateExecContext): Promise<void> => {
    await deeplTranslate(task, ctx, true)
  }
}

const NIUTRANSPRO_DEF: TranslateServiceDef = {
  id: 'niutranspro',
  nameKey: 'translate_service_niutranspro',
  requiresSecret: true,
  secretPlaceholderKey: 'translate_secret_ph_niutranspro',
  secretFormatHint: '32-char API key',
  category: 'keyed',
  translate: niutransTranslate
}

const CAIYUN_DEF: TranslateServiceDef = {
  id: 'caiyun',
  nameKey: 'translate_service_caiyun',
  requiresSecret: true,
  secretPlaceholderKey: 'translate_secret_ph_caiyun',
  secretFormatHint: 'caiyun token',
  category: 'keyed',
  translate: caiyunTranslate
}

const YOUDAOZHIYUN_DEF: TranslateServiceDef = {
  id: 'youdaozhiyun',
  nameKey: 'translate_service_youdaozhiyun',
  requiresSecret: true,
  secretPlaceholderKey: 'translate_secret_ph_youdaozhiyun',
  secretFormatHint: 'appid#appsecret[#vocabid]',
  category: 'keyed',
  translate: youdaoZhiyunTranslate
}

const BAIDU_DEF: TranslateServiceDef = {
  id: 'baidu',
  nameKey: 'translate_service_baidu',
  requiresSecret: true,
  secretPlaceholderKey: 'translate_secret_ph_baidu',
  secretFormatHint: 'appid#key[#action]',
  category: 'keyed',
  translate: baiduTranslate
}

const BAIDUFIELD_DEF: TranslateServiceDef = {
  id: 'baidufield',
  nameKey: 'translate_service_baidufield',
  requiresSecret: true,
  secretPlaceholderKey: 'translate_secret_ph_baidufield',
  secretFormatHint: 'appid#key#domain',
  category: 'keyed',
  translate: baiduFieldTranslate
}

/** All simple API-key services. */
export const KEYED_TRANSLATE_SERVICES: Array<TranslateServiceDef> = [
  MICROSOFT_DEF,
  DEEPLFREE_DEF,
  DEEPLPRO_DEF,
  NIUTRANSPRO_DEF,
  CAIYUN_DEF,
  YOUDAOZHIYUN_DEF,
  BAIDU_DEF,
  BAIDUFIELD_DEF
]
