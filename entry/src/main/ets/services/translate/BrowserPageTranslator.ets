import { webview } from '@kit.ArkWeb'
import { hilog } from '@kit.PerformanceAnalysisKit'
import { TranslateManager } from './TranslateManager'

const DOMAIN: number = 0xA000
const TAG: string = 'BrowserPageTranslator'

// Whole-page translation guard rails (plan.md Decision 6): node count, single
// node truncation, total text budget and translate request concurrency.
const MAX_NODES: number = 800
const MAX_NODE_CHARS: number = 2000
const MAX_TOTAL_CHARS: number = 200 * 1024
const TRANSLATE_CONCURRENCY: number = 3

/** A node is worth a translate request only when it contains at least one
 * letter/digit/CJK character — pure whitespace/symbol runs are skipped
 * instead of burning service quota (US3, plan.md Decision 5). */
const TRANSLATABLE_CHAR_RE: RegExp =
  /[A-Za-z0-9\u00C0-\u024F\u0370-\u03FF\u0400-\u04FF\u3040-\u30FF\u3400-\u4DBF\u4E00-\u9FFF\uAC00-\uD7AF\uF900-\uFAFF]/

/** Raw JSON shape returned by the CT_COLLECT_SCRIPT round-trip. */
interface PageCollectResult {
  ok: boolean
  count: number
  texts?: string[]
  err?: string
}

/** Raw JSON shape returned by the in-page __ctRestore round-trip. */
interface PageRestoreResult {
  ok: boolean
  count: number
}

/**
 * In-page collect session (plan.md Decision 5). A TreeWalker gathers the
 * visible body text nodes into window.__ctNodes / window.__ctOrig
 * (index-aligned; __ctOrig keeps the FULL original so restore is lossless
 * even when the translation source was truncated), while texts[] carries
 * the possibly-truncated translation sources. Skipped nodes: script/style/
 * noscript/textarea/input parents, contenteditable subtrees, pure
 * whitespace and invisible (empty getClientRects) nodes. The script also
 * installs the __ctApply / __ctRestore hooks used for progressive
 * write-back and full restore; everything disappears naturally with the
 * document on navigation (plan.md Decision 7 second guard).
 */
const CT_COLLECT_SCRIPT: string = '(function(){' +
  'var MAX_NODES=' + MAX_NODES.toString() + ',MAX_CHARS=' + MAX_NODE_CHARS.toString() +
  ',MAX_TOTAL=' + MAX_TOTAL_CHARS.toString() + ';' +
  'var nodes=[],orig=[],texts=[];' +
  'var total=0;' +
  'var err="";' +
  'try{' +
  'var body=document.body;' +
  'if(body){' +
  'var w=document.createTreeWalker(body,NodeFilter.SHOW_TEXT,null,false);' +
  'var n;' +
  'while((n=w.nextNode())){' +
  'if(nodes.length>=MAX_NODES||total>=MAX_TOTAL){break;}' +
  'var t=n.nodeValue||"";' +
  'if(!t||!t.trim()){continue;}' +
  'var p=n.parentElement;' +
  'if(!p){continue;}' +
  'var tn=p.nodeName;' +
  'if(tn==="SCRIPT"||tn==="STYLE"||tn==="NOSCRIPT"||tn==="TEXTAREA"||tn==="INPUT"){continue;}' +
  'if(p.isContentEditable){continue;}' +
  'try{if(!p.getClientRects()||p.getClientRects().length===0){continue;}}catch(e0){continue;}' +
  'var text=t;' +
  'if(text.length>MAX_CHARS){text=text.substring(0,MAX_CHARS);}' +
  'var remain=MAX_TOTAL-total;' +
  'if(text.length>remain){text=text.substring(0,remain);}' +
  'if(!text.trim()){continue;}' +
  'total+=t.length;' +
  'nodes.push(n);' +
  'orig.push(t);' +
  'texts.push(text);' +
  '}' +
  '}' +
  '}catch(e){err=String(e&&e.message||e);}' +
  'window.__ctNodes=nodes;' +
  'window.__ctOrig=orig;' +
  'window.__ctApply=function(i,text){' +
  'try{if(window.__ctNodes&&window.__ctNodes[i]){window.__ctNodes[i].data=text;}}catch(e1){}' +
  '};' +
  'window.__ctRestore=function(){' +
  'var c=0;' +
  'try{' +
  'if(window.__ctNodes&&window.__ctOrig){' +
  'for(var i=0;i<window.__ctNodes.length;i++){' +
  'var n=window.__ctNodes[i];' +
  'if(n&&i<window.__ctOrig.length){try{n.data=window.__ctOrig[i];c++;}catch(e2){}}' +
  '}' +
  '}' +
  '}catch(e3){}' +
  'try{delete window.__ctNodes;delete window.__ctOrig;delete window.__ctApply;delete window.__ctRestore;}catch(e4){}' +
  'return JSON.stringify({ok:true,count:c});' +
  '};' +
  'return JSON.stringify({ok:err?false:true,count:nodes.length,texts:texts,err:err});' +
  '})()'

