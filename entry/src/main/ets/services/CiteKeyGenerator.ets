/**
 * CiteKeyGenerator — Citation key generator with 4 styles and deduplication.
 *
 * Styles:
 *   bibtex:  smith2023example → smith2023example_a (BibTeX standard)
 *   numeric: [1], [2], [3] (IEEE/Vancouver style)
 *   alpha:   Smi23 (DIN 1505 style: 3 letters + 2-digit year)
 *   apa:     (Smith, 2023) (APA in-text style)
 *
 * Deduplication: If a key already exists, append suffix _a, _b, ... _z,
 * then _1, _2, ...
 *
 * Usage:
 *   const gen: CiteKeyGenerator = new CiteKeyGenerator('bibtex')
 *   const key: string = gen.generateKey(article)
 *   gen.reset()  // call before each new export batch
 */
import { LiteratureItem } from '../model/LiteratureItem'
import { AuthorName } from './CitationService'

export class CiteKeyGenerator {
  /** Used keys for deduplication */
  private usedKeys: Map<string, boolean> = new Map()
  /** Item ID → key mapping (for consistency) */
  private keyMap: Map<string, string> = new Map()
  /** Counter for numeric style */
  private counter: number = 0
  /** Current style */
  private style: string = 'bibtex'

  constructor(style: string = 'bibtex') {
    this.style = style
  }

  /**
   * Generate a citation key for a single literature item.
   */
  generateKey(item: LiteratureItem, index: number = 0): string {
    // If already generated, return cached key
    const itemId: string = item.doi.length > 0 ? item.doi :
      (item.link.length > 0 ? item.link : item.title)
    const existing: string | undefined = this.keyMap.get(itemId)
    if (existing !== undefined) {
      return existing
    }

    let key: string = ''
    if (this.style === 'numeric') {
      key = this.generateNumeric(index)
    } else if (this.style === 'alpha') {
      key = this.generateAlpha(item)
    } else if (this.style === 'apa') {
      key = this.generateApa(item)
    } else {
      // Default: bibtex
      key = this.generateBibtex(item)
    }

    // Deduplicate
    key = this.deduplicate(key)

    this.usedKeys.set(key, true)
    this.keyMap.set(itemId, key)
    return key
  }

  /**
   * Batch generate citation keys for multiple items.
   * Returns a map of index → key.
   */
  generateKeys(items: LiteratureItem[]): Map<number, string> {
    const result: Map<number, string> = new Map()
    for (let i: number = 0; i < items.length; i++) {
      const key: string = this.generateKey(items[i], i + 1)
      result.set(i, key)
    }
    return result
  }

  /**
   * Reset state (call before each new export batch).
   */
  reset(): void {
    this.usedKeys = new Map()
    this.keyMap = new Map()
    this.counter = 0
  }

  // ═══════════════════════════════════════════════════════
  //  BibTeX style: smith2023example
  // ═══════════════════════════════════════════════════════

  private generateBibtex(item: LiteratureItem): string {
    const authorPart: string = this.getAuthorKey(item)
    const yearPart: string = this.getYearKey(item)
    const titlePart: string = this.getTitleKey(item)

    let key: string = authorPart + yearPart + titlePart

    // Clean non-BibTeX characters (only letters, digits, _ - + allowed)
    key = key.replace(/[^a-zA-Z0-9_\-+]/g, '')

    // First char lowercase
    if (key.length > 0) {
      key = key.charAt(0).toLowerCase() + key.substring(1)
    }

    if (key.length === 0) {
      return 'untitled'
    }
    return key
  }

  // ═══════════════════════════════════════════════════════
  //  Numeric style: [1], [2], [3]
  // ═══════════════════════════════════════════════════════

  private generateNumeric(index: number): string {
    if (index > 0) {
      this.counter = index
    } else {
      this.counter++
    }
    return `[${this.counter}]`
  }

  // ═══════════════════════════════════════════════════════
  //  Alpha style (DIN 1505): Smi23
  // ═══════════════════════════════════════════════════════

