import { resourceManager } from '@kit.LocalizationKit'

export class I18nUtil {
  static getString(context: Context, resId: number): string {
    if (resId <= 0) return ''
    try {
      return context.resourceManager.getStringSync(resId)
    } catch (_e) {
      return ''
    }
  }

  static format(context: Context, resId: number, ...args: string[]): string {
    if (resId <= 0) return ''
    let template: string = ''
    try {
      template = context.resourceManager.getStringSync(resId)
    } catch (_e) {
      return ''
    }
    let result: string = template
    for (const arg of args) {
      result = result.replace('%s', arg)
    }
    return result
  }

  static resId(res: Resource): number {
    return res.id
  }

  /**
   * Resolve a string resource by its bare resource name (e.g.
   * 'translate_service_google'). Used when the key is data-driven (service
   * nameKey / secretPlaceholderKey) and a literal $r() is impossible.
   */
  static getStringByName(context: Context, resName: string): string {
    if (resName.length === 0) return ''
    try {
      return context.resourceManager.getStringByNameSync(resName)
    } catch (_e) {
      return ''
    }
  }
}