/**
 * Whole-page translation orchestrator for the multi-tab browser
 * (browser-translate US3/US4). Owns the "collect → translate → apply →
 * restore" lifecycle against ONE WebView instance:
 *
 * - Collect: injects the TreeWalker script above (runJavaScript double-quote
 *   round-trip convention, plan.md Decision 11).
 * - Translate: consumes the collected texts in document order with a
 *   bounded worker pool (concurrency 3) via TranslateManager.
 * - Apply: every finished node is written back with window.__ctApply(i, t)
 *   for progressive in-place replacement; failed nodes keep the original.
 * - Restore: window.__ctRestore rewrites all originals and clears the
 *   in-page session (implemented alongside the phase machine).
 *
 * Navigation safety is double-guarded (plan.md Decision 7): the host bumps a
 * generation on onPageBegin (attachGeneration) which aborts in-flight loops
 * before every remaining request, and the in-page window.__ct* state dies
 * with the old document naturally.
 *
 * The service holds no UI references and never shows toasts — the host
 * reacts to the onPhase callback / boolean result (plan.md Decision 8).
 */
export class BrowserPageTranslator {
  private controller: webview.WebviewController
  /** Current phase: 'none' | 'collecting' | 'translating' | 'translated'. */
  private state: string = 'none'
  /** Host navigation generation, pushed by the host on every onPageBegin. */
  private hostGeneration: number = -1
  /** Generation snapshot taken when a translation session starts. */
  private sessionGeneration: number = -1
  /** False once the session is aborted (navigation / restore / dispose). */
  private sessionActive: boolean = false
  /** Document-order queue cursor shared by the bounded worker pool. */
  private queueIndex: number = 0
  private successCount: number = 0
  private failCount: number = 0
  private skipCount: number = 0

  constructor(controller: webview.WebviewController) {
    this.controller = controller
  }

  /** Bind the host's current navigation generation (plan.md Decision 7):
   * a live session whose snapshot no longer matches aborts before each
   * subsequent request, so navigation can never bleed translations into
   * the next document. */
  attachGeneration(gen: number): void {
    this.hostGeneration = gen
  }

  /** Read-only phase query for the host. */
  getState(): string {
    return this.state
  }

  private generationStale(): boolean {
    return this.sessionGeneration >= 0 && this.hostGeneration !== this.sessionGeneration
  }

  private sessionAborted(): boolean {
    return !this.sessionActive || this.generationStale()
  }

  private resetState(): void {
    this.state = 'none'
    this.sessionActive = false
  }

  /**
   * Whole-page translation flow (plan.md Decision 5). onPhase drives the
   * host UI state machine ('collecting' | 'translating' | 'translated');
   * resolves true when at least one node was replaced with its translation,
   * false when nothing was collected, the collection failed, or the session
   * was aborted by navigation.
   */
  async beginTranslation(onPhase: (phase: string) => void): Promise<boolean> {
    if (this.state === 'collecting' || this.state === 'translating') {
      hilog.warn(DOMAIN, TAG,
        `[inst${this.hostGeneration}] beginTranslation ignored — already running`)
      return false
    }
    this.sessionGeneration = this.hostGeneration
    this.sessionActive = true
    this.successCount = 0
    this.failCount = 0
    this.skipCount = 0
    this.queueIndex = 0
    this.state = 'collecting'
    onPhase('collecting')

    // Phase A — collect the visible body text nodes into the in-page session.
    let texts: string[] = []
    try {
      const raw: string = await this.controller.runJavaScript(CT_COLLECT_SCRIPT)
      if (this.sessionAborted()) {
        this.resetState()
        return false
      }
      const payload: string = this.unwrapJavaScriptString(raw)
      const result: PageCollectResult = JSON.parse(payload) as PageCollectResult
      if (!result.ok) {
        hilog.warn(DOMAIN, TAG, `[inst${this.sessionGeneration}] collect failed: ${result.err ?? ''}`)
        this.resetState()
        return false
      }
      texts = result.texts ?? []
      hilog.info(DOMAIN, TAG,
        `[inst${this.sessionGeneration}] collect: ${result.count} nodes, texts=${texts.length}`)
    } catch (e) {
      hilog.warn(DOMAIN, TAG,
        `[inst${this.sessionGeneration}] collect runJavaScript failed: ${(e as Error).message}`)
      this.resetState()
      return false
    }
    if (texts.length === 0) {
      hilog.info(DOMAIN, TAG, `[inst${this.sessionGeneration}] collect: no translatable text`)
      this.resetState()
      return false
    }

    // Phase B+C — translate in document order with a bounded worker pool
    // (concurrency 3) and write each finished node back immediately for
    // progressive in-place rendering.
    this.state = 'translating'
    onPhase('translating')
    const workers: Array<Promise<void>> = []
    for (let i: number = 0; i < TRANSLATE_CONCURRENCY; i++) {
      workers.push(this.translateWorker(texts))
    }
    try {
      await Promise.all(workers)
    } catch (e) {
      hilog.warn(DOMAIN, TAG,
        `[inst${this.sessionGeneration}] translate loop error: ${(e as Error).message}`)
    }
    if (this.sessionAborted()) {
      hilog.info(DOMAIN, TAG,
        `[inst${this.sessionGeneration}] session aborted — ok=${this.successCount}, fail=${this.failCount}, skip=${this.skipCount}`)
      this.resetState()
      return false
    }
    this.state = 'translated'
    onPhase('translated')
    hilog.info(DOMAIN, TAG,
      `[inst${this.sessionGeneration}] page translated: ok=${this.successCount}, fail=${this.failCount}, skip=${this.skipCount}`)
    return this.successCount > 0
  }

