/**
 * Translation module shared types: task model, service definition, execution
 * context, raw-text sanitization and the curated language table.
 *
 * Ported from zotero-pdf-translate (2.5.0-beta.2) src/utils/task.ts.
 */

/** HTTP request spec consumed by TranslateHttp (headers/UA/timeouts fully custom, no auto retry). */
export interface TranslateHttpSpec {
  url: string
  method?: string
  headers?: Record<string, string>
  body?: string
  connectTimeoutMs?: number
  readTimeoutMs?: number
}

/** Single-shot HTTP response. */
export interface TranslateHttpResponse {
  status: number
  body: string
  headers: Record<string, string>
}

/** Task status machine: waiting -> processing -> success | fail. */
export type TranslateTaskStatus = 'waiting' | 'processing' | 'success' | 'fail'

export type TranslateServiceCategory = 'free' | 'keyed' | 'signed' | 'llm'

/** One translation task (raw text cleaned before construction). */
export class TranslateTask {
  id: string = ''
  raw: string = ''
  result: string = ''
  service: string = ''
  candidateServices: Array<string> = []
  langfrom: string = ''
  langto: string = ''
  status: TranslateTaskStatus = 'waiting'
  error: string = ''
}

/** Environment accessor handed to every service implementation. */
export interface TranslateExecContext {
  /** Unsaved values, scoped to a single settings test. */
  endpointOverride?: string
  emailOverride?: string
  /** Read a service secret from the loaded secret store ('' when absent). */
  getSecret: (serviceId: string) => string
  /** Perform one HTTP request through the thin translation HTTP layer. */
  http: (spec: TranslateHttpSpec) => Promise<TranslateHttpResponse>
  /** Incremental result callback for chunked / streaming services. */
  onPartial: (text: string) => void
}

/** Registered translation service metadata + executor. */
export interface TranslateServiceDef {
  id: string
  /** String resource key (without app.string. prefix) for the display name. */
  nameKey: string
  /** True when the service needs a secret (key/token) to work. */
  requiresSecret: boolean
  /** String resource key for the secret input placeholder ('' when none). */
  secretPlaceholderKey: string
  /** Readable secret format hint used in error messages ('' when none). */
  secretFormatHint: string
  category: TranslateServiceCategory
  /** Execute the translation; write task.result on success, throw Error otherwise. */
  translate: (task: TranslateTask, ctx: TranslateExecContext) => Promise<void>
}

/** One language option in the curated table. */
export interface TranslateLangOption {
  code: string
  nameZh: string
  nameEn: string
}

/**
 * Clean raw text before translation: control characters become spaces, then
 * NFKC normalization (ligatures/fullwidth forms fold to plain forms).
 * Ported from the plugin's addTranslateTask filter.
 */
export function sanitizeTranslateRaw(raw: string): string {
  // eslint-disable-next-line no-control-regex
  const replaced: string = raw.replace(/[\u0000-\u001F\u007F-\u009F]/g, ' ')
  try {
    return replaced.normalize('NFKC')
  } catch (_e) {
    return replaced
  }
}

/** Pseudo code for automatic source-language detection (source dropdown only). */
export const TRANSLATE_LANG_AUTO: string = 'auto'

/** Curated common-language table (~30 entries; per-service mapping happens inside services). */
export const TRANSLATE_LANGUAGES: Array<TranslateLangOption> = [
  { code: 'auto', nameZh: '自动检测', nameEn: 'Auto detect' },
  { code: 'zh-CN', nameZh: '中文（简体）', nameEn: 'Chinese (Simplified)' },
  { code: 'zh-TW', nameZh: '中文（繁体）', nameEn: 'Chinese (Traditional)' },
  { code: 'en-US', nameZh: '英语（美国）', nameEn: 'English (US)' },
  { code: 'en-GB', nameZh: '英语（英国）', nameEn: 'English (UK)' },
  { code: 'ja', nameZh: '日语', nameEn: 'Japanese' },
  { code: 'ko', nameZh: '韩语', nameEn: 'Korean' },
  { code: 'de', nameZh: '德语', nameEn: 'German' },
  { code: 'fr', nameZh: '法语', nameEn: 'French' },
  { code: 'ru', nameZh: '俄语', nameEn: 'Russian' },
  { code: 'es', nameZh: '西班牙语', nameEn: 'Spanish' },
  { code: 'pt', nameZh: '葡萄牙语', nameEn: 'Portuguese' },
  { code: 'pt-BR', nameZh: '葡萄牙语（巴西）', nameEn: 'Portuguese (Brazil)' },
  { code: 'it', nameZh: '意大利语', nameEn: 'Italian' },
  { code: 'ar', nameZh: '阿拉伯语', nameEn: 'Arabic' },
  { code: 'hi', nameZh: '印地语', nameEn: 'Hindi' },
  { code: 'th', nameZh: '泰语', nameEn: 'Thai' },
  { code: 'vi', nameZh: '越南语', nameEn: 'Vietnamese' },
  { code: 'id', nameZh: '印尼语', nameEn: 'Indonesian' },
  { code: 'ms', nameZh: '马来语', nameEn: 'Malay' },
  { code: 'tr', nameZh: '土耳其语', nameEn: 'Turkish' },
  { code: 'nl', nameZh: '荷兰语', nameEn: 'Dutch' },
  { code: 'pl', nameZh: '波兰语', nameEn: 'Polish' },
  { code: 'sv', nameZh: '瑞典语', nameEn: 'Swedish' },
  { code: 'da', nameZh: '丹麦语', nameEn: 'Danish' },
  { code: 'fi', nameZh: '芬兰语', nameEn: 'Finnish' },
  { code: 'no', nameZh: '挪威语', nameEn: 'Norwegian' },
  { code: 'el', nameZh: '希腊语', nameEn: 'Greek' },
  { code: 'he', nameZh: '希伯来语', nameEn: 'Hebrew' },
  { code: 'uk', nameZh: '乌克兰语', nameEn: 'Ukrainian' },
  { code: 'cs', nameZh: '捷克语', nameEn: 'Czech' },
  { code: 'hu', nameZh: '匈牙利语', nameEn: 'Hungarian' },
  { code: 'ro', nameZh: '罗马尼亚语', nameEn: 'Romanian' }
]

/** Get the display name of a language code in the current app language. */
export function translateLangName(code: string, preferZh: boolean): string {
  for (let i = 0; i < TRANSLATE_LANGUAGES.length; i++) {
    if (TRANSLATE_LANGUAGES[i].code === code) {
      return preferZh ? TRANSLATE_LANGUAGES[i].nameZh : TRANSLATE_LANGUAGES[i].nameEn
    }
  }
  return code
}
