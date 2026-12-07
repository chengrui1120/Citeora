import { common } from '@kit.AbilityKit'
import { TranslateServiceDef, TranslateTask, TranslateExecContext, TRANSLATE_LANG_AUTO, translateLangName } from './TranslateTypes'
import { LlmService, LlmMessage, CancelRef } from '../llm/LlmService'
import { PreferencesUtil } from '../../utils/PreferencesUtil'
import { I18nUtil } from '../../utils/I18nUtil'

/**
 * LLM-backed translation service ("llm").
 *
 * Reuses the app's configured AI endpoint (LlmService) — read-only, no extra
 * key. Streams the answer through ctx.onPartial so the result dialog renders
 * progressively, exactly like the plugin's GPT services.
 */

/** Default academic translation prompt (ported from the plugin's chatGPT.prompt pref). */
const LLM_TRANSLATE_PROMPT: string =
  'As an academic expert with specialized knowledge in various fields, please provide a ' +
  'proficient and precise translation from ${langFrom} to ${langTo} of the academic text ' +
  'enclosed in 🔤. It is crucial to maintaining the original phrase or sentence and ensure ' +
  'accuracy while utilizing the appropriate language. The text is as follows:  🔤 ' +
  '${sourceText} 🔤  Please provide the translated result without any additional explanation ' +
  'and remove 🔤.'

const LLM_MAX_TOKENS: number = 2048

function llmLangName(code: string): string {
  if (code === TRANSLATE_LANG_AUTO) {
    return PreferencesUtil.getAppLanguage() === 'zh-Hans' ? '自动检测的语言' : 'the auto-detected language'
  }
  return translateLangName(code, PreferencesUtil.getAppLanguage() === 'zh-Hans')
}

async function llmTranslate(task: TranslateTask, ctx: TranslateExecContext): Promise<void> {
  // US5 toggle (change 4, SC-010): AI disabled -> fail fast with a readable,
  // localized message BEFORE the config check, so no LLM request is ever
  // issued. Thrown here (not in TranslateManager) so the existing candidate
  // fallback chain still applies: non-LLM candidates continue to run, and
  // when none succeed the panel error area shows this message.
  if (!PreferencesUtil.getAiEnabled()) {
    const appCtx: common.UIAbilityContext | undefined =
      AppStorage.get<common.UIAbilityContext>('abilityContext')
    const msg: string = appCtx !== undefined
      ? I18nUtil.getString(appCtx, $r('app.string.translate_error_ai_disabled').id)
      : ''
    throw new Error(msg.length > 0 ? msg : 'AI 功能已停用，请在 设置 → AI 配置 中开启')
  }
  if (!LlmService.isConfigured()) {
    throw new Error('尚未配置 AI 服务，请先在设置中配置 AI 服务')
  }
  const langFrom: string = llmLangName(task.langfrom)
  const langTo: string = llmLangName(task.langto)
  const prompt: string = LLM_TRANSLATE_PROMPT
    .replace('${langFrom}', langFrom)
    .replace('${langTo}', langTo)
    .replace('${sourceText}', task.raw)
  const messages: Array<LlmMessage> = [{ role: 'user', content: prompt }]
  // onPartial always receives the full accumulated snapshot (same contract as
  // the chunked free services), so the dialog can simply replace its text.
  let acc: string = ''
  const answer: string = await LlmService.chatStream(
    messages,
    LLM_MAX_TOKENS,
    (delta: string): void => {
      if (delta.length > 0) {
        acc += delta
        ctx.onPartial(acc)
      }
    },
    { taskKind: 'translate' }
  )
  task.result = answer.trim()
}

/** LLM service definition (reuses the AI configuration). */
export const LLM_TRANSLATE_SERVICE: TranslateServiceDef = {
  id: 'llm',
  nameKey: 'translate_service_llm',
  requiresSecret: false,
  secretPlaceholderKey: '',
  secretFormatHint: '',
  category: 'llm',
  translate: llmTranslate
}
