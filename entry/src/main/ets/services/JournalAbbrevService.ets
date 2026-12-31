/**
 * JournalAbbrevService — Enhanced journal title abbreviation lookup service.
 *
 * Four-level lookup:
 *   1. Custom dictionary (user-added entries)
 *   2. Built-in dictionary (rawfile JSON — 700+ core journals)
 *   3. ISO 4 word-by-word abbreviation rules (LTWA core subset)
 *   4. Online API fallback (Crossref + NLM E-utilities, async only)
 *
 * Features:
 *   - Full title → abbreviation (resolve)
 *   - Abbreviation → full title (resolveReverse)
 *   - ISO 4 LTWA word-by-word abbreviation for unknown journals
 *   - Fuzzy matching (ignore punctuation / case)
 *   - Chinese journal names not abbreviated
 *   - Online API with 7-day cache
 *   - Custom dictionary support
 *
 * Usage:
 *   // First use loads the bundled dictionary.
 *   const abbr = JournalAbbrevService.lookupOrOriginal('Nature Medicine')
 *   // → 'Nat. Med.'
 *   const full = JournalAbbrevService.resolveReverse('Nat. Med.')
 *   // → 'Nature Medicine'
 *   const iso4 = JournalAbbrevService.resolve('Some Obscure Journal of Computing')
 *   // → 'Some Obscure J. Comput.'
 */
import { util } from '@kit.ArkTS'
import { HttpClient } from './HttpClient'
import { hilog } from '@kit.PerformanceAnalysisKit'
import { common } from '@kit.AbilityKit'

const DOMAIN: number = 0xA000
const TAG: string = 'JournalAbbrev'

/** Online API query result cache entry */
class OnlineCacheEntry {
  abbreviation: string = ''
  fullTitle: string = ''
  source: string = ''  // 'crossref' | 'nlm' | 'manual'
  timestamp: number = 0
}

export class JournalAbbrevService {
  // ── Dictionaries ──────────────────────────────────────

  /** Full title → abbreviation (from rawfile + custom) */
  private static fullToAbbr: Map<string, string> = new Map()
  /** Abbreviation → full title (reverse index) */
  private static abbrToFull: Map<string, string> = new Map()
  /** Custom dictionary (user-added) */
  private static customDict: Map<string, string> = new Map()

  // ── ISO 4 LTWA word abbreviations ─────────────────────

  /** Word → ISO 4 abbreviation (lowercase key) */
  private static wordAbbrevs: Map<string, string> = new Map()
  /** Title stop words (deleted, not abbreviated) */
  private static stopWords: string[] = [
    'a', 'an', 'the', 'of', 'and', 'or', 'in', 'on', 'for',
    'to', 'with', 'at', 'by', 'from', 'as', 'is'
  ]

  // ── State ─────────────────────────────────────────────

  private static loaded: boolean = false
  private static wordAbbrevsBuilt: boolean = false
  /** Online query result cache (7-day TTL) */
  private static onlineCache: Map<string, OnlineCacheEntry> = new Map()
  private static readonly CACHE_TTL: number = 7 * 24 * 60 * 60 * 1000

  // ═══════════════════════════════════════════════════════
  //  Initialization
  // ═══════════════════════════════════════════════════════

  /**
   * Initialize the abbreviation database from rawfile.
   * Optional explicit preload. Normal startup relies on first lookup.
   */
  static init(): void {
    if (JournalAbbrevService.loaded) {
      return
    }
    JournalAbbrevService.loadFromRawFile()
    JournalAbbrevService.buildWordAbbreviations()
  }

  // ═══════════════════════════════════════════════════════
  //  Public API — Backward-compatible
  // ═══════════════════════════════════════════════════════

  /**
   * Look up abbreviation for a journal title.
   * Returns the standard abbreviation if found, or empty string if not.
   * Backward-compatible with existing callers.
   */
  static lookup(journalTitle: string): string {
    if (journalTitle.length === 0) {
      return ''
    }
    JournalAbbrevService.ensureLoaded()
    const normalizedKey: string = JournalAbbrevService.normalizeKey(journalTitle)

    // 1. Custom dictionary
    const custom: string | undefined = JournalAbbrevService.customDict.get(normalizedKey)
    if (custom !== undefined) {
      return custom
    }

    // 2. Built-in dictionary exact match
    const exact: string | undefined = JournalAbbrevService.fullToAbbr.get(normalizedKey)
    if (exact !== undefined) {
      return exact
    }

    // 3. Fuzzy match (ignore punctuation)
    const strippedKey: string = JournalAbbrevService.stripPunctuation(normalizedKey)
    const keys: string[] = Array.from(JournalAbbrevService.fullToAbbr.keys())
    for (let i: number = 0; i < keys.length; i++) {
      if (JournalAbbrevService.stripPunctuation(keys[i]) === strippedKey) {
        return JournalAbbrevService.fullToAbbr.get(keys[i]) as string
      }
    }

    // Not found
    return ''
  }

  /**
   * Look up abbreviation with fallback to original title.
   * Backward-compatible — existing CitationService calls this.
   */
  static lookupOrOriginal(journalTitle: string): string {
    const abbrev: string = JournalAbbrevService.lookup(journalTitle)
    if (abbrev.length > 0) {
      return abbrev
    }
    return journalTitle
  }

