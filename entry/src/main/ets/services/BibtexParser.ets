import { LiteratureItem } from '../model/LiteratureItem'
import { hilog } from '@kit.PerformanceAnalysisKit'

const DOMAIN: number = 0xA000
const TAG: string = 'BibtexParser'

/** One input record. The ordinal and line are from the original file, before
 * invalid or duplicate entries are removed from the publication queue. */
export class BibtexReview {
  ordinal: number = 0
  line: number = 0
  source: string = ''
  sourceStart: number = 0
  sourceEnd: number = 0
  issue: string = ''
  allowUntitled: boolean = false
  duplicateOf: number = 0
  existing: number = 0
  matched: LiteratureItem | null = null
  decision: string = ''
  article: LiteratureItem = new LiteratureItem()

  choice(include: boolean): string {
    if (this.issue) return 'skip'
    if (this.decision === 'skip') return 'skip'
    if (this.duplicateOf || this.existing) {
      if (this.decision === 'keep' && !this.article.doi.trim()) return 'keep'
      if (this.existing && (this.decision === 'link' || include)) return 'link'
      return 'skip'
    }
    return 'new'
  }

  // Match the library fallback (whitespace, case, author, year), then
  // distinguish different nonempty URLs in the batch index.
  weakKey(): string {
    const title = this.article.title.trim().replace(/\s+/g, ' ').toLowerCase()
    const author = this.article.author.trim().replace(/\s+/g, ' ').toLowerCase()
    return JSON.stringify([title, author, this.article.year])
  }

  sameReview(other: BibtexReview): boolean {
    return this.existing === other.existing && this.duplicateOf === other.duplicateOf &&
      this.issue === other.issue && JSON.stringify(this.article) === JSON.stringify(other.article) &&
      JSON.stringify(this.matched) === JSON.stringify(other.matched)
  }
}

class BibtexBlock {
  start: number = 0
  open: number = 0
  close: number = -1
  line: number = 1
  kind: string = ''
  depth: number = 0
  quoted: boolean = false
}

export class BibtexParser {
  /**
   * Quick check: does the input look like BibTeX text?
   * Detects patterns like @article{, @book{, @inproceedings{, etc.
   */
  static looksLikeBibtex(input: string): boolean {
    const trimmed: string = input.trim()
    if (trimmed.length < 5) {
      return false
    }
    if (!trimmed.startsWith('@') && !trimmed.startsWith('%')) return false
    const blocks = BibtexParser.blocks(BibtexParser.normalizedSource(trimmed))
    let end = -1
    for (const entry of blocks) {
      if (entry.start <= end) continue
      end = entry.close
      if (entry.kind !== 'comment' && entry.kind !== 'string' && entry.kind !== 'preamble') return true
    }
    return false
  }