  private generateAlpha(item: LiteratureItem): string {
    const authors: AuthorName[] = AuthorName.parseAuthors(item.author)
    let authorPart: string = ''

    if (authors.length === 0) {
      authorPart = 'Ano'
    } else if (authors.length === 1) {
      const name: string = authors[0].family.length > 0 ? authors[0].family : 'Ano'
      authorPart = name.substring(0, 3)
    } else if (authors.length === 2) {
      const n1: string = authors[0].family.length > 0 ? authors[0].family.substring(0, 3) : 'X'
      const n2: string = authors[1].family.length > 0 ? authors[1].family.substring(0, 1) : 'X'
      authorPart = n1 + n2
    } else {
      // 3+ authors: first letters of first 3
      const letters: string[] = []
      const count: number = Math.min(authors.length, 3)
      for (let i: number = 0; i < count; i++) {
        const name: string = authors[i].family.length > 0 ? authors[i].family : 'X'
        letters.push(name.charAt(0))
      }
      authorPart = letters.join('')
    }

    const yearKey: string = this.getYearKey(item)
    const yearPart: string = yearKey.length >= 2 ? yearKey.substring(yearKey.length - 2) : 'nd'
    return this.capitalize(authorPart) + yearPart
  }

  // ═══════════════════════════════════════════════════════
  //  APA style: (Smith, 2023)
  // ═══════════════════════════════════════════════════════

  private generateApa(item: LiteratureItem): string {
    const authors: AuthorName[] = AuthorName.parseAuthors(item.author)
    let authorPart: string = ''

    if (authors.length === 0) {
      authorPart = 'Anonymous'
    } else if (authors.length === 1) {
      authorPart = authors[0].family.length > 0 ? authors[0].family : 'Anonymous'
    } else if (authors.length === 2) {
      const n1: string = authors[0].family.length > 0 ? authors[0].family : ''
      const n2: string = authors[1].family.length > 0 ? authors[1].family : ''
      authorPart = n1 + ' & ' + n2
    } else {
      authorPart = (authors[0].family.length > 0 ? authors[0].family : '') + ' et al.'
    }

    const yearPart: string = this.getYearKey(item)
    const yearStr: string = yearPart.length > 0 ? yearPart : 'n.d.'
    return `(${authorPart}, ${yearStr})`
  }

  // ═══════════════════════════════════════════════════════
  //  Utilities
  // ═══════════════════════════════════════════════════════

  private getAuthorKey(item: LiteratureItem): string {
    const authors: AuthorName[] = AuthorName.parseAuthors(item.author)
    if (authors.length === 0) {
      return 'anon'
    }
    const lastName: string = authors[0].family.length > 0 ? authors[0].family : 'anon'
    return lastName.toLowerCase().replace(/[^a-z]/g, '')
  }

  private getYearKey(item: LiteratureItem): string {
    if (item.year > 0) {
      return String(item.year)
    }
    return 'nd'
  }

  private getTitleKey(item: LiteratureItem): string {
    if (item.title.length === 0) {
      return ''
    }
    // Take first meaningful word (skip articles)
    const stopWords: string[] = ['a', 'an', 'the', 'on', 'of', 'in', 'for', 'and', 'to', 'with']
    const words: string[] = item.title.toLowerCase()
      .replace(/[^a-z0-9\s]/g, ' ')
      .split(/\s+/)

    for (let i: number = 0; i < words.length; i++) {
      if (words[i].length > 0 && !CiteKeyGenerator.isStopWord(words[i], stopWords)) {
        return words[i]
      }
    }
    return ''
  }

  private static isStopWord(word: string, stopWords: string[]): boolean {
    for (let i: number = 0; i < stopWords.length; i++) {
      if (stopWords[i] === word) {
        return true
      }
    }
    return false
  }

  /**
   * Deduplicate: if key exists, append _a, _b, ... _z, then _1, _2, ...
   */
  private deduplicate(key: string): string {
    if (!this.usedKeys.has(key)) {
      return key
    }

    // Letter suffixes a-z
    for (let i: number = 0; i < 26; i++) {
      const suffix: string = String.fromCharCode(97 + i) // a=97
      const candidate: string = `${key}_${suffix}`
      if (!this.usedKeys.has(candidate)) {
        return candidate
      }
    }

    // Numeric suffixes
    let n: number = 1
    while (this.usedKeys.has(`${key}_${n}`)) {
      n++
    }
    return `${key}_${n}`
  }

  private capitalize(s: string): string {
    if (s.length === 0) {
      return s
    }
    return s.charAt(0).toUpperCase() + s.substring(1).toLowerCase()
  }
}