  // ═══════════════════════════════════════════════════════
  //  Public API — Enhanced resolve (with ISO 4 fallback)
  // ═══════════════════════════════════════════════════════

  /**
   * Resolve full journal name → abbreviation.
   *
   * Lookup order:
   *   1. Custom dictionary
   *   2. Built-in dictionary (exact match)
   *   3. Built-in dictionary (fuzzy match)
   *   4. ISO 4 word-by-word abbreviation
   *   5. Return original name unchanged
   *
   * Chinese journal names are never abbreviated.
   */
  static resolve(journalName: string): string {
    if (journalName.length === 0) {
      return ''
    }
    // Chinese journals — don't abbreviate
    if (JournalAbbrevService.hasChinese(journalName)) {
      return journalName
    }

    JournalAbbrevService.ensureLoaded()

    // 1-3. Dictionary lookup (same as lookup())
    const dictResult: string = JournalAbbrevService.lookup(journalName)
    if (dictResult.length > 0) {
      return dictResult
    }

    // 4. ISO 4 word-by-word abbreviation
    const abbreviated: string = JournalAbbrevService.abbreviateByISO4(journalName)
    if (abbreviated.length > 0 && abbreviated !== journalName) {
      return abbreviated
    }

    // 5. Return original
    return journalName
  }

  /**
   * Reverse lookup: abbreviation → full title.
   */
  static resolveReverse(abbr: string): string {
    if (abbr.length === 0) {
      return ''
    }
    JournalAbbrevService.ensureLoaded()
    const normalizedKey: string = JournalAbbrevService.normalizeKey(abbr)

    // Custom dictionary
    const customKeys: string[] = Array.from(JournalAbbrevService.customDict.keys())
    for (let i: number = 0; i < customKeys.length; i++) {
      const customAbbr: string = JournalAbbrevService.customDict.get(customKeys[i]) as string
      if (JournalAbbrevService.normalizeKey(customAbbr) === normalizedKey) {
        return customKeys[i]
      }
    }

    // Built-in reverse index
    const full: string | undefined = JournalAbbrevService.abbrToFull.get(normalizedKey)
    if (full !== undefined) {
      return full
    }

    // Fuzzy match
    const strippedKey: string = JournalAbbrevService.stripPunctuation(normalizedKey)
    const abbrKeys: string[] = Array.from(JournalAbbrevService.abbrToFull.keys())
    for (let i: number = 0; i < abbrKeys.length; i++) {
      if (JournalAbbrevService.stripPunctuation(abbrKeys[i]) === strippedKey) {
        return JournalAbbrevService.abbrToFull.get(abbrKeys[i]) as string
      }
    }

    return abbr
  }

  /**
   * Check if a journal name has a known abbreviation.
   */
  static hasAbbreviation(journalName: string): boolean {
    if (journalName.length === 0) {
      return false
    }
    if (JournalAbbrevService.hasChinese(journalName)) {
      return false
    }
    const result: string = JournalAbbrevService.resolve(journalName)
    return result !== journalName
  }

  // ═══════════════════════════════════════════════════════
  //  Public API — Async resolve (with online API fallback)
  // ═══════════════════════════════════════════════════════

  /**
   * Async resolve: full journal name → abbreviation.
   *
   * Lookup order:
   *   1. Online cache (7-day TTL)
   *   2. Local resolve() (dictionary + ISO 4)
   *   3. Crossref API (by journal name)
   *   4. NLM Catalog E-utilities
   *   5. Return ISO 4 / original
   */
  static async resolveAsync(journalName: string): Promise<string> {
    if (journalName.length === 0) {
      return ''
    }
    if (JournalAbbrevService.hasChinese(journalName)) {
      return journalName
    }

    // 1. Check online cache
    const cacheKey: string = JournalAbbrevService.normalizeKey(journalName)
    const cached: OnlineCacheEntry | undefined = JournalAbbrevService.onlineCache.get(cacheKey)
    if (cached !== undefined) {
      if (Date.now() - cached.timestamp < JournalAbbrevService.CACHE_TTL) {
        return cached.abbreviation
      }
      // Expired — remove
      JournalAbbrevService.onlineCache.delete(cacheKey)
    }

    // 2. Local lookup
    const localResult: string = JournalAbbrevService.resolve(journalName)
    if (localResult !== journalName) {
      // Local hit — cache it
      const entry: OnlineCacheEntry = new OnlineCacheEntry()
      entry.abbreviation = localResult
      entry.fullTitle = journalName
      entry.source = 'manual'
      entry.timestamp = Date.now()
      JournalAbbrevService.onlineCache.set(cacheKey, entry)
      return localResult
    }

    // 3. Crossref API
    try {
      const crossrefResult: string = await JournalAbbrevService.queryCrossrefByName(journalName)
      if (crossrefResult.length > 0) {
        const entry: OnlineCacheEntry = new OnlineCacheEntry()
        entry.abbreviation = crossrefResult
        entry.fullTitle = journalName
        entry.source = 'crossref'
        entry.timestamp = Date.now()
        JournalAbbrevService.onlineCache.set(cacheKey, entry)
        // Also write to local maps for next sync lookup
        JournalAbbrevService.fullToAbbr.set(cacheKey, crossrefResult)
        JournalAbbrevService.abbrToFull.set(
          JournalAbbrevService.normalizeKey(crossrefResult), journalName)
        return crossrefResult
      }
    } catch (_e) {
      hilog.warn(DOMAIN, TAG, 'Crossref lookup failed')
    }

    // 4. NLM Catalog E-utilities
    try {
      const nlmResult: string = await JournalAbbrevService.queryNLMByName(journalName)
      if (nlmResult.length > 0) {
        const entry: OnlineCacheEntry = new OnlineCacheEntry()
        entry.abbreviation = nlmResult
        entry.fullTitle = journalName
        entry.source = 'nlm'
        entry.timestamp = Date.now()
        JournalAbbrevService.onlineCache.set(cacheKey, entry)
        JournalAbbrevService.fullToAbbr.set(cacheKey, nlmResult)
        JournalAbbrevService.abbrToFull.set(
          JournalAbbrevService.normalizeKey(nlmResult), journalName)
        return nlmResult
      }
    } catch (_e) {
      hilog.warn(DOMAIN, TAG, 'NLM lookup failed')
    }

    // 5. Return local result (ISO 4 or original)
    return localResult
  }

