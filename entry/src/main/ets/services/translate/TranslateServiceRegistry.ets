import { TranslateServiceDef } from './TranslateTypes'
import { FREE_TRANSLATE_SERVICES } from './TranslateServicesFree'
import { KEYED_TRANSLATE_SERVICES } from './TranslateServicesKeyed'
import { SIGNED_TRANSLATE_SERVICES } from './TranslateServicesSigned'
import { LLM_TRANSLATE_SERVICE } from './TranslateServiceLlm'

/**
 * Registry of all 26 translation services (25 translate services + the LLM
 * service), assembled from the four port groups.
 */
export class TranslateServiceRegistry {
  private static services: Array<TranslateServiceDef> = []
  private static byId: Map<string, TranslateServiceDef> = new Map()
  private static initialized: boolean = false

  private static ensureInit(): void {
    if (TranslateServiceRegistry.initialized) {
      return
    }
    const all: Array<TranslateServiceDef> = []
    for (const svc of FREE_TRANSLATE_SERVICES) {
      all.push(svc)
    }
    for (const svc of KEYED_TRANSLATE_SERVICES) {
      all.push(svc)
    }
    for (const svc of SIGNED_TRANSLATE_SERVICES) {
      all.push(svc)
    }
    all.push(LLM_TRANSLATE_SERVICE)
    for (const svc of all) {
      TranslateServiceRegistry.byId.set(svc.id, svc)
    }
    TranslateServiceRegistry.services = all
    TranslateServiceRegistry.initialized = true
  }

  /** All registered services (stable order: free -> keyed -> signed -> llm). */
  static getAllServices(): Array<TranslateServiceDef> {
    TranslateServiceRegistry.ensureInit()
    return TranslateServiceRegistry.services
  }

  /** Service definition by id (null when unknown). */
  static getServiceById(id: string): TranslateServiceDef | null {
    TranslateServiceRegistry.ensureInit()
    return TranslateServiceRegistry.byId.get(id) ?? null
  }

  /** True when the id is a known service. */
  static hasService(id: string): boolean {
    return TranslateServiceRegistry.getServiceById(id) !== null
  }
}