  /**
   * Parse a single BibTeX entry string into a LiteratureItem.
   * Input should be a single @type{key, fields} block.
   */
  static parse(bibtex: string, review?: BibtexReview,
    macros: Map<string, string> = new Map<string, string>()): LiteratureItem {
    const article: LiteratureItem = new LiteratureItem()

    const typeEnd: number = bibtex.indexOf('{')
    if (typeEnd < 0) {
      return article
    }
    const entryType: string = bibtex.substring(0, typeEnd).trim().replace(/^@\s*/, '').toLowerCase()

    // Map BibTeX entry type to itemType
    if (entryType === 'article') {
      article.itemType = 'journalArticle'
    } else if (entryType === 'inproceedings' || entryType === 'conference') {
      article.itemType = 'conferencePaper'
    } else if (entryType === 'book') {
      article.itemType = 'book'
    } else if (entryType === 'phdthesis' || entryType === 'mastersthesis') {
      article.itemType = entryType === 'mastersthesis' ? 'mastersthesis' : 'thesis'
    } else if (entryType === 'patent') {
      article.itemType = 'patent'
    } else if (entryType === 'techreport') {
      article.itemType = 'report'
    } else if (entryType === 'inbook' || entryType === 'incollection') {
      article.itemType = 'bookChapter'
    } else {
      // Preserve source kinds such as online, dataset and misc for re-export.
      article.itemType = /^[a-z]+$/.test(entryType) ? entryType : 'misc'
    }

    const bodyStart: number = typeEnd + 1
    const bodyEnd: number = bibtex.lastIndexOf('}')
    if (bodyEnd <= bodyStart) {
      return article
    }
    const body: string = bibtex.substring(bodyStart, bodyEnd)
    // Only the token before the first comma is the citation key. A field
    // named "key" is BibTeX sorting metadata and must not replace it.
    const separator: number = body.indexOf(',')
    const key: string = separator > 0 ? body.substring(0, separator).trim() : ''
    if (LiteratureItem.validBibKey(key)) {
      article.bibKey = key
      article.bibKeyLocked = true
    }

    const fields: Record<string, string> = BibtexParser.extractFields(body.slice(separator + 1), review, macros)

    if (entryType === 'thesis') {
      const degree = BibtexParser.cleanField(fields['type'])
      article.itemType = /master|mathesis|硕士/i.test(degree) ? 'mastersthesis' :
        /ph\.?d|doctor|博士/i.test(degree) ? 'thesis' : 'unclassifiedThesis'
    }
    article.title = BibtexParser.cleanField(fields['title'])
    article.author = BibtexParser.formatAuthors(BibtexParser.cleanField(fields['author']))
    article.publication = BibtexParser.cleanField(fields['journal']) ||
      BibtexParser.cleanField(fields['journaltitle']) ||
      BibtexParser.cleanField(fields['booktitle'])
    article.doi = BibtexParser.cleanField(fields['doi']).replace(/^(?:(?:doi:\s*|https?:\/\/(?:dx\.)?doi\.org\/)\s*)+/i, '')
    article.keywords = BibtexParser.cleanField(fields['keywords'])
    article.place = BibtexParser.cleanField(fields['address']) || BibtexParser.cleanField(fields['location'])
    article.edition = BibtexParser.cleanField(fields['edition']) || BibtexParser.cleanField(fields['version'])
    article.accessDate = BibtexParser.cleanField(fields['urldate'])
    article.volume = BibtexParser.cleanField(fields['volume'])
    article.issue = BibtexParser.cleanField(fields['number']) || BibtexParser.cleanField(fields['issue'])
    article.pages = BibtexParser.cleanField(fields['pages'])
    const institution = BibtexParser.cleanField(fields[entryType === 'techreport' ? 'institution' : 'school'])
    article.publisher = institution || BibtexParser.cleanField(fields['publisher'])
    if ((entryType === 'patent' || entryType === 'standard') && !article.publication) article.publication = article.issue
    article.conference = BibtexParser.cleanField(fields['eventtitle']) || BibtexParser.cleanField(fields['booktitle'])

    // BibTeX pages use -- for ranges; normalize to single -
    if (article.pages.indexOf('--') >= 0) {
      article.pages = article.pages.replace(/--/g, '-')
    }

    const yearStr: string = BibtexParser.cleanField(fields['year']) ||
      (BibtexParser.cleanField(fields['date']).match(/^\d{4}(?=-|$)/)?.[0] ?? '')
    if (yearStr.length > 0) {
      const yearNum: number = parseInt(yearStr, 10)
      if ((!review || /^\d{1,4}$/.test(yearStr)) && yearNum > 0) {
        article.year = yearNum
      } else if (review) {
        review.issue = 'year'
      }
    }

    const abstractText: string = BibtexParser.cleanField(fields['abstract']) ||
      BibtexParser.cleanField(fields['abstractnote'])
    if (abstractText.length > 0) {
      article.summary = abstractText
    }

    // URL from url or howpublished field
    const urlField: string = BibtexParser.cleanField(fields['url']) ||
      BibtexParser.cleanField(fields['howpublished'])
    if (urlField.length > 0 && article.link.length === 0) {
      article.link = urlField
    }

    if (article.doi.length > 0 && article.link.length === 0) {
      article.link = 'https://doi.org/' + article.doi
    }

    hilog.info(DOMAIN, TAG, `BibtexParser: type=${entryType}, title=${article.title.substring(0, 50)}, doi=${article.doi}`)
    return article
  }

  static parseMultiple(bibtexText: string): LiteratureItem[] {
    return BibtexParser.inspect(bibtexText).filter((row: BibtexReview) => !row.issue)
      .map((row: BibtexReview) => row.article)
  }