  /**
   * Query Crossref by ISSN for abbreviation.
   * Returns empty string on failure.
   */
  static async resolveByISSN(issn: string): Promise<string> {
    if (issn.length === 0) {
      return ''
    }
    try {
      const url: string = `https://api.crossref.org/journals/${encodeURIComponent(issn)}`
      const result: string = await JournalAbbrevService.httpGet(url)
      if (result.length === 0) {
        return ''
      }
      // Extract short-title from JSON using regex (avoid JSON.parse on dynamic data)
      const shortTitleMatch: RegExpMatchArray | null = result.match(/"short-title"\s*:\s*\[\s*"([^"]+)"/)
      if (shortTitleMatch !== null && shortTitleMatch.length > 1) {
        return shortTitleMatch[1]
      }
      // Fallback: extract title and apply ISO 4
      const titleMatch: RegExpMatchArray | null = result.match(/"title"\s*:\s*\[\s*"([^"]+)"/)
      if (titleMatch !== null && titleMatch.length > 1) {
        return JournalAbbrevService.resolve(titleMatch[1])
      }
    } catch (_e) {
      hilog.warn(DOMAIN, TAG, `ISSN lookup failed for ${issn}`)
    }
    return ''
  }

  // ═══════════════════════════════════════════════════════
  //  Public API — Custom dictionary
  // ═══════════════════════════════════════════════════════

  /**
   * Add a custom dictionary entry.
   */
  static addCustom(full: string, abbr: string): void {
    JournalAbbrevService.ensureLoaded()
    const normalizedFull: string = JournalAbbrevService.normalizeKey(full)
    JournalAbbrevService.customDict.set(normalizedFull, abbr)
    JournalAbbrevService.abbrToFull.set(JournalAbbrevService.normalizeKey(abbr), full)
  }

  // ═══════════════════════════════════════════════════════
  //  Public API — Info
  // ═══════════════════════════════════════════════════════

  static isLoaded(): boolean {
    return JournalAbbrevService.loaded
  }

  static size(): number {
    return JournalAbbrevService.fullToAbbr.size
  }

  static reset(): void {
    JournalAbbrevService.fullToAbbr = new Map()
    JournalAbbrevService.abbrToFull = new Map()
    JournalAbbrevService.customDict = new Map()
    JournalAbbrevService.onlineCache = new Map()
    JournalAbbrevService.loaded = false
  }

  /**
   * Clean expired online cache entries.
   */
  static cleanExpiredCache(): void {
    const now: number = Date.now()
    const cacheKeys: string[] = Array.from(JournalAbbrevService.onlineCache.keys())
    for (let i: number = 0; i < cacheKeys.length; i++) {
      const entry: OnlineCacheEntry | undefined = JournalAbbrevService.onlineCache.get(cacheKeys[i])
      if (entry !== undefined && now - entry.timestamp > JournalAbbrevService.CACHE_TTL) {
        JournalAbbrevService.onlineCache.delete(cacheKeys[i])
      }
    }
  }

  // ═══════════════════════════════════════════════════════
  //  Private — Initialization
  // ═══════════════════════════════════════════════════════

  private static ensureLoaded(): void {
    if (!JournalAbbrevService.loaded) {
      JournalAbbrevService.loadFromRawFile()
    }
    if (!JournalAbbrevService.wordAbbrevsBuilt) {
      JournalAbbrevService.buildWordAbbreviations()
    }
  }

