/** Page boundaries are written by PDF.js. Legacy unpaged cache entries
 * can still be summarized, but cannot yield a trustworthy page action. */
export class AiSourcePages {
  private pages: string[] = []

  private raw: string
  constructor(raw: string) {
    this.raw = raw
    if (raw.startsWith('\f')) this.pages = raw.slice(1).split('\f')
  }

  content(): string {
    if (!this.pages.length) return this.raw
    return this.pages.map((page: string, i: number) => '[PDF ' + (i + 1) + ']\n' + page).join('\n')
  }

  guide(): string {
    return this.pages.length ? '\n引用文献时请用中文双引号“”附上至少 8 个字符的连续原文，勿编造引文或页码。' : ''
  }

  /** Ignore unverified model page numbers. Only offer a jump for a unique
   * match of an actual quotation within one extracted page. */
  locate(answer: string): number {
    if (!this.pages.length) return 0
    const quotes: string[] = answer.match(/[“"][^“”"\n]{8,350}[”"]/g) ?? []
    for (const quote of quotes.slice(0, 12)) {
      const needle: string = quote.slice(1, -1).replace(/\s+/g, '')
      if (needle.length < 8) continue
      let found: number = 0
      for (let i: number = 0; i < this.pages.length; i++) {
        if (this.pages[i].replace(/\s+/g, '').includes(needle)) {
          if (found) {
            found = 0
            break
          }
          found = i + 1
        }
      }
      if (found > 0) return found
    }
    return 0
  }
}
