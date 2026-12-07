import { LiteratureItem } from '../model/LiteratureItem'
import { hilog } from '@kit.PerformanceAnalysisKit'

const DOMAIN: number = 0xA000
const TAG: string = 'BibtexParser'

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
    // Must start with @ and contain a known entry type followed by {
    const lower: string = trimmed.toLowerCase()
    const bibtexTypes: string[] = [
      '@article{', '@book{', '@inproceedings{', '@conference{',
      '@phdthesis{', '@mastersthesis{', '@techreport{',
      '@inbook{', '@incollection{', '@booklet{', '@misc{',
      '@proceedings{', '@unpublished{', '@patent{',
      // Also match @type + whitespace + {
      '@article ', '@book ', '@inproceedings ', '@conference ',
      '@phdthesis ', '@mastersthesis ', '@techreport ',
      '@inbook ', '@incollection ', '@misc '
    ]
    for (let i: number = 0; i < bibtexTypes.length; i++) {
      if (lower.indexOf(bibtexTypes[i]) === 0) {
        return true
      }
    }
    return false
  }

  /**
   * Parse a single BibTeX entry string into a LiteratureItem.
   * Input should be a single @type{key, fields} block.
   */
  static parse(bibtex: string): LiteratureItem {
    const article: LiteratureItem = new LiteratureItem()

    const typeEnd: number = bibtex.indexOf('{')
    if (typeEnd < 0) {
      return article
    }
    const entryType: string = bibtex.substring(0, typeEnd).trim().toLowerCase()

    // Map BibTeX entry type to itemType
    if (entryType === 'article') {
      article.itemType = 'journalArticle'
    } else if (entryType === 'inproceedings' || entryType === 'conference') {
      article.itemType = 'conferencePaper'
    } else if (entryType === 'book') {
      article.itemType = 'book'
    } else if (entryType === 'phdthesis' || entryType === 'mastersthesis') {
      article.itemType = 'thesis'
    } else if (entryType === 'techreport') {
      article.itemType = 'report'
    } else if (entryType === 'inbook' || entryType === 'incollection') {
      article.itemType = 'bookChapter'
    } else if (entryType === 'booklet' || entryType === 'misc') {
      article.itemType = 'journalArticle' // fallback
    } else {
      article.itemType = 'journalArticle'
    }

    const bodyStart: number = typeEnd + 1
    const bodyEnd: number = bibtex.lastIndexOf('}')
    if (bodyEnd <= bodyStart) {
      return article
    }
    const body: string = bibtex.substring(bodyStart, bodyEnd)

    const fields: Record<string, string> = BibtexParser.extractFields(body)

    article.title = BibtexParser.cleanField(fields['title'])
    article.author = BibtexParser.formatAuthors(BibtexParser.cleanField(fields['author']))
    article.publication = BibtexParser.cleanField(fields['journal']) ||
      BibtexParser.cleanField(fields['journaltitle']) ||
      BibtexParser.cleanField(fields['booktitle'])
    article.doi = BibtexParser.cleanField(fields['doi'])
    article.keywords = BibtexParser.cleanField(fields['keywords'])
    article.volume = BibtexParser.cleanField(fields['volume'])
    article.issue = BibtexParser.cleanField(fields['number']) || BibtexParser.cleanField(fields['issue'])
    article.pages = BibtexParser.cleanField(fields['pages'])
    article.publisher = BibtexParser.cleanField(fields['publisher'])
    article.conference = BibtexParser.cleanField(fields['booktitle'])

    // BibTeX pages use -- for ranges; normalize to single -
    if (article.pages.indexOf('--') >= 0) {
      article.pages = article.pages.replace(/--/g, '-')
    }

    const yearStr: string = BibtexParser.cleanField(fields['year'])
    if (yearStr.length > 0) {
      const yearNum: number = parseInt(yearStr, 10)
      if (!isNaN(yearNum) && yearNum > 0) {
        article.year = yearNum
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

  /**
   * Parse a multi-entry BibTeX file into an array of LiteratureItem.
   * Handles @article, @book, @inproceedings, etc.
   * Skips @comment, @string, @preamble.
   *
   * Uses brace-depth scanning to split entries — no RegExp.exec() loop needed.
   *
   * @param bibtexText - Full .bib file content
   * @returns Array of parsed LiteratureItem
   */
  static parseMultiple(bibtexText: string): Array<LiteratureItem> {
    const results: Array<LiteratureItem> = []
    const text: string = bibtexText

    let pos: number = 0
    while (pos < text.length) {
      // Find next @ at line-start or after whitespace
      const atIdx: number = BibtexParser.findEntryStart(text, pos)
      if (atIdx < 0) {
        break
      }

      // Read entry type word after @
      let typeStart: number = atIdx + 1
      while (typeStart < text.length && (text.charAt(typeStart) === ' ' || text.charAt(typeStart) === '\t')) {
        typeStart++
      }
      let typeEnd: number = typeStart
      while (typeEnd < text.length && ((text.charAt(typeEnd) >= 'a' && text.charAt(typeEnd) <= 'z') ||
        (text.charAt(typeEnd) >= 'A' && text.charAt(typeEnd) <= 'Z'))) {
        typeEnd++
      }
      const entryType: string = text.substring(typeStart, typeEnd).toLowerCase()

      // Skip @comment, @string, @preamble — find the end of their block
      if (entryType === 'comment' || entryType === 'string' || entryType === 'preamble') {
        const openBrace: number = text.indexOf('{', typeEnd)
        if (openBrace >= 0) {
          const closeBrace: number = BibtexParser.findMatchingBraceGlobal(text, openBrace)
          pos = closeBrace >= 0 ? closeBrace + 1 : typeEnd
        } else {
          pos = typeEnd
        }
        continue
      }

      // Find opening { for this entry
      const openIdx: number = text.indexOf('{', typeEnd)
      if (openIdx < 0) {
        pos = typeEnd
        continue
      }

      // Find matching closing }
      const closeIdx: number = BibtexParser.findMatchingBraceGlobal(text, openIdx)
      if (closeIdx < 0) {
        pos = typeEnd
        continue
      }

      // Extract the full entry: "@type{key, ...}"
      const entryText: string = text.substring(atIdx + 1, closeIdx + 1) // skip the @ itself since parse() expects "type{..."
      const item: LiteratureItem = BibtexParser.parse(entryText)
      if (item.title.length > 0 || item.author.length > 0) {
        results.push(item)
      }

      pos = closeIdx + 1
    }

    hilog.info(DOMAIN, TAG, `BibtexParser.parseMultiple: parsed ${results.length.toString()} entries from ${bibtexText.length.toString()} chars`)
    return results
  }

  /**
   * Find the next @ that starts a BibTeX entry (not inside a string value).
   * Simple heuristic: @ preceded by start-of-text, newline, or whitespace.
   */
  private static findEntryStart(text: string, startPos: number): number {
    let pos: number = startPos
    while (pos < text.length) {
      const atIdx: number = text.indexOf('@', pos)
      if (atIdx < 0) {
        return -1
      }
      // Check if this @ is at the start of a line or preceded by whitespace
      if (atIdx === 0) {
        return atIdx
      }
      const prev: string = text.charAt(atIdx - 1)
      if (prev === '\n' || prev === '\r' || prev === ' ' || prev === '\t') {
        return atIdx
      }
      // @ inside a value — skip and continue
      pos = atIdx + 1
    }
    return -1
  }

  /**
   * Find the matching closing brace for an opening brace at openIdx.
   * Handles nested braces { { } }.
   */
  private static findMatchingBraceGlobal(text: string, openIdx: number): number {
    let depth: number = 0
    for (let i: number = openIdx; i < text.length; i++) {
      if (text.charAt(i) === '{') {
        depth++
      } else if (text.charAt(i) === '}') {
        depth--
        if (depth === 0) {
          return i
        }
      }
    }
    return -1
  }

  private static extractFields(body: string): Record<string, string> {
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
        if (pos > keyStart) {
          pos++
        }
        continue
      }

      const key: string = body.substring(keyStart, pos).trim().toLowerCase()
      pos++

      while (pos < body.length && (body.charAt(pos) === ' ' || body.charAt(pos) === '\t')) {
        pos++
      }
      if (pos >= body.length) {
        break
      }

      let value: string = ''
      if (body.charAt(pos) === '{') {
        const valueStart: number = pos + 1
        let depth: number = 1
        pos++
        while (pos < body.length && depth > 0) {
          if (body.charAt(pos) === '{') {
            depth++
          } else if (body.charAt(pos) === '}') {
            depth--
          }
          pos++
        }
        value = body.substring(valueStart, pos - 1)
      } else if (body.charAt(pos) === '"') {
        const valueStart: number = pos + 1
        pos++
        while (pos < body.length && body.charAt(pos) !== '"') {
          pos++
        }
        value = body.substring(valueStart, pos)
        pos++
      } else {
        const valueStart: number = pos
        while (pos < body.length && body.charAt(pos) !== ',' && body.charAt(pos) !== '}' &&
          body.charAt(pos) !== '\n' && body.charAt(pos) !== '\r') {
          pos++
        }
        value = body.substring(valueStart, pos).trim()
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
    let cleaned: string = value
    cleaned = BibtexParser.unescapeLatex(cleaned)
    cleaned = BibtexParser.removeBracedCommands(cleaned)
    cleaned = BibtexParser.unwrapBraces(cleaned)
    cleaned = cleaned.trim()
    return cleaned
  }

  private static removeBracedCommands(s: string): string {
    let result: string = ''
    let i: number = 0
    while (i < s.length) {
      if (s.charAt(i) === '{' && i + 4 < s.length && s.charAt(i + 1) === '\\') {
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
      if (s.charAt(i) === '{') {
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
        if (next === '&' || next === '%' || next === '$' || next === '#' || next === '_') {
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