  private static loadFromRawFile(): void {
    try {
      const context: common.UIAbilityContext | undefined =
        AppStorage.get<common.UIAbilityContext>('abilityContext') ?? AppStorage.get<common.UIAbilityContext>('context')
      if (context === undefined || context === null) {
        hilog.warn(DOMAIN, TAG, 'No context available for loading journal abbreviations')
        return
      }

      const rawContent: Uint8Array =
        context.resourceManager.getRawFileContentSync('journal_abbreviations.json')
      const decoder: util.TextDecoder = util.TextDecoder.create('utf-8')
      const jsonStr: string = decoder.decodeToString(rawContent)

      // Parse JSON — use parseSimpleJson to avoid dynamic JSON.parse issues
      const jsonObj: Record<string, Object> = JSON.parse(jsonStr) as Record<string, Object>
      const abbreviationsObj: Object | undefined = jsonObj['abbreviations']
      if (abbreviationsObj === undefined || abbreviationsObj === null) {
        hilog.warn(DOMAIN, TAG, 'No "abbreviations" key found in journal_abbreviations.json')
        return
      }

      const abbrevRecord: Record<string, string> = abbreviationsObj as Record<string, string>
      const keys: string[] = Object.keys(abbrevRecord)
      for (let i: number = 0; i < keys.length; i++) {
        const fullTitle: string = keys[i]
        const abbreviation: string = abbrevRecord[fullTitle]
        const lowerKey: string = fullTitle.toLowerCase()
        JournalAbbrevService.fullToAbbr.set(lowerKey, abbreviation)
        JournalAbbrevService.abbrToFull.set(
          JournalAbbrevService.normalizeKey(abbreviation), fullTitle)
      }

      JournalAbbrevService.loaded = true
      hilog.info(DOMAIN, TAG, `Loaded ${JournalAbbrevService.fullToAbbr.size} journal abbreviations`)
    } catch (e) {
      hilog.error(DOMAIN, TAG, `Failed to load journal abbreviations: ${(e as Error).message}`)
    }
  }