  /** Index candidate delimiters once. A complete outer block owns its nested
   * content (including @comment). If the outer block never closes, the next
   * complete record is still recoverable, without rescanning a malformed tail. */
  private static blocks(text: string): BibtexBlock[] {
    const entries: BibtexBlock[] = []
    const pending: BibtexBlock[] = []
    let depth = 0
    let line = 1
    for (let at = 0; at < text.length; at++) {
      const ch = text.charAt(at)
      if (ch === '\n') line++
      if (ch === '\\' && text.charAt(at + 1) !== '\n') {
        at++
        continue
      }
      if (ch === '@' && (!at || /[\s})]/.test(text.charAt(at - 1)))) {
        let typeStart = at + 1
        while (/[ \t]/.test(text.charAt(typeStart))) typeStart++
        let typeEnd = typeStart
        while (/[a-z]/i.test(text.charAt(typeEnd))) typeEnd++
        if (typeEnd === typeStart) continue
        let open = typeEnd
        while (/\s/.test(text.charAt(open))) open++
        const block = new BibtexBlock()
        block.start = at
        block.line = line
        block.open = open
        block.depth = depth
        block.kind = text.slice(typeStart, typeEnd).toLowerCase()
        if (text.charAt(open) === '{' || text.charAt(open) === '(') {
          entries.push(block)
          pending.push(block)
        } else if (/^(article|book|inproceedings|misc|techreport|incollection|inbook|conference|phdthesis|mastersthesis|patent|online|thesis|report|dataset|software|booklet|proceedings|unpublished|manual|standard|webpage)$/.test(block.kind)) {
          entries.push(block)
        }
        continue
      }
      if (ch === '{') depth++
      if (ch === '}') depth = Math.max(0, depth - 1)
      const entry = pending[pending.length - 1]
      if (entry && entry.depth === depth && text.charAt(entry.open) === '(' && ch === '"') {
        entry.quoted = !entry.quoted
      }
      if (entry && entry.depth === depth &&
        ((ch === '}' && text.charAt(entry.open) === '{') ||
          (ch === ')' && text.charAt(entry.open) === '(' && !entry.quoted))) {
        entry.close = at
        pending.pop()
      }
    }
    return entries
  }

  static normalizedSource(input: string): string {
    return input.replace(/^\uFEFF/, '').replace(/\r\n?/g, '\n').replace(/^[ \t]*%[^\n]*/gm, '')
  }

  static recordSource(input: string, row: BibtexReview): string {
    return BibtexParser.normalizedSource(input).slice(row.sourceStart, row.sourceEnd)
  }

  static correctRecord(input: string, row: BibtexReview, replacement: string): string {
    const text = BibtexParser.normalizedSource(input)
    const next = text.slice(0, row.sourceStart) + replacement.trim() + '\n' + text.slice(row.sourceEnd)
    // Reject edits swallowing neighbouring records or injecting extra entries.
    const before = BibtexParser.inspect(text)
    const after = BibtexParser.inspect(next)
    if (before.length !== after.length || !after[row.ordinal - 1] || after[row.ordinal - 1].issue ||
      !after[row.ordinal - 1].article.title) return ''
    for (let i = 0; i < before.length; i++) {
      if (i !== row.ordinal - 1 && !before[i].sameReview(after[i])) return ''
    }
    return next
  }

  static retrySource(input: string, rows: BibtexReview[]): string {
    // Keep macros, comments and full-sized error records in source order.
    let cursor = 0
    const text = BibtexParser.normalizedSource(input)
    const parts: string[] = []
    for (const row of rows) {
      parts.push(text.slice(cursor, row.sourceStart))
      if (row.issue) parts.push(text.slice(row.sourceStart, row.sourceEnd))
      cursor = row.sourceEnd
    }
    parts.push(text.slice(cursor))
    return parts.join('')
  }

  static inspect(input: string): BibtexReview[] {
    const text = BibtexParser.normalizedSource(input)
    const entries = BibtexParser.blocks(text)
    const report: BibtexReview[] = []
    const macros = new Map<string, string>()
    let expanded = 0
    let end = -1
    for (let i = 0; i < entries.length; i++) {
      const block = entries[i]
      if (block.start <= end) continue
      if (block.close >= 0) end = block.close
      if (block.kind === 'comment' || block.kind === 'preamble') continue
      if (block.kind === 'string') {
        if (block.close >= 0) {
          const definition = new BibtexReview()
          const values = BibtexParser.extractFields(text.slice(block.open + 1, block.close), definition, macros)
          if (!definition.issue) {
            for (const key of Object.keys(values)) {
              expanded += values[key].length
              if (expanded > 4194304) throw new Error('BibTeX macros too large')
              macros.set(key, values[key])
            }
          }
        }
        continue
      }
      const row = new BibtexReview()
      row.ordinal = report.length + 1
      row.line = block.line
      const stop = block.close >= 0 ? block.close + 1 : entries[i + 1]?.start ?? text.length
      row.sourceStart = block.start
      row.sourceEnd = stop
      row.source = text.slice(block.start, Math.min(stop, block.start + 1200)).trimEnd()
      if (block.close < 0) {
        row.issue = text.charAt(block.open) === '{' || text.charAt(block.open) === '(' ? 'unclosed' : 'opening'
      } else {
        row.article = BibtexParser.parse('@' + block.kind + '{' + text.slice(block.open + 1, block.close) + '}', row, macros)
        if (macros.size) {
          expanded += JSON.stringify(row.article).length
          if (expanded > 33554432) throw new Error('BibTeX expansion too large')
        }
        if (!row.issue && !row.article.title && !row.article.author) row.issue = 'empty'
      }
      report.push(row)
    }
    return report
  }

  private static extractFields(body: string, review: BibtexReview | undefined,
    macros: Map<string, string>): Record<string, string> {
    const fields: Record<string, string> = {}
    let pos: number = 0

    while (pos < body.length) {
      while (pos < body.length && (body.charAt(pos) === ' ' || body.charAt(pos) === ',' ||
        body.charAt(pos) === '\n' || body.charAt(pos) === '\r' || body.charAt(pos) === '\t')) {
        pos++
      }
      if (pos >= body.length) {
        break
      }

      const keyStart: number = pos
      while (pos < body.length && body.charAt(pos) !== '=' && body.charAt(pos) !== ',' &&
        body.charAt(pos) !== '\n' && body.charAt(pos) !== '}') {
        pos++
      }
      if (pos >= body.length || body.charAt(pos) !== '=') {
        // Stray delimiters in malformed metadata must still consume input.
        pos++
        continue
      }

      const key: string = body.substring(keyStart, pos).trim().toLowerCase()
      pos++

      while (pos < body.length && /\s/.test(body.charAt(pos))) {
        pos++
      }
      if (pos >= body.length) {
        break
      }

      let value: string = ''
      // Preserve whitespace inside quoted/braced pieces. Only an unquoted
      // hash separates pieces, and macro names are case-insensitive.
      while (true) {
        while (pos < body.length && /\s/.test(body.charAt(pos))) pos++
        const first = body.charAt(pos)
        if (pos >= body.length || first === ',' || first === '#' || first === '}') {
          if (review) review.issue = 'unclosed'
          break
        }
        let piece: string = ''
        if (first === '{') {
          const stop = BibtexParser.findMatchingBrace(body, pos)
          if (stop < 0) {
            if (review) review.issue = 'unclosed'
            pos = body.length
            break
          }
          piece = body.slice(pos + 1, stop)
          pos = stop + 1
        } else if (first === '"') {
          const start = ++pos
          let depth = 0
          while (pos < body.length) {
            const ch = body.charAt(pos)
            if (ch === '\\' && pos + 1 < body.length) pos++
            else if (ch === '{') depth++
            else if (ch === '}' && depth) depth--
            else if (ch === '"' && !depth) break
            pos++
          }
          if (pos >= body.length && review) review.issue = 'quote'
          piece = body.slice(start, pos)
          pos++
        } else {
          const start = pos
          while (pos < body.length && !/[,#}\n\r]/.test(body.charAt(pos))) pos++
          const token = body.slice(start, pos).trim()
          piece = macros.get(token.toLowerCase()) ?? token
        }
        if (value.length + piece.length > 1048576) throw new Error('BibTeX field too large')
        value += piece
        while (pos < body.length && /\s/.test(body.charAt(pos))) pos++
        if (body.charAt(pos) !== '#') break
        pos++
      }

      if (key.length > 0) {
        fields[key] = value
      }
    }

    return fields
  }

  private static cleanField(value: string | undefined): string {
    if (value === undefined || value === null || value.length === 0) {
      return ''
    }
    // Decode literal braces only after removing the case-protection group.
    const cleaned = BibtexParser.unwrapBraces(BibtexParser.removeBracedCommands(value))
    return BibtexParser.unescapeLatex(cleaned).trim()
  }

  private static removeBracedCommands(s: string): string {
    let result: string = ''
    let i: number = 0
    while (i < s.length) {
      if (s.charAt(i) === '{' && i + 4 < s.length && s.charAt(i + 1) === '\\' &&
        /[a-z]/i.test(s.charAt(i + 2)) && !s.startsWith('\\textbackslash{}', i + 1)) {
        let j: number = i + 2
        while (j < s.length && j < i + 5 && s.charAt(j) !== '}' && s.charAt(j) !== ' ') {
          j++
        }
        let end: number = s.indexOf('}', j)
        if (end >= 0) {
          i = end + 1
          continue
        }
      }
      result += s.charAt(i)
      i++
    }
    return result
  }

  private static unwrapBraces(s: string): string {
    let result: string = ''
    let i: number = 0
    while (i < s.length) {
      if (s.startsWith('\\textbackslash{}', i)) {
        result += '\\textbackslash{}'
        i += '\\textbackslash{}'.length
        continue
      }
      if (s.charAt(i) === '\\' && i + 1 < s.length) {
        result += s.slice(i, i + 2)
        i += 2
        continue
      }
      if (s.charAt(i) === '{') {
        const closeIdx: number = BibtexParser.findMatchingBrace(s, i)
        if (closeIdx > i) {
          for (let k: number = i + 1; k < closeIdx; k++) {
            result += s.charAt(k)
          }
          i = closeIdx + 1
          continue
        }
      }
      result += s.charAt(i)
      i++
    }
    return result
  }

  private static findMatchingBrace(s: string, openIdx: number): number {
    let depth: number = 0
    for (let i: number = openIdx; i < s.length; i++) {
      if (s.charAt(i) === '\\') {
        i++
      } else if (s.charAt(i) === '{') {
        depth++
      } else if (s.charAt(i) === '}') {
        depth--
        if (depth === 0) {
          return i
        }
      }
    }
    return -1
  }

  private static unescapeLatex(s: string): string {
    let result: string = ''
    let i: number = 0
    while (i < s.length) {
      if (s.charAt(i) === '\\' && i + 1 < s.length) {
        const next: string = s.charAt(i + 1)
        if (s.startsWith('\\textbackslash{}', i)) {
          result += '\\'
          i += '\\textbackslash{}'.length
          continue
        }
        if (next === '{' || next === '}' || next === '&' || next === '%' || next === '$' || next === '#' || next === '_') {
          result += next
          i += 2
          continue
        } else if (next === '~') {
          result += ' '
          i += 2
          continue
        } else if (next === '"' || next === '\'' || next === '`') {
          if (i + 2 < s.length) {
            result += s.charAt(i + 2)
            i += 3
            continue
          }
        }
      }
      result += s.charAt(i)
      i++
    }
    return result
  }

  static formatAuthors(authorStr: string): string {
    if (authorStr.length === 0) {
      return ''
    }

    // Step 1: Try splitting by " and " (standard BibTeX convention)
    const andParts: string[] = BibtexParser.splitByAnd(authorStr)
    if (andParts.length > 1) {
      // Standard BibTeX: "Family1, Given1 and Family2, Given2"
      const names: string[] = []
      for (let i: number = 0; i < andParts.length; i++) {
        const normalized: string = BibtexParser.normalizeAuthorName(andParts[i].trim())
        if (normalized.length > 0) {
          names.push(normalized)
        }
      }
      return names.join('; ')
    }

    // Step 2: No "and" found — try smart comma splitting
    // Many non-standard BibTeX entries use commas to separate authors:
    // "Teng Wang, Guoliang Chen, Jingxue Bi, ..."
    // vs standard: "Wang, Teng and Chen, Guoliang and Bi, Jingxue"
    const smartParts: string[] = BibtexParser.smartCommaSplitAuthors(authorStr)
    if (smartParts.length > 1) {
      const names: string[] = []
      for (let i: number = 0; i < smartParts.length; i++) {
        const normalized: string = BibtexParser.normalizeAuthorName(smartParts[i].trim())
        if (normalized.length > 0) {
          names.push(normalized)
        }
      }
      return names.join('; ')
    }

    // Step 3: Single author — normalize name
    return BibtexParser.normalizeAuthorName(authorStr.trim())
  }

  /**
   * Split author string by " and " (standard BibTeX convention).
   */
  private static splitByAnd(authorStr: string): string[] {
    const lower: string = authorStr.toLowerCase()
    if (lower.indexOf(' and ') < 0) {
      return [authorStr]
    }
    const parts: string[] = []
    let remaining: string = authorStr
    while (remaining.length > 0) {
      const idx: number = remaining.toLowerCase().indexOf(' and ')
      if (idx < 0) {
        parts.push(remaining.trim())
        break
      }
      parts.push(remaining.substring(0, idx).trim())
      remaining = remaining.substring(idx + 5)
    }
    return parts
  }

  /**
   * Smart comma splitting for BibTeX author lists without "and".
   *
   * In standard BibTeX, commas within an author field separate "Family, Given":
   *   "Smith, John and Doe, Jane" → 2 authors with Family/Given inversion
   *
   * But non-standard entries use commas as author separators:
   *   "Teng Wang, Guoliang Chen, Jingxue Bi" → 3 authors in "Given Family" format
   *
   * Heuristic: split by commas, then check if the parts alternate between
   * family names and given names (standard) or are standalone full names (non-standard).
   */
  private static smartCommaSplitAuthors(authorStr: string): string[] {
    const rawParts: string[] = authorStr.split(',')

    // Only 2 parts: could be "Family, Given" (one author)
    if (rawParts.length <= 2) {
      return [authorStr]
    }

    // Try alternating "Family, Given" interpretation
    // e.g. "Wang, Teng, Chen, Guoliang" → ["Wang, Teng", "Chen, Guoliang"]
    const paired: string[] = []
    let allPairsValid: boolean = true
    let i: number = 0
    while (i < rawParts.length) {
      const part1: string = rawParts[i].trim()
      if (i + 1 < rawParts.length) {
        const part2: string = rawParts[i + 1].trim()
        // If part2 looks like a full name "Given Family" (has space + capitalized words),
        // then the comma before it was an author separator, not a Family/Given separator
        const part2Words: string[] = part2.split(' ')
        const part2LooksLikeFullName: boolean = part2Words.length >= 2 &&
          BibtexParser.isCapitalized(part2Words[0]) &&
          BibtexParser.isCapitalized(part2Words[part2Words.length - 1]) &&
          part2Words[part2Words.length - 1].length > 1

        if (part2LooksLikeFullName) {
          allPairsValid = false
          break
        }
        paired.push(part1 + ', ' + part2)
        i += 2
      } else {
        allPairsValid = false
        break
      }
    }

    if (allPairsValid && paired.length > 1) {
      return paired
    }

    // Try comma-as-author-separator interpretation
    // Each segment after comma split is a separate "Given Family" name
    const segments: string[] = []
    for (let j: number = 0; j < rawParts.length; j++) {
      const seg: string = rawParts[j].trim()
      if (seg.length > 0) {
        segments.push(seg)
      }
    }

    // Validate: do most segments look like full names?
    if (segments.length >= 2) {
      let fullNameCount: number = 0
      for (let j: number = 0; j < segments.length; j++) {
        if (segments[j].indexOf(' ') >= 0) {
          fullNameCount++
        }
      }
      if (fullNameCount >= segments.length / 2) {
        return segments
      }
    }

    // Default: single author
    return [authorStr]
  }

  private static isCapitalized(word: string): boolean {
    if (word.length === 0) return false
    const c: number = word.charCodeAt(0)
    return c >= 65 && c <= 90
  }

  private static normalizeAuthorName(name: string): string {
    const trimmed: string = name.trim()
    const commaIdx: number = trimmed.indexOf(',')
    if (commaIdx >= 0) {
      const family: string = trimmed.substring(0, commaIdx).trim()
      const given: string = trimmed.substring(commaIdx + 1).trim()
      return given.length > 0 ? given + ' ' + family : family
    }
    const spaceParts: string[] = []
    let part: string = ''
    for (let i: number = 0; i < trimmed.length; i++) {
      if (trimmed.charAt(i) === ' ') {
        if (part.length > 0) {
          spaceParts.push(part)
          part = ''
        }
      } else {
        part += trimmed.charAt(i)
      }
    }
    if (part.length > 0) {
      spaceParts.push(part)
    }
    if (spaceParts.length <= 1) {
      return trimmed
    }
    const family: string = spaceParts[spaceParts.length - 1]
    let given: string = ''
    for (let i: number = 0; i < spaceParts.length - 1; i++) {
      if (given.length > 0) {
        given += ' '
      }
      given += spaceParts[i]
    }
    return given + ' ' + family
  }
}