  /**
   * Restore the original page text (FR-005): aborts any in-flight
   * translation loop, rewrites every collected node from window.__ctOrig
   * (including failed/skipped ones) via the in-page __ctRestore hook and
   * clears the in-page session; the phase returns to 'none' so the host
   * menu offers "translate whole page" again.
   */
  async restoreOriginal(): Promise<void> {
    // Abort in-flight workers first — the session is no longer active.
    this.sessionActive = false
    try {
      const raw: string = await this.controller.runJavaScript(
        'window.__ctRestore?window.__ctRestore():""')
      const payload: string = this.unwrapJavaScriptString(raw)
      let restoredCount: number = -1
      if (payload.length > 0) {
        try {
          const result: PageRestoreResult = JSON.parse(payload) as PageRestoreResult
          restoredCount = result.count
        } catch (_e) {
        }
      }
      hilog.info(DOMAIN, TAG,
        `[inst${this.sessionGeneration}] restoreOriginal: ${restoredCount} nodes restored`)
    } catch (e) {
      hilog.warn(DOMAIN, TAG,
        `[inst${this.sessionGeneration}] restoreOriginal failed: ${(e as Error).message}`)
    }
    this.resetState()
  }

  /** One bounded worker: claims document-order indexes and translates +
   * applies each node; a single-node failure keeps the original text and
   * the loop continues (FR-008). */
  private async translateWorker(texts: string[]): Promise<void> {
    for (;;) {
      if (this.sessionAborted()) {
        return
      }
      const index: number = this.queueIndex
      this.queueIndex++
      if (index >= texts.length) {
        return
      }
      const text: string = texts[index]
      if (!BrowserPageTranslator.hasTranslatableChar(text)) {
        this.skipCount++
        continue
      }
      try {
        const translated: string = await TranslateManager.translate(text)
        if (this.sessionAborted()) {
          return
        }
        await this.applyNodeText(index, translated)
        this.successCount++
      } catch (e) {
        this.failCount++
        hilog.warn(DOMAIN, TAG,
          `[inst${this.sessionGeneration}] node ${index} translate failed: ${(e as Error).message}`)
      }
    }
  }

  /** Write one translation back into the page (progressive rendering).
   * window.__ctApply is a no-op once the document has been replaced, so a
   * stale write can never land on the next page. */
  private async applyNodeText(index: number, translated: string): Promise<void> {
    const script: string = 'window.__ctApply&&window.__ctApply(' + index.toString() + ',' +
      JSON.stringify(translated) + ')'
    try {
      await this.controller.runJavaScript(script)
    } catch (e) {
      hilog.warn(DOMAIN, TAG,
        `[inst${this.sessionGeneration}] apply node ${index} failed: ${(e as Error).message}`)
    }
  }

  /** True when the text contains at least one letter/digit/CJK character —
   * pure whitespace/symbol nodes are skipped instead of counted as fails. */
  private static hasTranslatableChar(text: string): boolean {
    return TRANSLATABLE_CHAR_RE.test(text)
  }

  /** runJavaScript wraps JS string return values in double quotes (and
   * returns 'null' for JS null/undefined) — unwrap per the project
   * round-trip convention (plan.md Decision 11). */
  private unwrapJavaScriptString(value: string): string {
    let str: string = value
    if (str === 'null' || str === 'undefined') {
      return ''
    }
    if (str.length >= 2 && str.charAt(0) === '"' && str.charAt(str.length - 1) === '"') {
      try {
        str = JSON.parse(str) as string
      } catch (_e) {
        str = str.substring(1, str.length - 1).replace(/\\"/g, '"')
      }
    }
    return str
  }
}