  /**
   * Build ISO 4 LTWA word abbreviation map.
   * This is used when the full journal name is not in the dictionary.
   */
  private static buildWordAbbreviations(): void {
    if (JournalAbbrevService.wordAbbrevsBuilt) {
      return
    }

    const w: Map<string, string> = JournalAbbrevService.wordAbbrevs

    // ── General words ────────────────────────────────────
    w.set('abstracts', 'Abstr.')
    w.set('academy', 'Acad.')
    w.set('account', 'Account.')
    w.set('accounts', 'Accts.')
    w.set('advances', 'Adv.')
    w.set('advanced', 'Adv.')
    w.set('agricultural', 'Agric.')
    w.set('agriculture', 'Agric.')
    w.set('american', 'Am.')
    w.set('analysis', 'Anal.')
    w.set('analytical', 'Anal.')
    w.set('anatomy', 'Anat.')
    w.set('annual', 'Annu.')
    w.set('annals', 'Ann.')
    w.set('anthropology', 'Anthropol.')
    w.set('applied', 'Appl.')
    w.set('archives', 'Arch.')
    w.set('atmospheric', 'Atmos.')
    w.set('atomic', 'At.')
    w.set('bacteriology', 'Bacteriol.')
    w.set('bibliography', 'Bibliogr.')
    w.set('biochemistry', 'Biochem.')
    w.set('biochimica', 'Biochim.')
    w.set('biological', 'Biol.')
    w.set('biology', 'Biol.')
    w.set('biomedicine', 'Biomed.')
    w.set('biometrics', 'Biom.')
    w.set('biophysical', 'Biophys.')
    w.set('biophysics', 'Biophys.')
    w.set('botanical', 'Bot.')
    w.set('botany', 'Bot.')
    w.set('british', 'Br.')
    w.set('building', 'Build.')
    w.set('bulletin', 'Bull.')
    w.set('cardiology', 'Cardiol.')
    w.set('catalysis', 'Catal.')
    w.set('cellular', 'Cell.')
    w.set('ceramic', 'Ceram.')
    w.set('ceramics', 'Ceram.')
    w.set('chemical', 'Chem.')
    w.set('chemistry', 'Chem.')
    w.set('circulation', 'Circ.')
    w.set('civil', 'Civ.')
    w.set('classification', 'Classif.')
    w.set('clinical', 'Clin.')
    w.set('cognitive', 'Cogn.')
    w.set('communication', 'Commun.')
    w.set('communications', 'Commun.')
    w.set('computation', 'Comput.')
    w.set('computational', 'Comput.')
    w.set('computer', 'Comput.')
    w.set('computers', 'Comput.')
    w.set('computing', 'Comput.')
    w.set('conference', 'Conf.')
    w.set('congress', 'Congr.')
    w.set('contemporary', 'Contemp.')
    w.set('controversies', 'Controv.')
    w.set('crystal', 'Cryst.')
    w.set('crystals', 'Cryst.')
    w.set('current', 'Curr.')
    w.set('dairy', 'Dairy')
    w.set('data', 'Data')
    w.set('dental', 'Dent.')
    w.set('dentistry', 'Dent.')
    w.set('design', 'Des.')
    w.set('developments', 'Dev.')
    w.set('developmental', 'Dev.')
    w.set('development', 'Dev.')
    w.set('diagnosis', 'Diagn.')
    w.set('diagnostic', 'Diagn.')
    w.set('differential', 'Differ.')
    w.set('diseases', 'Dis.')
    w.set('dynamics', 'Dyn.')
    w.set('ecology', 'Ecol.')
    w.set('econometric', 'Econ.')
    w.set('economic', 'Econ.')
    w.set('economics', 'Econ.')
    w.set('education', 'Educ.')
    w.set('electric', 'Electr.')
    w.set('electrical', 'Electr.')
    w.set('electroanalysis', 'Electroanal.')
    w.set('electrochemistry', 'Electrochem.')
    w.set('electronics', 'Electron.')
    w.set('emergency', 'Emerg.')
    w.set('endocrine', 'Endocr.')
    w.set('endocrinology', 'Endocrinol.')
    w.set('endoscopy', 'Endosc.')
    w.set('engineering', 'Eng.')
    w.set('environment', 'Environ.')
    w.set('environmental', 'Environ.')
    w.set('enzymology', 'Enzymol.')
    w.set('epidemiology', 'Epidemiol.')
    w.set('ethics', 'Ethics')
    w.set('european', 'Eur.')
    w.set('evaluation', 'Eval.')
    w.set('evolution', 'Evol.')
    w.set('experimental', 'Exp.')
    w.set('experiments', 'Exp.')
    w.set('faculty', 'Fac.')
    w.set('forecasting', 'Forecast.')
    w.set('forest', 'For.')
    w.set('forestry', 'For.')
    w.set('foundations', 'Found.')
    w.set('function', 'Funct.')
    w.set('functional', 'Funct.')
    w.set('gastroenterology', 'Gastroenterol.')
    w.set('general', 'Gen.')
    w.set('genetics', 'Genet.')
    w.set('genomics', 'Genomics')
    w.set('geography', 'Geogr.')
    w.set('geology', 'Geol.')
    w.set('geometry', 'Geom.')
    w.set('geophysics', 'Geophys.')
    w.set('geosciences', 'Geosci.')
    w.set('global', 'Glob.')
    w.set('government', 'Gov.')
    w.set('hazardous', 'Hazard.')
    w.set('health', 'Health')
    w.set('heart', 'Heart')
    w.set('hematology', 'Hematol.')
    w.set('high', 'High')
    w.set('history', 'Hist.')
    w.set('horticulture', 'Hortic.')
    w.set('human', 'Hum.')
    w.set('humanities', 'Hum.')
    w.set('hygiene', 'Hyg.')
    w.set('imaging', 'Imaging')
    w.set('immunity', 'Immun.')
    w.set('immunology', 'Immunol.')
    w.set('indian', 'Indian')
    w.set('industry', 'Ind.')
    w.set('industrial', 'Ind.')
    w.set('infectious', 'Infect.')
    w.set('infection', 'Infect.')
    w.set('information', 'Inf.')
    w.set('inorganic', 'Inorg.')
    w.set('instruments', 'Instrum.')
    w.set('international', 'Int.')
    w.set('investigation', 'Invest.')
    w.set('investigative', 'Invest.')
    w.set('japanese', 'Jpn.')
    w.set('journal', 'J.')
    w.set('land', 'Land')
    w.set('language', 'Lang.')
    w.set('linguistics', 'Linguist.')
    w.set('liquid', 'Liq.')
    w.set('liquids', 'Liq.')
    w.set('literary', 'Lit.')
    w.set('literature', 'Lit.')
    w.set('machine', 'Mach.')
    w.set('machines', 'Mach.')
    w.set('magnetic', 'Magn.')
    w.set('magnetism', 'Magn.')
    w.set('management', 'Manage.')
    w.set('materials', 'Mater.')
    w.set('mathematical', 'Math.')
    w.set('mathematics', 'Math.')
    w.set('mechanical', 'Mech.')
    w.set('mechanics', 'Mech.')
    w.set('medical', 'Med.')
    w.set('medicine', 'Med.')
    w.set('medicinal', 'Med.')
    w.set('membrane', 'Membr.')
    w.set('membranes', 'Membr.')
    w.set('metabolism', 'Metab.')
    w.set('metabolic', 'Metab.')
    w.set('metal', 'Met.')
    w.set('metals', 'Met.')
    w.set('meteorology', 'Meteorol.')
    w.set('method', 'Methods')
    w.set('methods', 'Methods')
    w.set('methodology', 'Methodol.')
    w.set('microbiology', 'Microbiol.')
    w.set('microscopical', 'Microsc.')
    w.set('microscopy', 'Microsc.')
    w.set('mineral', 'Miner.')
    w.set('mineralogy', 'Mineral.')
    w.set('minerals', 'Miner.')
    w.set('modeling', 'Model.')
    w.set('molecular', 'Mol.')
    w.set('monographs', 'Monogr.')
    w.set('monthly', 'Mon.')
    w.set('morphology', 'Morphol.')
    w.set('nanotechnology', 'Nanotechnol.')
    w.set('national', 'Natl.')
    w.set('natural', 'Nat.')
    w.set('nature', 'Nature')
    w.set('nephrology', 'Nephrol.')
    w.set('netherlands', 'Neth.')
    w.set('network', 'Netw.')
    w.set('networks', 'Netw.')
    w.set('neural', 'Neural')
    w.set('neurobiology', 'Neurobiol.')
    w.set('neurochemistry', 'Neurochem.')
    w.set('neurology', 'Neurol.')
    w.set('neuroscience', 'Neurosci.')
    w.set('nuclear', 'Nucl.')
    w.set('numerical', 'Numer.')
    w.set('nursing', 'Nurs.')
    w.set('nutrition', 'Nutr.')
    w.set('nutritional', 'Nutr.')
    w.set('obstetric', 'Obstet.')
    w.set('obstetrics', 'Obstet.')
    w.set('ocean', 'Ocean')
    w.set('oceanography', 'Oceanogr.')
    w.set('oncology', 'Oncol.')
    w.set('online', 'Online')
    w.set('operational', 'Oper.')
    w.set('operations', 'Oper.')
    w.set('ophthalmology', 'Ophthalmol.')
    w.set('optical', 'Opt.')
    w.set('optics', 'Opt.')
    w.set('optimization', 'Optim.')
    w.set('organic', 'Org.')
    w.set('organometallics', 'Organometallics')
    w.set('otorhinolaryngology', 'Otorhinolaryngol.')
    w.set('paediatric', 'Paediatr.')
    w.set('pain', 'Pain')
    w.set('palaeontology', 'Palaeontol.')
    w.set('paleontology', 'Paleontol.')
    w.set('parasitology', 'Parasitol.')
    w.set('pathology', 'Pathol.')
    w.set('pediatric', 'Pediatr.')
    w.set('pediatrics', 'Pediatr.')
    w.set('periodontology', 'Periodontol.')
    w.set('petroleum', 'Petrol.')
    w.set('pharmaceutical', 'Pharm.')
    w.set('pharmaceuticals', 'Pharm.')
    w.set('pharmacology', 'Pharmacol.')
    w.set('philosophical', 'Philos.')
    w.set('philosophy', 'Philos.')
    w.set('photonic', 'Photon.')
    w.set('photonics', 'Photonics')
    w.set('physical', 'Phys.')
    w.set('physics', 'Phys.')
    w.set('physiological', 'Physiol.')
    w.set('physiology', 'Physiol.')
    w.set('plant', 'Plant')
    w.set('plants', 'Plants')
    w.set('plasma', 'Plasma')
    w.set('plastics', 'Plast.')
    w.set('polymer', 'Polym.')
    w.set('polymers', 'Polym.')
    w.set('pollution', 'Pollut.')
    w.set('population', 'Popul.')
    w.set('power', 'Power')
    w.set('practice', 'Pract.')
    w.set('preventive', 'Prev.')
    w.set('proceedings', 'Proc.')
    w.set('processing', 'Process.')
    w.set('production', 'Prod.')
    w.set('professional', 'Prof.')
    w.set('progress', 'Prog.')
    w.set('psychiatry', 'Psychiatry')
    w.set('psychological', 'Psychol.')
    w.set('psychology', 'Psychol.')
    w.set('public', 'Public')
    w.set('quality', 'Qual.')
    w.set('quarterly', 'Q.')
    w.set('radiation', 'Radiat.')
    w.set('radioanalytical', 'Radioanal.')
    w.set('radiography', 'Radiogr.')
    w.set('radiology', 'Radiol.')
    w.set('reactions', 'React.')
    w.set('recognition', 'Recognit.')
    w.set('recommendations', 'Recomm.')
    w.set('records', 'Rec.')
    w.set('regional', 'Reg.')
    w.set('registries', 'Regist.')
    w.set('rehabilitation', 'Rehabil.')
    w.set('reliability', 'Reliab.')
    w.set('renewable', 'Renew.')
    w.set('reports', 'Rep.')
    w.set('reproductive', 'Reprod.')
    w.set('research', 'Res.')
    w.set('resources', 'Resour.')
    w.set('respiratory', 'Respir.')
    w.set('review', 'Rev.')
    w.set('reviews', 'Rev.')
    w.set('rheumatology', 'Rheumatol.')
    w.set('risk', 'Risk')
    w.set('robotics', 'Robot.')
    w.set('robot', 'Robot.')
    w.set('royal', 'R.')
    w.set('science', 'Sci.')
    w.set('sciences', 'Sci.')
    w.set('scientific', 'Sci.')
    w.set('scripta', 'Scr.')
    w.set('sediment', 'Sediment.')
    w.set('sedimentology', 'Sedimentol.')
    w.set('sensors', 'Sens.')
    w.set('series', 'Ser.')
    w.set('service', 'Serv.')
    w.set('services', 'Serv.')
    w.set('signal', 'Signal')
    w.set('signals', 'Signal')
    w.set('spectroscopy', 'Spectrosc.')
    w.set('speech', 'Speech')
    w.set('standard', 'Stand.')
    w.set('standards', 'Stand.')
    w.set('statistical', 'Stat.')
    w.set('statistics', 'Stat.')
    w.set('strategic', 'Strateg.')
    w.set('strategy', 'Strateg.')
    w.set('structural', 'Struct.')
    w.set('structure', 'Struct.')
    w.set('surgery', 'Surg.')
    w.set('surgical', 'Surg.')
    w.set('sustainable', 'Sustain.')
    w.set('symposium', 'Symp.')
    w.set('symposia', 'Symp.')
    w.set('synthesis', 'Synth.')
    w.set('synthetic', 'Synth.')
    w.set('system', 'Syst.')
    w.set('systems', 'Syst.')
    w.set('technical', 'Tech.')
    w.set('technology', 'Technol.')
    w.set('theoretical', 'Theor.')
    w.set('theory', 'Theor.')
    w.set('therapeutic', 'Ther.')
    w.set('therapeutics', 'Ther.')
    w.set('thermal', 'Therm.')
    w.set('thermodynamics', 'Thermodyn.')
    w.set('transactions', 'Trans.')
    w.set('translational', 'Transl.')
    w.set('transport', 'Transp.')
    w.set('transportation', 'Transp.')
    w.set('tropical', 'Trop.')
    w.set('tumor', 'Tumor')
    w.set('tumors', 'Tumors')
    w.set('ultrasonography', 'Ultrasonogr.')
    w.set('ultrasonics', 'Ultrason.')
    w.set('university', 'Univ.')
    w.set('urology', 'Urol.')
    w.set('vaccines', 'Vaccines')
    w.set('vascular', 'Vasc.')
    w.set('veterinary', 'Vet.')
    w.set('virology', 'Virol.')
    w.set('virtual', 'Virtual')
    w.set('visual', 'Vis.')
    w.set('water', 'Water')
    w.set('wireless', 'Wirel.')
    w.set('world', 'World')

    // ── Month names ──────────────────────────────────────
    w.set('january', 'Jan.')
    w.set('february', 'Feb.')
    w.set('march', 'Mar.')
    w.set('april', 'Apr.')
    w.set('may', 'May')
    w.set('june', 'Jun.')
    w.set('july', 'Jul.')
    w.set('august', 'Aug.')
    w.set('september', 'Sep.')
    w.set('october', 'Oct.')
    w.set('november', 'Nov.')
    w.set('december', 'Dec.')

    JournalAbbrevService.wordAbbrevsBuilt = true
  }

  // ═══════════════════════════════════════════════════════
  //  Private — ISO 4 abbreviation
  // ═══════════════════════════════════════════════════════

  /**
   * ISO 4 word-by-word abbreviation.
   *
   * Rules:
   *   1. Split journal name by spaces
   *   2. Look up each word in WORD_ABBREVIATIONS
   *   3. Hit → use abbreviation
   *   4. Miss → truncate to prefix + period (vowel-start: 5 chars, consonant: 4 chars)
   *   5. Stop words (of, and, the, etc.) → deleted
   *   6. Proper nouns (all caps or Capitalized) → kept as-is
   *   7. Numbers → kept as-is
   */
  private static abbreviateByISO4(journalName: string): string {
    // Clean special characters but keep & and -
    const cleaned: string = journalName
      .replace(/[:;,]/g, ' ')
      .replace(/\s+/g, ' ')
      .trim()

    const words: string[] = cleaned.split(' ')
    const abbreviatedWords: string[] = []

    for (let i: number = 0; i < words.length; i++) {
      const word: string = words[i]
      const lowerWord: string = word.toLowerCase()

      // Stop words → delete
      if (JournalAbbrevService.isStopWord(lowerWord)) {
        continue
      }

      // Lookup word abbreviation (try lowercase, then original, then capitalized)
      const abbr: string | undefined = JournalAbbrevService.wordAbbrevs.get(lowerWord)
        ?? JournalAbbrevService.wordAbbrevs.get(word)
        ?? JournalAbbrevService.wordAbbrevs.get(JournalAbbrevService.capitalize(word))
      if (abbr !== undefined && abbr !== null) {
        abbreviatedWords.push(abbr)
        continue
      }

      // Proper nouns (all uppercase or Capitalized-only) → keep as-is
      if (JournalAbbrevService.isProperNoun(word)) {
        abbreviatedWords.push(word)
        continue
      }

      // Numbers → keep as-is
      if (JournalAbbrevService.isNumeric(word)) {
        abbreviatedWords.push(word)
        continue
      }

      // ISO 4 default: truncate prefix + period
      const prefix: string = JournalAbbrevService.iso4Prefix(word)
      abbreviatedWords.push(prefix)
    }

    return abbreviatedWords.join(' ')
  }

  /**
   * ISO 4 prefix truncation: vowel-start → 5 chars, consonant → 4 chars.
   * Adds period at end.
   */
  private static iso4Prefix(word: string): string {
    if (word.length <= 4) {
      // Short words: keep as-is if already ends with period, else add period
      if (word.endsWith('.')) {
        return word
      }
      return word + '.'
    }
    const isVowelStart: boolean = 'aeiouAEIOU'.indexOf(word.charAt(0)) >= 0
    const len: number = isVowelStart ? 5 : 4
    const prefix: string = word.substring(0, Math.min(len, word.length))
    if (prefix.endsWith('.')) {
      return prefix
    }
    return prefix + '.'
  }

  // ═══════════════════════════════════════════════════════
  //  Private — Online API queries
  // ═══════════════════════════════════════════════════════

  /**
   * Query Crossref API by journal name.
   * Returns abbreviation string or empty string on failure.
   */
  private static async queryCrossrefByName(journalName: string): Promise<string> {
    const url: string =
      `https://api.crossref.org/journals?query=${encodeURIComponent(journalName)}&rows=3`
    const text: string = await JournalAbbrevService.httpGet(url)
    if (text.length === 0) {
      return ''
    }

    // Extract items from JSON using regex (avoid JSON.parse on dynamic data)
    // Pattern: "short-title":["Some Abbrev"]
    const shortTitleMatches: RegExpMatchArray | null = text.match(/"short-title"\s*:\s*\[\s*"([^"]+)"\s*\]/g)
    if (shortTitleMatches !== null && shortTitleMatches.length > 0) {
      // Extract the first short-title value
      const firstMatch: RegExpMatchArray | null = shortTitleMatches[0].match(/"([^"]+)"$/)
      if (firstMatch !== null && firstMatch.length > 1) {
        return firstMatch[1]
      }
    }

    // Fallback: extract title from first item and apply ISO 4
    // Pattern: "title":["Some Journal Title"]
    const titleMatches: RegExpMatchArray | null = text.match(/"title"\s*:\s*\[\s*"([^"]+)"\s*\]/g)
    if (titleMatches !== null && titleMatches.length > 0) {
      const firstTitle: RegExpMatchArray | null = titleMatches[0].match(/"([^"]+)"$/)
      if (firstTitle !== null && firstTitle.length > 1) {
        const title: string = firstTitle[1]
        if (JournalAbbrevService.fuzzyMatch(title, journalName)) {
          return JournalAbbrevService.resolve(title)
        }
      }
    }

    return ''
  }

  /**
   * Query NLM Catalog E-utilities.
   * Step 1: ESearch → get NLM ID
   * Step 2: ESummary → get titleAbbr (NLM official abbreviation)
   */
  private static async queryNLMByName(journalName: string): Promise<string> {
    // Step 1: ESearch
    const searchUrl: string =
      `https://eutils.ncbi.nlm.nih.gov/entrez/eutils/esearch.fcgi?db=nlmcatalog&term=${encodeURIComponent(journalName)}[TA]&retmode=json&retmax=3`
    const searchText: string = await JournalAbbrevService.httpGet(searchUrl)
    if (searchText.length === 0) {
      return ''
    }

    // Extract first ID from idlist: "idlist":["123456"]
    const idMatch: RegExpMatchArray | null = searchText.match(/"idlist"\s*:\s*\[\s*"(\d+)"/)
    if (idMatch === null || idMatch.length < 2) {
      return ''
    }
    const nlmId: string = idMatch[1]

    // Step 2: ESummary
    const summaryUrl: string =
      `https://eutils.ncbi.nlm.nih.gov/entrez/eutils/esummary.fcgi?db=nlmcatalog&id=${nlmId}&retmode=json`
    const summaryText: string = await JournalAbbrevService.httpGet(summaryUrl)
    if (summaryText.length === 0) {
      return ''
    }

    // Extract titleAbbr from the result
    // Pattern: "titleAbbr":"Some Abbrev"
    const abbrMatch: RegExpMatchArray | null = summaryText.match(/"titleAbbr"\s*:\s*"([^"]+)"/)
    if (abbrMatch !== null && abbrMatch.length > 1) {
      return abbrMatch[1]
    }

    return ''
  }

  /**
   * Simple HTTP GET request using @kit.NetworkKit.
   * Returns response text or empty string on failure.
   */
  private static async httpGet(url: string): Promise<string> {
    try {
      return await HttpClient.getText({
        url: url,
        connectTimeout: 10000,
        readTimeout: 10000,
        tag: 'JournalAbbrev'
      })
    } catch (_e) {
      return ''
    }
  }

  // ═══════════════════════════════════════════════════════
  //  Private — Utilities
  // ═══════════════════════════════════════════════════════

  /** Normalize key: lowercase + collapse whitespace */
  private static normalizeKey(s: string): string {
    return s.toLowerCase().replace(/\s+/g, ' ').trim()
  }

  /** Strip punctuation for fuzzy matching */
  private static stripPunctuation(s: string): string {
    return s.replace(/[.,;:!?'"()[\]{}&\-–—/]/g, '').replace(/\s+/g, ' ').trim()
  }

  /** Capitalize first letter */
  private static capitalize(s: string): string {
    if (s.length === 0) {
      return s
    }
    return s.charAt(0).toUpperCase() + s.substring(1).toLowerCase()
  }

  /** Check if string contains Chinese characters */
  private static hasChinese(s: string): boolean {
    return /[\u4e00-\u9fa5]/.test(s)
  }

  /** Check if word is a stop word */
  private static isStopWord(word: string): boolean {
    for (let i: number = 0; i < JournalAbbrevService.stopWords.length; i++) {
      if (JournalAbbrevService.stopWords[i] === word) {
        return true
      }
    }
    return false
  }

  /** Check if word looks like a proper noun (all caps or Capitalized-only) */
  private static isProperNoun(word: string): boolean {
    if (/^[A-Z]+$/.test(word)) {
      return true  // All uppercase (e.g. IEEE, ACM, NASA)
    }
    if (/^[A-Z][a-z]+$/.test(word)) {
      return true  // Capitalized (e.g. Nature, Cell, Science)
    }
    return false
  }

  /** Check if word is numeric */
  private static isNumeric(word: string): boolean {
    return /^\d+$/.test(word)
  }

  /** Fuzzy match: ignore case, punctuation, and extra whitespace */
  private static fuzzyMatch(a: string, b: string): boolean {
    const normA: string = JournalAbbrevService.stripPunctuation(a.toLowerCase())
    const normB: string = JournalAbbrevService.stripPunctuation(b.toLowerCase())
    return normA === normB
  }
}
