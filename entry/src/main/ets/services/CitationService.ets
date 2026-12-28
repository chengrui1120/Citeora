import { LiteratureItem } from '../model/LiteratureItem'
import { AuthorName } from '../utils/AuthorName'
import { JournalAbbrevService } from './JournalAbbrevService'

/**
 * CitationService — Complete citation formatting service.
 *
 * Two categories of formatters:
 * A) Bibliographic Data Serializers (BibTeX, RIS, EndNote XML) — structured data export
 * B) Formatted Bibliography Formatters (APA, MLA, Chicago, Harvard, Vancouver, IEEE, ACS, GB/T) — prose output
 *
 * Each formatter properly dispatches on itemType and uses AuthorName for
 * structured author formatting.
 */
export class CitationService {
  private static doi(value: string): string {
    return value.trim().replace(/^(?:(?:doi:\s*|https?:\/\/(?:dx\.)?doi\.org\/)\s*)+/i, '')
  }

  private static citationType(article: LiteratureItem): string {
    const kind = LiteratureItem.canonicalType(article.itemType)
    if (kind === 'mastersthesis' || kind === 'unclassifiedThesis') return 'thesis'
    return kind === 'online' ? 'webpage' : kind
  }

  private static sentence(value: string, punctuation: string = '.'): string {
    const prose: string = value.trimEnd()
    if (punctuation === ',' && prose.endsWith(',')) return prose
    return prose.length === 0 || /[.?!\u3002\uff01\uff1f]["'\u2019\u201d]?$/.test(prose) ? prose : prose + punctuation
  }

  // Only use on prose ending with an optional field separator. Never
  // rewrite punctuation inside titles, identifiers or serialized records.
  private static finishOptionalFields(value: string): string {
    return /[,;]$/.test(value) ? CitationService.sentence(value.slice(0, -1).trim()) : value
  }

  private static joinSentences(parts: string[]): string {
    const sentences: string[] = []
    for (let i: number = 0; i < parts.length; i++) {
      const value: string = parts[i].trim()
      if (value.length > 0) sentences.push(CitationService.sentence(value))
    }
    return sentences.join(' ')
  }

  private static volumeIssue(article: LiteratureItem): string {
    return article.volume + (article.issue.length > 0 ? '(' + article.issue + ')' : '')
  }


  // ════════════════════════════════════════════════════════════
  //  A) BIBLIOGRAPHIC DATA SERIALIZERS
  // ════════════════════════════════════════════════════════════

  // ── BibTeX ──────────────────────────────────────────────
  static toBibtex(article: LiteratureItem, useAbbrev: boolean = false): string {
    const key: string = article.bibKey && LiteratureItem.validBibKey(article.bibKey) ?
      article.bibKey : CitationService.makeCiteKey(article)
    const lines: string[] = []
    const kind = LiteratureItem.canonicalType(article.itemType)
    const entryType: string = kind === 'mastersthesis' || kind === 'online' ? kind :
      kind === 'unclassifiedThesis' ? 'thesis' : CitationService.bibtexEntryType(kind)
    lines.push('@' + entryType + '{' + key + ',')

    // Author
    if (article.author.length > 0) {
      const authors: AuthorName[] = AuthorName.parseAuthors(article.author)
      const authorStr: string = CitationService.formatAuthorListBibtex(authors)
      lines.push('  author = {' + authorStr + '},')
    }

    // Title — always wrap in double braces for case protection
    if (article.title.length > 0) {
      lines.push('  title = {{' + CitationService.escapeBibtex(article.title) + '}},')
    }

    if (article.place) lines.push('  address = {' + CitationService.escapeBibtex(article.place) + '},')
    if (article.edition) lines.push('  edition = {' + CitationService.escapeBibtex(article.edition) + '},')
    if (article.accessDate) lines.push('  urldate = {' + CitationService.escapeBibtex(article.accessDate) + '},')

    // Booktitle or Journal depending on type
    if (CitationService.citationType(article) === 'conferencePaper' || CitationService.citationType(article) === 'bookChapter') {
      const booktitle: string = article.publication || article.conference
      if (booktitle.length > 0) {
        lines.push('  booktitle = {' + CitationService.escapeBibtex(booktitle) + '},')
      }
      if (CitationService.citationType(article) === 'conferencePaper' && article.conference && article.conference !== booktitle) {
        lines.push('  eventtitle = {' + CitationService.escapeBibtex(article.conference) + '},')
      }
    } else if (CitationService.citationType(article) === 'patent' || CitationService.citationType(article) === 'standard') {
      if (article.publication) {
        lines.push('  number = {' + CitationService.escapeBibtex(article.publication) + '},')
      }
    } else if (CitationService.citationType(article) === 'book' || CitationService.citationType(article) === 'thesis') {
      // Book doesn't have journal
    } else {
      if (article.publication.length > 0) {
        const journalName: string = useAbbrev ? CitationService.abbreviateJournal(article.publication) : article.publication
        lines.push('  journal = {' + CitationService.escapeBibtex(journalName) + '},')
      }
    }

    if (article.year > 0) {
      lines.push('  year = {' + article.year.toString() + '},')
    }
    if (article.volume.length > 0) {
      lines.push('  volume = {' + CitationService.escapeBibtex(article.volume) + '},')
    }
    if (article.issue.length > 0 && !(article.publication && ['patent', 'standard'].includes(entryType))) {
      lines.push('  number = {' + CitationService.escapeBibtex(article.issue) + '},')
    }
    if (article.pages.length > 0) {
      lines.push('  pages = {' + CitationService.escapeBibtex(CitationService.bibtexPages(article.pages)) + '},')
    }
    if (article.publisher.length > 0) {
      lines.push('  publisher = {' + CitationService.escapeBibtex(article.publisher) + '},')
    }
    if (CitationService.citationType(article) === 'thesis') {
      const school: string = article.publisher.length > 0 ? article.publisher : article.publication
      if (school.length > 0) {
        lines.push('  school = {' + CitationService.escapeBibtex(school) + '},')
      }
      const thesisType: string = kind === 'mastersthesis' ? "Master's thesis" :
        kind === 'unclassifiedThesis' ? 'Thesis' : 'Ph.D. thesis'
      lines.push('  type = {' + thesisType + '},')
    }
    if (CitationService.citationType(article) === 'report') {
      const institution: string = article.publisher.length > 0 ? article.publisher : article.publication
      if (institution.length > 0) {
        lines.push('  institution = {' + CitationService.escapeBibtex(institution) + '},')
      }
    }
    if (article.doi.length > 0) {
      lines.push('  doi = {' + CitationService.escapeBibtex(CitationService.doi(article.doi), true) + '},')
    }
    if (article.link.length > 0) {
      lines.push('  url = {' + CitationService.escapeBibtex(article.link, true) + '},')
    }
    if (article.keywords.length > 0) {
      lines.push('  keywords = {' + CitationService.escapeBibtex(article.keywords) + '},')
    }
    if (article.summary.length > 0) {
      lines.push('  abstract = {' + CitationService.escapeBibtex(article.summary) + '},')
    }
    lines.push('}')
    return lines.join('\n')
  }

  // ── RIS ─────────────────────────────────────────────────
  static toRis(article: LiteratureItem, useAbbrev: boolean = false): string {
    const lines: string[] = []
    const ty: string = CitationService.risType(CitationService.citationType(article))
    lines.push('TY  - ' + ty)
    if (article.place) lines.push('CY  - ' + article.place)
    if (article.edition) lines.push('ET  - ' + article.edition)
    if (article.accessDate) lines.push('Y2  - ' + article.accessDate)
    if (LiteratureItem.canonicalType(article.itemType) === 'mastersthesis') lines.push("M3  - Master's thesis")
    else if (LiteratureItem.canonicalType(article.itemType) === 'thesis') lines.push('M3  - Ph.D. thesis')

    // Authors — each as separate AU line
    if (article.author.length > 0) {
      const authors: AuthorName[] = AuthorName.parseAuthors(article.author)
      for (let i: number = 0; i < authors.length; i++) {
        const a: AuthorName = authors[i]
        const formatted: string = a.formatMla() // "Family, Given"
        lines.push('AU  - ' + formatted)
      }
    }

    if (article.title.length > 0) {
      lines.push('TI  - ' + article.title)
    }
    if (article.publication.length > 0) {
      if (CitationService.citationType(article) === 'book') {
        lines.push('T2  - ' + article.publication) // Book series title
      } else if (CitationService.citationType(article) === 'conferencePaper') {
        lines.push('T2  - ' + article.publication)
        if (article.conference && article.conference !== article.publication) lines.push('T3  - ' + article.conference)
      } else {
        const journalName: string = useAbbrev ? CitationService.abbreviateJournal(article.publication) : article.publication
        lines.push('JO  - ' + journalName)
        if (useAbbrev && journalName !== article.publication) {
          lines.push('JF  - ' + article.publication)
        }
      }
    } else if (article.conference.length > 0 && CitationService.citationType(article) === 'conferencePaper') {
      // Conference name exists but publication is empty
      lines.push('T2  - ' + article.conference)
    }
    if (article.year > 0) {
      lines.push('PY  - ' + article.year.toString())
    }
    if (article.volume.length > 0) {
      lines.push('VL  - ' + article.volume)
    }
    if (article.issue.length > 0) {
      lines.push('IS  - ' + article.issue)
    }
    // Pages: split on "-" to SP and EP
    if (article.pages.length > 0) {
      const pagesParts: string[] = article.pages.split('-')
      if (pagesParts.length >= 2) {
        const sp: string = pagesParts[0].trim()
        const ep: string = pagesParts[pagesParts.length - 1].trim()
        if (sp.length > 0) {
          lines.push('SP  - ' + sp)
        }
        if (ep.length > 0) {
          lines.push('EP  - ' + ep)
        }
      } else {
        lines.push('SP  - ' + article.pages)
      }
    }
    if (article.publisher.length > 0) {
      lines.push('PB  - ' + article.publisher)
    }
    if (article.doi.length > 0) {
      lines.push('DO  - ' + CitationService.doi(article.doi))
    }
    if (article.keywords.length > 0) {
      const kws: string[] = article.keywords.split(new RegExp('[;,]'))
      for (let i: number = 0; i < kws.length; i++) {
        const kw: string = kws[i].trim()
        if (kw.length > 0) {
          lines.push('KW  - ' + kw)
        }
      }
    }
    if (article.summary.length > 0) {
      lines.push('AB  - ' + article.summary)
    }
    if (article.link.length > 0) {
      lines.push('UR  - ' + article.link)
    }
    lines.push('ER  - ')
    return lines.map((line: string) => line.replace(/[\r\n]+/g, ' ')).join('\r\n')
  }

  // ── EndNote XML ─────────────────────────────────────────
  static toEndnoteXml(article: LiteratureItem, useAbbrev: boolean = false): string {
    const refType: string = CitationService.endnoteRefType(CitationService.citationType(article))
    const refNum: string = CitationService.endnoteRefNum(CitationService.citationType(article))
    const lines: string[] = []
    lines.push('    <record>')
    lines.push('      <ref-type name="' + refType + '">' + refNum + '</ref-type>')
    if (LiteratureItem.canonicalType(article.itemType) === 'mastersthesis') lines.push("      <type-of-work>Master's thesis</type-of-work>")
    else if (LiteratureItem.canonicalType(article.itemType) === 'thesis') lines.push('      <type-of-work>Ph.D. thesis</type-of-work>')
    else if (LiteratureItem.canonicalType(article.itemType) === 'bookChapter') lines.push('      <type-of-work>Book Chapter</type-of-work>')

    if (article.place) lines.push('      <pub-location>' + CitationService.escapeXml(article.place) + '</pub-location>')
    if (article.edition) lines.push('      <edition>' + CitationService.escapeXml(article.edition) + '</edition>')
    if (article.accessDate) lines.push('      <access-date>' + CitationService.escapeXml(article.accessDate) + '</access-date>')

    // Authors in <contributors><authors><author> structure
    if (article.author.length > 0) {
      const authors: AuthorName[] = AuthorName.parseAuthors(article.author)
      if (authors.length > 0) {
        lines.push('      <contributors>')
        lines.push('        <authors>')
        for (let i: number = 0; i < authors.length; i++) {
          const a: AuthorName = authors[i]
          lines.push('          <author>' + CitationService.escapeXml(a.formatMla()) + '</author>')
        }
        lines.push('        </authors>')
        lines.push('      </contributors>')
      }
    }

    lines.push('      <titles>')
    if (article.title.length > 0) {
      lines.push('        <title>' + CitationService.escapeXml(article.title) + '</title>')
    }
    const category = CitationService.citationType(article)
    const secondary = category === 'conferencePaper' ? article.publication || article.conference :
      (category === 'bookChapter' || category === 'book' ? article.publication : '')
    if (secondary) lines.push('        <secondary-title>' + CitationService.escapeXml(secondary) + '</secondary-title>')
    lines.push('      </titles>')
    if (category === 'conferencePaper' && article.conference) {
      lines.push('      <conference-name>' + CitationService.escapeXml(article.conference) + '</conference-name>')
    }
    if (!secondary) {
      if (article.publication.length > 0) {
        const journalName: string = useAbbrev ? CitationService.abbreviateJournal(article.publication) : article.publication
        lines.push('      <periodical><full-title>' + CitationService.escapeXml(journalName) + '</full-title></periodical>')
        if (useAbbrev && journalName !== article.publication) {
          lines.push('      <alt-periodical><full-title>' + CitationService.escapeXml(article.publication) + '</full-title></alt-periodical>')
        }
      }
    }

    if (article.volume.length > 0) {
      lines.push('      <volume>' + CitationService.escapeXml(article.volume) + '</volume>')
    }
    if (article.issue.length > 0) {
      lines.push('      <number>' + CitationService.escapeXml(article.issue) + '</number>')
    }
    if (article.pages.length > 0) {
      lines.push('      <pages>' + CitationService.escapeXml(article.pages) + '</pages>')
    }
    if (article.year > 0) {
      lines.push('      <dates><year>' + article.year.toString() + '</year></dates>')
    }
    if (article.publisher.length > 0) {
      lines.push('      <publisher>' + CitationService.escapeXml(article.publisher) + '</publisher>')
    }
    if (article.doi.length > 0) {
      lines.push('      <electronic-resource-num>' + CitationService.escapeXml(CitationService.doi(article.doi)) +
        '</electronic-resource-num>')
    }
    if (article.keywords.length > 0) {
      lines.push('      <keywords>')
      const kws: string[] = article.keywords.split(new RegExp('[;,]'))
      for (let i: number = 0; i < kws.length; i++) {
        const kw: string = kws[i].trim()
        if (kw.length > 0) {
          lines.push('        <keyword>' + CitationService.escapeXml(kw) + '</keyword>')
        }
      }
      lines.push('      </keywords>')
    }
    if (article.summary.length > 0) {
      lines.push('      <abstract>' + CitationService.escapeXml(article.summary) + '</abstract>')
    }
    if (article.link.length > 0) {
      lines.push('      <urls><web-urls><url>' + CitationService.escapeXml(article.link) + '</url></web-urls></urls>')
    }
    lines.push('    </record>')
    return lines.join('\n')
  }

  // ── CSL JSON ──────────────────────────────────────────────
  // Keep the original CSL identifiers when unique. When several works have the
  // same author/year/title prefix, qualify *all* of them by stable library ID.
  // Reserve the original names first so a generated suffix cannot alias one.
  static cslIds(articles: LiteratureItem[]): string[] {
    const names = articles.map((item: LiteratureItem): string => CitationService.makeCiteKey(item))
    const used: Set<string> = new Set<string>()
    const repeated: Set<string> = new Set<string>()
    for (const name of names) {
      if (used.has(name)) repeated.add(name)
      used.add(name)
    }
    for (let i: number = 0; i < names.length; i++) {
      if (!repeated.has(names[i])) continue
      const base: string = names[i] + '-' + (articles[i].id > 0 ? articles[i].id : i + 1).toString()
      let id: string = base
      if (used.has(id)) id += '-' + (i + 1).toString()
      while (used.has(id)) id += '-'
      names[i] = id
      used.add(id)
    }
    return names
  }

  static toCslJson(article: LiteratureItem, useAbbrev: boolean = false, id: string = ''): string {
    const cslId: string = id || CitationService.makeCiteKey(article)
    const fields: string[] = []

    fields.push('  "type": "' + CitationService.cslType(CitationService.citationType(article)) + '"')
    fields.push('  "id": "' + CitationService.escapeJson(cslId) + '"')
    if (CitationService.citationType(article) === 'preprint') fields.push('  "genre": "Preprint"')
    if (LiteratureItem.canonicalType(article.itemType) === 'mastersthesis') fields.push('  "genre": "Master\'s thesis"')
    else if (LiteratureItem.canonicalType(article.itemType) === 'thesis') fields.push('  "genre": "Ph.D. thesis"')
    if (article.place) fields.push('  "publisher-place": "' + CitationService.escapeJson(article.place) + '"')
    if (article.edition) fields.push('  "edition": "' + CitationService.escapeJson(article.edition) + '"')
    if (article.accessDate) fields.push('  "accessed": {"literal": "' + CitationService.escapeJson(article.accessDate) + '"}')
    if (article.conference) fields.push('  "event-title": "' + CitationService.escapeJson(article.conference) + '"')

    // Author
    if (article.author.length > 0) {
      const authors: AuthorName[] = AuthorName.parseAuthors(article.author)
      if (authors.length > 0) {
        const authorEntries: string[] = []
        for (let i: number = 0; i < authors.length; i++) {
          const a: AuthorName = authors[i]
          const isChinese: boolean = a.isChinese()
          if (isChinese) {
            // Chinese name: put full name in family, split first char
            const full: string = a.family
            if (full.length > 1) {
              authorEntries.push('    {"family": "' + CitationService.escapeJson(full.charAt(0)) +
                '", "given": "' + CitationService.escapeJson(full.substring(1)) + '"}')
            } else {
              authorEntries.push('    {"family": "' + CitationService.escapeJson(full) + '"}')
            }
          } else if (a.isOrganization) {
            authorEntries.push('    {"literal": "' + CitationService.escapeJson(a.literal) + '"}')
          } else {
            const family: string = CitationService.escapeJson(a.family)
            const given: string = CitationService.escapeJson(a.given)
            if (given.length > 0) {
              authorEntries.push('    {"family": "' + family + '", "given": "' + given + '"}')
            } else {
              authorEntries.push('    {"family": "' + family + '"}')
            }
          }
        }
        fields.push('  "author": [\n' + authorEntries.join(',\n') + '\n  ]')
      }
    }

    if (article.title.length > 0) {
      fields.push('  "title": "' + CitationService.escapeJson(article.title) + '"')
    }
    if (article.publication.length > 0) {
      const journalName: string = useAbbrev ? CitationService.abbreviateJournal(article.publication) : article.publication
      fields.push('  "container-title": "' + CitationService.escapeJson(journalName) + '"')
      if (useAbbrev && journalName !== article.publication) {
        // When abbreviated, put the full title in container-title-short as a reference
        fields.push('  "container-title-short": "' + CitationService.escapeJson(article.publication) + '"')
      } else if (!useAbbrev) {
        const abbrev: string = CitationService.abbreviateJournal(article.publication)
        if (abbrev !== article.publication && abbrev.length > 0) {
          fields.push('  "container-title-short": "' + CitationService.escapeJson(abbrev) + '"')
        }
      }
    }
    if (Number.isFinite(article.year) && article.year > 0) {
      fields.push('  "issued": {"date-parts": [[' + article.year.toString() + ']]}')
    }
    if (article.volume.length > 0) {
      fields.push('  "volume": "' + CitationService.escapeJson(article.volume) + '"')
    }
    if (article.issue.length > 0) {
      fields.push('  "issue": "' + CitationService.escapeJson(article.issue) + '"')
    }
    if (article.pages.length > 0) {
      // CSL uses single hyphen for page ranges
      const cslPages: string = article.pages.replace(/--/g, '-')
      fields.push('  "page": "' + CitationService.escapeJson(cslPages) + '"')
    }
    if (article.doi.length > 0) {
      fields.push('  "DOI": "' + CitationService.escapeJson(CitationService.doi(article.doi)) + '"')
    }
    if (article.publisher.length > 0) {
      fields.push('  "publisher": "' + CitationService.escapeJson(article.publisher) + '"')
    }
    if (article.summary.length > 0) {
      fields.push('  "abstract": "' + CitationService.escapeJson(article.summary) + '"')
    }
    if (article.link.length > 0) {
      fields.push('  "URL": "' + CitationService.escapeJson(article.link) + '"')
    }
    if (article.keywords.length > 0) {
      fields.push('  "keyword": "' + CitationService.escapeJson(article.keywords) + '"')
    }

    return '{\n' + fields.join(',\n') + '\n}'
  }

  // ── Refer/BibIX ──────────────────────────────────────────
  static toRefer(article: LiteratureItem, useAbbrev: boolean = false): string {
    const lines: string[] = []
    lines.push('%0 ' + CitationService.referType(CitationService.citationType(article)))

    if (article.author.length > 0) {
      const authors: AuthorName[] = AuthorName.parseAuthors(article.author)
      for (let i: number = 0; i < authors.length; i++) {
        const a: AuthorName = authors[i]
        const name: string = a.family.length > 0 && a.given.length > 0
          ? a.family + ', ' + a.given
          : (a.family.length > 0 ? a.family : (a.given.length > 0 ? a.given : 'Unknown'))
        lines.push('%A ' + name)
      }
    }

    if (article.title.length > 0) { lines.push('%T ' + article.title) }
    if (article.publication.length > 0) {
      const journalName: string = useAbbrev ? CitationService.abbreviateJournal(article.publication) : article.publication
      lines.push('%J ' + journalName)
    }
    if (article.year > 0) { lines.push('%D ' + article.year.toString()) }
    if (article.volume.length > 0) { lines.push('%V ' + article.volume) }
    if (article.issue.length > 0) { lines.push('%N ' + article.issue) }
    if (article.pages.length > 0) { lines.push('%P ' + article.pages) }
    if (article.doi.length > 0) { lines.push('%R ' + CitationService.doi(article.doi)) }
    if (article.publisher.length > 0) { lines.push('%I ' + article.publisher) }
    if (article.summary.length > 0) { lines.push('%X ' + article.summary) }
    if (article.keywords.length > 0) {
      const kws: string[] = article.keywords.split(new RegExp('[;,]'))
      const trimmed: string[] = []
      for (let i: number = 0; i < kws.length; i++) {
        const kw: string = kws[i].trim()
        if (kw.length > 0) { trimmed.push(kw) }
      }
      lines.push('%K ' + trimmed.join(', '))
    }
    if (article.link.length > 0) { lines.push('%U ' + article.link) }

    return lines.join('\n')
  }

  // ── RefWorks Tagged ──────────────────────────────────────
  static toRefWorks(article: LiteratureItem, useAbbrev: boolean = false): string {
    const lines: string[] = []
    lines.push('RT ' + CitationService.refWorksType(CitationService.citationType(article)))
    lines.push('SR Electronic(1)')

    if (article.author.length > 0) {
      const authors: AuthorName[] = AuthorName.parseAuthors(article.author)
      for (let i: number = 0; i < authors.length; i++) {
        const a: AuthorName = authors[i]
        lines.push('A1 ' + a.family + ',' + a.given)
      }
    }

    if (article.title.length > 0) { lines.push('T1 ' + article.title) }
    if (article.publication.length > 0) {
      const journalName: string = useAbbrev ? CitationService.abbreviateJournal(article.publication) : article.publication
      lines.push('JF ' + journalName)
      if (useAbbrev && journalName !== article.publication) {
        lines.push('JO ' + article.publication)
      }
    }
    if (article.year > 0) { lines.push('YR ' + article.year.toString()) }
    if (article.volume.length > 0) { lines.push('VO ' + article.volume) }
    if (article.issue.length > 0) { lines.push('IS ' + article.issue) }
    if (article.pages.length > 0) {
      const dashIdx: number = article.pages.indexOf('-')
      if (dashIdx >= 0) {
        const sp: string = article.pages.substring(0, dashIdx).trim()
        const ep: string = article.pages.substring(dashIdx + 1).trim()
        if (sp.length > 0) { lines.push('SP ' + sp) }
        if (ep.length > 0) { lines.push('OP ' + ep) }
      } else {
        lines.push('SP ' + article.pages)
      }
    }
    if (article.doi.length > 0) { lines.push('DO ' + CitationService.doi(article.doi)) }
    if (article.publisher.length > 0) { lines.push('PB ' + article.publisher) }
    if (article.summary.length > 0) { lines.push('AB ' + article.summary) }
    if (article.keywords.length > 0) {
      const kws: string[] = article.keywords.split(new RegExp('[;,]'))
      const trimmed: string[] = []
      for (let i: number = 0; i < kws.length; i++) {
        const kw: string = kws[i].trim()
        if (kw.length > 0) { trimmed.push(kw) }
      }
      lines.push('KW ' + trimmed.join('; '))
    }
    if (article.link.length > 0) { lines.push('UL ' + article.link) }

    return lines.join('\n')
  }

  // ── MODS XML ─────────────────────────────────────────────
  static toMods(article: LiteratureItem, useAbbrev: boolean = false): string {
    let xml: string = '<mods version="3.7">\n'
    xml += '  <typeOfResource>text</typeOfResource>\n'
    xml += '  <genre authority="local">' + CitationService.escapeXml(CitationService.citationType(article)) + '</genre>\n'

    if (article.title.length > 0) {
      xml += '  <titleInfo>\n    <title>' + CitationService.escapeXml(article.title) + '</title>\n  </titleInfo>\n'
    }

    // Authors
    if (article.author.length > 0) {
      const authors: AuthorName[] = AuthorName.parseAuthors(article.author)
      for (let i: number = 0; i < authors.length; i++) {
        const a: AuthorName = authors[i]
        xml += '  <name type="personal" usage="primary">\n'
        if (a.family.length > 0) { xml += '    <namePart type="family">' + CitationService.escapeXml(a.family) + '</namePart>\n' }
        if (a.given.length > 0) { xml += '    <namePart type="given">' + CitationService.escapeXml(a.given) + '</namePart>\n' }
        xml += '    <role><roleTerm type="text">author</roleTerm></role>\n'
        xml += '  </name>\n'
      }
    }

    if (article.year > 0) {
      xml += '  <originInfo>\n    <dateIssued>' + article.year.toString() + '</dateIssued>\n  </originInfo>\n'
    }

    if (article.publication.length > 0) {
      const journalName: string = useAbbrev ? CitationService.abbreviateJournal(article.publication) : article.publication
      xml += '  <relatedItem type="host">\n'
      xml += '    <titleInfo><title>' + CitationService.escapeXml(journalName) + '</title></titleInfo>\n'
      if (useAbbrev && journalName !== article.publication) {
        xml += '    <titleInfo type="abbreviated"><title>' + CitationService.escapeXml(article.publication) + '</title></titleInfo>\n'
      }
      if (article.volume.length > 0) {
        xml += '    <part><detail type="volume"><number>' + CitationService.escapeXml(article.volume) + '</number></detail></part>\n'
      }
      if (article.issue.length > 0) {
        xml += '    <part><detail type="issue"><number>' + CitationService.escapeXml(article.issue) + '</number></detail></part>\n'
      }
      if (article.pages.length > 0) {
        const startPage: string = article.pages.split('-')[0].trim()
        if (startPage.length > 0) {
          xml += '    <part><extent unit="pages"><start>' + CitationService.escapeXml(startPage) + '</start></extent></part>\n'
        }
      }
      xml += '  </relatedItem>\n'
    }

    if (article.doi.length > 0) { xml += '  <identifier type="doi">' + CitationService.escapeXml(CitationService.doi(article.doi)) + '</identifier>\n' }
    if (article.link.length > 0) { xml += '  <identifier type="uri">' + CitationService.escapeXml(article.link) + '</identifier>\n' }
    if (article.summary.length > 0) { xml += '  <abstract>' + CitationService.escapeXml(article.summary) + '</abstract>\n' }
    if (article.keywords.length > 0) {
      const kws: string[] = article.keywords.split(new RegExp('[;,]'))
      for (let i: number = 0; i < kws.length; i++) {
        const kw: string = kws[i].trim()
        if (kw.length > 0) {
          xml += '  <subject><topic>' + CitationService.escapeXml(kw) + '</topic></subject>\n'
        }
      }
    }

    xml += '</mods>'
    return xml
  }

  // ── COinS ────────────────────────────────────────────────
  static toCoins(article: LiteratureItem, useAbbrev: boolean = false): string {
    const params: string[] = []
    params.push('ctx_ver=Z39.88-2004')
    params.push('rft_val_fmt=' + encodeURIComponent('info:ofi/fmt:kev:mtx:journal'))
    params.push('rfr_id=' + encodeURIComponent('info:sid/zotero.org:1'))

    const genre: string = (CitationService.citationType(article) === 'book' || CitationService.citationType(article) === 'bookChapter')
      ? 'book' : 'article'
    params.push('rft.genre=' + genre)

    if (article.title.length > 0) { params.push('rft.atitle=' + encodeURIComponent(article.title)) }
    if (article.publication.length > 0) {
      const journalName: string = useAbbrev ? CitationService.abbreviateJournal(article.publication) : article.publication
      params.push('rft.jtitle=' + encodeURIComponent(journalName))
    }
    if (article.year > 0) { params.push('rft.date=' + article.year.toString()) }

    if (article.author.length > 0) {
      const authors: AuthorName[] = AuthorName.parseAuthors(article.author)
      for (let i: number = 0; i < authors.length; i++) {
        const a: AuthorName = authors[i]
        if (a.family.length > 0) { params.push('rft.aulast=' + encodeURIComponent(a.family)) }
        if (a.given.length > 0) { params.push('rft.aufirst=' + encodeURIComponent(a.given)) }
      }
    }

    if (article.volume.length > 0) { params.push('rft.volume=' + encodeURIComponent(article.volume)) }
    if (article.issue.length > 0) { params.push('rft.issue=' + encodeURIComponent(article.issue)) }
    if (article.pages.length > 0) { params.push('rft.pages=' + encodeURIComponent(article.pages)) }
    if (article.doi.length > 0) { params.push('rft_id=' + encodeURIComponent('info:doi/' + CitationService.doi(article.doi))) }
    if (article.link.length > 0) { params.push('rft_id=' + encodeURIComponent(article.link)) }

    const ctx: string = params.join('&')
    return '<span class="Z3988" title="' + ctx + '">' + CitationService.escapeXml(article.title.length > 0 ? article.title : 'Untitled') + '</span>'
  }

  // ── Plain Text ───────────────────────────────────────────
  static toPlainText(article: LiteratureItem, index: number): string {
    const num: string = index >= 0 ? '[' + (index + 1).toString() + '] ' : ''
    const authors: AuthorName[] = CitationService.getAuthors(article)

    let authorStr: string = ''
    if (authors.length === 0) {
      authorStr = ''
    } else if (authors.length === 1) {
      authorStr = authors[0].family + ', ' + AuthorName.getInitials(authors[0].given, true, true)
    } else if (authors.length <= 6) {
      const parts: string[] = []
      for (let i: number = 0; i < authors.length; i++) {
        const name: string = authors[i].family + ', ' + AuthorName.getInitials(authors[i].given, true, true)
        if (i === authors.length - 1) {
          parts.push('& ' + name)
        } else {
          parts.push(name)
        }
      }
      authorStr = parts.join(', ')
    } else {
      authorStr = authors[0].family + ', ' + AuthorName.getInitials(authors[0].given, true, true) + ', et al.'
    }

    const parts: string[] = []
    if (authorStr.length > 0) parts.push(authorStr.trim().replace(/,$/, ''))
    if (article.year > 0) parts.push('(' + article.year.toString() + ')')
    if (article.title.length > 0) parts.push(CitationService.sentence(article.title))
    const source: string[] = []
    if (article.publication.length > 0) source.push(article.publication)
    const volume: string = CitationService.volumeIssue(article)
    if (volume.length > 0) source.push(volume)
    if (article.pages.length > 0) source.push(article.pages)
    if (source.length > 0) parts.push(CitationService.sentence(source.join(', ')))
    if (article.doi.length > 0) parts.push('https://doi.org/' + CitationService.doi(article.doi))
    else if (article.link.length > 0) parts.push(article.link)
    return num + parts.join(' ')
  }

  /**
   * Single-article Plain Text (no index number).
   */
  static toPlainTextSingle(article: LiteratureItem): string {
    return CitationService.toPlainText(article, -1)
  }

  // ════════════════════════════════════════════════════════════
  //  B) FORMATTED BIBLIOGRAPHY FORMATTERS (Plain Text)
  // ════════════════════════════════════════════════════════════

  // ── APA 7th Edition ─────────────────────────────────────
  static toApa(article: LiteratureItem): string {
    const type: string = CitationService.citationType(article)
    if (type === 'book') {
      return CitationService.apaBook(article)
    }
    if (type === 'bookChapter') {
      return CitationService.apaBookChapter(article)
    }
    if (type === 'conferencePaper') {
      return CitationService.apaConference(article)
    }
    if (type === 'thesis') {
      return CitationService.apaThesis(article)
    }
    if (type === 'webpage') {
      return CitationService.apaWebpage(article)
    }
    if (type === 'report') {
      return CitationService.apaReport(article)
    }
    // Default: journal article
    return CitationService.apaJournal(article)
  }

  static toApaHtml(article: LiteratureItem): string {
    return CitationService.htmlReference(article, CitationService.toApa(article), 1)
  }

  // ── MLA 9th Edition ─────────────────────────────────────
  static toMla(article: LiteratureItem): string {
    const type: string = CitationService.citationType(article)
    if (type === 'book') {
      return CitationService.mlaBook(article)
    }
    if (type === 'bookChapter') {
      return CitationService.mlaBookChapter(article)
    }
    if (type === 'conferencePaper') {
      return CitationService.mlaConference(article)
    }
    if (type === 'webpage') {
      return CitationService.mlaWebpage(article)
    }
    return CitationService.mlaJournal(article)
  }

  static toMlaHtml(article: LiteratureItem): string {
    return CitationService.htmlReference(article, CitationService.toMla(article), 2)
  }

  // ── Chicago 17th Edition ────────────────────────────────
  static toChicago(article: LiteratureItem): string {
    const type: string = CitationService.citationType(article)
    if (type === 'book') {
      return CitationService.chicagoBook(article)
    }
    if (type === 'bookChapter') {
      return CitationService.chicagoBookChapter(article)
    }
    if (type === 'conferencePaper') {
      return CitationService.chicagoConference(article)
    }
    if (type === 'thesis') {
      return CitationService.chicagoThesis(article)
    }
    if (type === 'webpage') {
      return CitationService.chicagoWebpage(article)
    }
    return CitationService.chicagoJournal(article)
  }

  static toChicagoHtml(article: LiteratureItem): string {
    return CitationService.htmlReference(article, CitationService.toChicago(article), 3)
  }

  // ── Harvard ─────────────────────────────────────────────
  static toHarvard(article: LiteratureItem): string {
    const type: string = CitationService.citationType(article)
    if (type === 'book') {
      return CitationService.harvardBook(article)
    }
    if (type === 'bookChapter') {
      return CitationService.harvardBookChapter(article)
    }
    if (type === 'conferencePaper') {
      return CitationService.harvardConference(article)
    }
    if (type === 'webpage') {
      return CitationService.harvardWebpage(article)
    }
    return CitationService.harvardJournal(article)
  }

  static toHarvardHtml(article: LiteratureItem): string {
    return CitationService.htmlReference(article, CitationService.toHarvard(article), 4)
  }

  // ── Vancouver / ICMJE ───────────────────────────────────
  static toVancouver(article: LiteratureItem): string {
    const type: string = CitationService.citationType(article)
    if (type === 'book') {
      return CitationService.vancouverBook(article)
    }
    if (type === 'bookChapter') {
      return CitationService.vancouverBookChapter(article)
    }
    if (type === 'conferencePaper') {
      return CitationService.vancouverConference(article)
    }
    if (type === 'thesis') {
      return CitationService.vancouverThesis(article)
    }
    if (type === 'webpage') {
      return CitationService.vancouverWebpage(article)
    }
    return CitationService.vancouverJournal(article)
  }

  static toVancouverHtml(article: LiteratureItem): string {
    return CitationService.htmlReference(article, CitationService.toVancouver(article), 5)
  }

  // ── IEEE ────────────────────────────────────────────────
  static toIeee(article: LiteratureItem): string {
    return CitationService.toIeeeWithIndex(article, -1)
  }

  static toIeeeWithIndex(article: LiteratureItem, index: number): string {
    const type: string = CitationService.citationType(article)
    let prefix: string = ''
    if (index >= 0) {
      prefix = '[' + (index + 1).toString() + '] '
    }
    let body: string = ''
    if (type === 'book') {
      body = CitationService.ieeeBook(article)
    } else if (type === 'bookChapter') {
      body = CitationService.ieeeBookChapter(article)
    } else if (type === 'conferencePaper') {
      body = CitationService.ieeeConference(article)
    } else if (type === 'thesis') {
      body = CitationService.ieeeThesis(article)
    } else if (type === 'webpage') {
      body = CitationService.ieeeWebpage(article)
    } else {
      body = CitationService.ieeeJournal(article)
    }
    return prefix + body
  }

  static toIeeeHtml(article: LiteratureItem): string {
    return CitationService.htmlReference(article, CitationService.toIeee(article), 6)
  }

  // ── ACS ─────────────────────────────────────────────────
  static toAcs(article: LiteratureItem): string {
    const type: string = CitationService.citationType(article)
    if (type === 'book') {
      return CitationService.acsBook(article)
    }
    if (type === 'bookChapter') {
      return CitationService.acsBookChapter(article)
    }
    if (type === 'conferencePaper') {
      return CitationService.acsConference(article)
    }
    return CitationService.acsJournal(article)
  }

  static toAcsHtml(article: LiteratureItem): string {
    return CitationService.htmlReference(article, CitationService.toAcs(article), 7)
  }

  // ── GB/T 7714-2015 ─────────────────────────────────────
  static toGbt7714(article: LiteratureItem): string {
    const type: string = CitationService.citationType(article)
    const isOnline: boolean = article.link.length > 0
    if (type === 'book') {
      return CitationService.gbtBook(article, isOnline)
    }
    if (type === 'bookChapter') {
      return CitationService.gbtBookChapter(article, isOnline)
    }
    if (type === 'conferencePaper') {
      return CitationService.gbtConference(article, isOnline)
    }
    if (type === 'thesis') {
      return CitationService.gbtThesis(article, isOnline)
    }
    if (type === 'report') {
      return CitationService.gbtReport(article, isOnline)
    }
    if (type === 'standard') {
      return CitationService.gbtStandard(article, isOnline)
    }
    if (type === 'patent') {
      return CitationService.gbtPatent(article)
    }
    if (type === 'webpage') {
      return CitationService.gbtWebpage(article)
    }
    return CitationService.gbtJournal(article, isOnline)
  }

  static toGbt7714Html(article: LiteratureItem): string {
    return CitationService.toGbt7714(article)
  }

  // ════════════════════════════════════════════════════════════
  //  BATCH EXPORT
  // ════════════════════════════════════════════════════════════

  static formatArticles(articles: Array<LiteratureItem>, formatIndex: number, useAbbrev: boolean = false): string {
    const parts: string[] = []
    const ids: string[] = formatIndex === 11 ? CitationService.cslIds(articles) : []
    for (let i: number = 0; i < articles.length; i++) {
      const formatted: string = CitationService.formatSingle(articles[i], formatIndex, i, useAbbrev, ids[i] ?? '')
      parts.push(formatted)
    }
    if (formatIndex === 0 || formatIndex === 9 || formatIndex === 12 || formatIndex === 13) {
      // BibTeX / RIS / Refer / RefWorks: double newline between entries
      return parts.join('\n\n')
    }
    if (formatIndex === 10) {
      // EndNote XML: join records inside a single <xml><records> wrapper
      return '<?xml version="1.0" encoding="UTF-8"?>\n<xml>\n  <records>\n' +
        parts.join('\n') +
        '\n  </records>\n</xml>'
    }
    if (formatIndex === 11) {
      // CSL JSON: wrap in array
      return '[' + parts.join(',\n') + ']'
    }
    if (formatIndex === 14) {
      // MODS XML: wrap in modsCollection
      return '<?xml version="1.0" encoding="UTF-8"?>\n<modsCollection xmlns="http://www.loc.gov/mods/v3">\n' +
        parts.join('\n') +
        '\n</modsCollection>'
    }
    // Text formats (APA, MLA, Chicago, Harvard, Vancouver, IEEE, ACS, GB/T, COinS, Plain Text): blank line between entries
    return parts.join('\n\n')
  }

  static formatArticlesHtml(articles: Array<LiteratureItem>, formatIndex: number, useAbbrev: boolean = false): string {
    if (formatIndex === 0 || (formatIndex >= 9 && formatIndex <= 15)) {
      return '<pre>' + CitationService.escapeXml(CitationService.formatArticles(articles, formatIndex, useAbbrev)) + '</pre>'
    }
    const parts: string[] = []
    for (let i: number = 0; i < articles.length; i++) {
      const item = articles[i]
      const text = CitationService.formatSingle(item, formatIndex, i, useAbbrev)
      parts.push(CitationService.htmlReference(item, text, formatIndex))
    }
    return parts.join('\n')
  }

  private static htmlReference(item: LiteratureItem, text: string, format: number): string {
    // Locate runs in the plain reference first. Never substitute metadata into
    // markup that has already been generated, including inside href attributes.
    const doi = item.doi.trim()
    const doiPos = doi ? text.lastIndexOf(doi) : -1
    const url = 'https://doi.org/' + CitationService.doi(doi)
    const start = doiPos < 0 ? text.length : text.endsWith(url, doiPos + doi.length) ?
      doiPos + doi.length - url.length : doiPos
    const source = text.substring(0, start)
    const book = CitationService.citationType(item) === 'book'
    const journal = (book ? item.title : item.publication).trim()
    const pos = journal && format !== 16 ? source.lastIndexOf(journal) : -1
    let content = ''
    if (pos >= 0 && (book || !item.title || pos >= source.indexOf(item.title) + item.title.length)) {
      const rest = source.slice(pos + journal.length)
      const volume = ', ' + item.volume.trim()
      const extra = !book && format === 1 && volume.length > 2 && rest.startsWith(volume) ? volume.length : 0
      const end = pos + journal.length + extra
      content = CitationService.escapeXml(source.slice(0, pos)) + '<i>' +
        CitationService.escapeXml(source.slice(pos, end)) + '</i>' + CitationService.escapeXml(source.slice(end))
    } else {
      content = CitationService.escapeXml(source)
    }
    if (doiPos >= 0) {
      const end = doiPos + doi.length
      content += '<a href="' + CitationService.escapeXml(url) + '">' +
        CitationService.escapeXml(text.slice(start, end)) + '</a>' + CitationService.escapeXml(text.slice(end))
    }
    return '<p style="margin:0 0 6pt 1.5em;text-indent:-1.5em">' +
      content.replace(/\r\n?|\n/g, '<br>') + '</p>'
  }

  static getFileExtension(formatIndex: number): string {
    if (formatIndex === 0) { return '.bib' }
    if (formatIndex === 9) { return '.ris' }
    if (formatIndex === 10) { return '.xml' }
    if (formatIndex === 11) { return '.json' }
    if (formatIndex === 12) { return '.txt' }
    if (formatIndex === 13) { return '.txt' }
    if (formatIndex === 14) { return '.xml' }
    if (formatIndex === 15) { return '.html' }
    if (formatIndex === 16) { return '.txt' }
    return '.txt'
  }

  // ════════════════════════════════════════════════════════════
  //  PRIVATE HELPERS — TYPE MAPPING
  // ════════════════════════════════════════════════════════════

  private static bibtexEntryType(itemType: string): string {
    if (itemType === 'journalArticle') { return 'article' }
    if (itemType === 'book') { return 'book' }
    if (itemType === 'bookChapter') { return 'incollection' }
    if (itemType === 'conferencePaper') { return 'inproceedings' }
    if (itemType === 'thesis') { return 'phdthesis' }
    if (itemType === 'report') { return 'techreport' }
    if (itemType === 'patent') return 'patent'
    if (/^[a-z]+$/.test(itemType) && !/^(comment|string|preamble)$/.test(itemType)) return itemType
    return 'misc'
  }

  private static risType(itemType: string): string {
    if (itemType === 'journalArticle') { return 'JOUR' }
    if (itemType === 'book') { return 'BOOK' }
    if (itemType === 'bookChapter') { return 'CHAP' }
    if (itemType === 'conferencePaper') { return 'CONF' }
    if (itemType === 'thesis') { return 'THES' }
    if (itemType === 'report') { return 'RPRT' }
    if (itemType === 'standard') { return 'STD' }
    if (itemType === 'patent') { return 'PAT' }
    if (itemType === 'dataset') return 'DATA'
    if (itemType === 'software') return 'COMP'
    if (itemType === 'preprint') return 'UNPB'
    if (itemType === 'webpage') { return 'ELEC' }
    return 'GEN'
  }

  private static endnoteRefType(itemType: string): string {
    if (itemType === 'journalArticle') { return 'Journal Article' }
    if (itemType === 'book') { return 'Book' }
    if (itemType === 'bookChapter') { return 'Book Section' }
    if (itemType === 'conferencePaper') { return 'Conference Proceedings' }
    if (itemType === 'thesis') { return 'Thesis' }
    if (itemType === 'report') { return 'Report' }
    if (itemType === 'standard') { return 'Standard' }
    if (itemType === 'patent') { return 'Patent' }
    if (itemType === 'misc') { return 'Generic' }
    if (itemType === 'webpage') { return 'Web Page' }
    if (itemType === 'dataset') return 'Dataset'
    if (itemType === 'software') return 'Computer Program'
    if (itemType === 'preprint') return 'Preprint'
    return 'Generic'
  }

  private static endnoteRefNum(itemType: string): string {
    if (itemType === 'journalArticle') { return '17' }
    if (itemType === 'book') { return '1' }
    if (itemType === 'bookChapter') { return '5' }
    if (itemType === 'conferencePaper') { return '10' }
    if (itemType === 'thesis') { return '32' }
    if (itemType === 'report') { return '14' }
    if (itemType === 'standard') { return '39' }
    if (itemType === 'patent') { return '26' }
    if (itemType === 'misc') { return '13' }
    if (itemType === 'webpage') { return '16' }
    if (itemType === 'software') return '9'
    return '13'
  }

  // ════════════════════════════════════════════════════════════
  //  IN-TEXT CITATION
  // ════════════════════════════════════════════════════════════

  /**
   * Format an in-text citation for a single article.
   *
   * Numeric styles (数字制): [1] or (1) depending on style
   * Author-date styles (作者-年份制): (Smith, 2024) or (Smith & Doe, 2024) etc.
   * MLA: (Smith 421) — author + page number
   *
   * @param article - The literature item
   * @param formatIndex - Format index (0-21, same as bibliography)
   * @param index - Citation number (0-based, used for numeric styles)
   * @returns In-text citation string
   */
  static formatInTextCitation(article: LiteratureItem, formatIndex: number, index: number): string {
    switch (formatIndex) {
      // Data formats — no in-text citation, return empty
      case 0:  // BibTeX
      case 9:  // RIS
      case 10: // EndNote XML
      case 11: // CSL JSON
      case 12: // Refer
      case 13: // RefWorks
      case 14: // MODS
      case 15: // COinS
      case 16: // Plain Text
        return ''

      // Numeric styles — number in brackets/parens
      case 6:  // IEEE: [1]
        return '[' + (index + 1).toString() + ']'
      case 7:  // ACS: (1)
        return '(' + (index + 1).toString() + ')'
      case 5:  // Vancouver: (1)
        return '(' + (index + 1).toString() + ')'
      case 17: // Nature: [1] (superscript in real use, plain text here)
        return '[' + (index + 1).toString() + ']'
      case 18: // AIP: [1]
        return '[' + (index + 1).toString() + ']'
      case 19: // AMA: [1] (superscript in real use, plain text here)
        return '[' + (index + 1).toString() + ']'
      case 8:  // GB/T 7714 顺序编码: [1]
        return '[' + (index + 1).toString() + ']'
      case 20: // Chicago Notes: 1. (note number)
        return (index + 1).toString() + '.'

      // Author-date styles
      case 1:  // APA
        return CitationService.inTextApa(article)
      case 3:  // Chicago Author-Date
        return CitationService.inTextChicagoAd(article)
      case 4:  // Harvard
        return CitationService.inTextHarvard(article)
      case 2:  // MLA
        return CitationService.inTextMla(article)
      case 21: // GB/T Author-Date
        return CitationService.inTextGbtAuthorDate(article)

      default:
        return '[' + (index + 1).toString() + ']'
    }
  }

  /**
   * Format in-text citations for multiple articles.
   * Numeric styles: [1, 2, 3] or (1, 2, 3)
   * Author-date styles: (Smith, 2024; Doe, 2024)
   *
   * @param articles - Array of literature items
   * @param formatIndex - Format index
   * @returns Combined in-text citation string
   */
  static formatInTextCitations(articles: Array<LiteratureItem>, formatIndex: number): string {
    if (articles.length === 0) {
      return ''
    }
    if (articles.length === 1) {
      return CitationService.formatInTextCitation(articles[0], formatIndex, 0)
    }

    // Data formats — no in-text citation
    if (formatIndex === 0 || formatIndex === 9 || formatIndex === 10 ||
      formatIndex === 11 || formatIndex === 12 || formatIndex === 13 ||
      formatIndex === 14 || formatIndex === 15 || formatIndex === 16) {
      return ''
    }

    // Numeric styles: combine into single bracketed expression
    const isNumeric: boolean = formatIndex === 6 || formatIndex === 7 || formatIndex === 5 ||
      formatIndex === 17 || formatIndex === 18 || formatIndex === 19 ||
      formatIndex === 8 || formatIndex === 20

    if (isNumeric) {
      const nums: string[] = []
      for (let i: number = 0; i < articles.length; i++) {
        nums.push((i + 1).toString())
      }

      // Determine bracket style from first citation
      if (formatIndex === 7 || formatIndex === 5) {
        // ACS / Vancouver: (1, 2, 3)
        return '(' + nums.join(', ') + ')'
      }
      if (formatIndex === 20) {
        // Chicago Notes: 1, 2, 3
        return nums.join(', ')
      }
      // IEEE / Nature / AIP / AMA / GB/T 7714: [1, 2, 3]
      return '[' + nums.join(', ') + ']'
    }

    // Author-date styles: combine with semicolons inside one set of parens
    const citations: string[] = []
    for (let i: number = 0; i < articles.length; i++) {
      const citation: string = CitationService.formatInTextCitation(articles[i], formatIndex, i)
      // Strip outer parens from individual citations to combine: (Smith, 2024) → Smith, 2024
      const inner: string = citation.replace(/^\(/, '').replace(/\)$/, '')
      citations.push(inner)
    }
    return '(' + citations.join('; ') + ')'
  }

  // ── Author-Date In-Text Formatters ─────────────────────────

  /**
   * APA in-text: (Smith, 2024) / (Smith & Doe, 2024) / (Smith et al., 2024)
   */
  private static inTextApa(article: LiteratureItem): string {
    const authors: AuthorName[] = CitationService.getAuthors(article)
    const year: string = CitationService.yearStr(article.year)

    if (authors.length === 0) {
      return '("' + article.title.substring(0, 30) + '...", ' + year + ')'
    }

    const isChinese: boolean = authors[0].isChinese()

    if (authors.length === 1) {
      const name: string = isChinese ? authors[0].literal : authors[0].formatApaShort()
      return '(' + name + ', ' + year + ')'
    }
    if (authors.length === 2) {
      if (isChinese) {
        return '(' + authors[0].literal + ' & ' + authors[1].literal + ', ' + year + ')'
      }
      return '(' + authors[0].formatApaShort() + ' & ' + authors[1].formatApaShort() + ', ' + year + ')'
    }
    // 3+ authors
    const first: string = isChinese ? authors[0].literal : authors[0].formatApaShort()
    const etAl: string = isChinese ? '等' : 'et al.'
    return '(' + first + ' ' + etAl + ', ' + year + ')'
  }

  /**
   * Chicago Author-Date in-text: (Smith 2024) / (Smith and Doe 2024) / (Smith et al. 2024)
   * Note: Chicago AD uses no comma between author and year, and "and" not "&"
   */
  private static inTextChicagoAd(article: LiteratureItem): string {
    const authors: AuthorName[] = CitationService.getAuthors(article)
    const year: string = CitationService.yearStr(article.year)

    if (authors.length === 0) {
      return '("' + article.title.substring(0, 20) + '", ' + year + ')'
    }

    const isChinese: boolean = authors[0].isChinese()

    if (authors.length === 1) {
      const name: string = isChinese ? authors[0].literal : authors[0].formatApaShort()
      return '(' + name + ' ' + year + ')'
    }
    if (authors.length === 2) {
      if (isChinese) {
        return '(' + authors[0].literal + '和' + authors[1].literal + ' ' + year + ')'
      }
      return '(' + authors[0].formatApaShort() + ' and ' + authors[1].formatApaShort() + ' ' + year + ')'
    }
    const first: string = isChinese ? authors[0].literal : authors[0].formatApaShort()
    const etAl: string = isChinese ? '等' : 'et al.'
    return '(' + first + ' ' + etAl + ' ' + year + ')'
  }

  /**
   * Harvard in-text: (Smith, 2024) / (Smith and Doe, 2024) / (Smith et al., 2024)
   * Similar to APA but uses "and" not "&"
   */
  private static inTextHarvard(article: LiteratureItem): string {
    const authors: AuthorName[] = CitationService.getAuthors(article)
    const year: string = CitationService.yearStr(article.year)

    if (authors.length === 0) {
      return '(Anon., ' + year + ')'
    }

    const isChinese: boolean = authors[0].isChinese()

    if (authors.length === 1) {
      const name: string = isChinese ? authors[0].literal : authors[0].formatApaShort()
      return '(' + name + ', ' + year + ')'
    }
    if (authors.length === 2) {
      if (isChinese) {
        return '(' + authors[0].literal + '和' + authors[1].literal + ', ' + year + ')'
      }
      return '(' + authors[0].formatApaShort() + ' and ' + authors[1].formatApaShort() + ', ' + year + ')'
    }
    const first: string = isChinese ? authors[0].literal : authors[0].formatApaShort()
    const etAl: string = isChinese ? '等' : 'et al.'
    return '(' + first + ' ' + etAl + ', ' + year + ')'
  }

  /**
   * MLA in-text: (Smith 421) / (Smith and Doe 421) / (Smith et al. 421)
   * Uses page number instead of year
   */
  private static inTextMla(article: LiteratureItem): string {
    const authors: AuthorName[] = CitationService.getAuthors(article)
    // MLA uses the first page number, not year
    let page: string = ''
    if (article.pages.length > 0) {
      const dashIdx: number = article.pages.indexOf('-')
      if (dashIdx >= 0) {
        page = article.pages.substring(0, dashIdx)
      } else {
        page = article.pages
      }
    }

    if (authors.length === 0) {
      return '("' + article.title.substring(0, 20) + '")'
    }

    const isChinese: boolean = authors[0].isChinese()

    if (authors.length === 1) {
      const name: string = isChinese ? authors[0].literal : authors[0].formatApaShort()
      if (page.length > 0) {
        return '(' + name + ' ' + page + ')'
      }
      return '(' + name + ')'
    }
    if (authors.length === 2) {
      if (isChinese) {
        const n1: string = authors[0].literal
        const n2: string = authors[1].literal
        if (page.length > 0) {
          return '(' + n1 + '和' + n2 + ' ' + page + ')'
        }
        return '(' + n1 + '和' + n2 + ')'
      }
      const n1: string = authors[0].formatApaShort()
      const n2: string = authors[1].formatApaShort()
      if (page.length > 0) {
        return '(' + n1 + ' and ' + n2 + ' ' + page + ')'
      }
      return '(' + n1 + ' and ' + n2 + ')'
    }
    // 3+ authors
    const first: string = isChinese ? authors[0].literal : authors[0].formatApaShort()
    const etAl: string = isChinese ? '等' : 'et al.'
    if (page.length > 0) {
      return '(' + first + ' ' + etAl + ' ' + page + ')'
    }
    return '(' + first + ' ' + etAl + ')'
  }

  /**
   * GB/T Author-Date in-text: (SMITH, 2024) / (张伟, 2024) / (SMITH et al., 2024) / (张伟等, 2024)
   */
  private static inTextGbtAuthorDate(article: LiteratureItem): string {
    const authors: AuthorName[] = CitationService.getAuthors(article)
    const year: string = CitationService.yearStr(article.year)

    if (authors.length === 0) {
      return '(' + year + ')'
    }

    const isChinese: boolean = authors[0].isChinese()

    if (isChinese) {
      const name: string = authors[0].literal
      if (authors.length === 1) {
        return '(' + name + ', ' + year + ')'
      }
      return '(' + name + '等, ' + year + ')'
    }

    // English: uppercase surname
    const lastName: string = authors[0].family.toUpperCase()
    if (authors.length === 1) {
      return '(' + lastName + ', ' + year + ')'
    }
    if (authors.length <= 3) {
      return '(' + lastName + ' et al., ' + year + ')'
    }
    return '(' + lastName + ' et al., ' + year + ')'
  }

  private static gbtTypeMarker(itemType: string, isOnline: boolean): string {
    let marker: string = '[J]'
    if (itemType === 'journalArticle') { marker = '[J]' }
    else if (itemType === 'book') { marker = '[M]' }
    else if (itemType === 'bookChapter') { marker = '[M]' }
    else if (itemType === 'conferencePaper') { marker = '[C]' }
    else if (itemType === 'thesis') { marker = '[D]' }
    else if (itemType === 'report') { marker = '[R]' }
    else if (itemType === 'standard') { marker = '[S]' }
    else if (itemType === 'patent') { marker = '[P]' }
    else if (itemType === 'webpage') { marker = '[EB/OL]' }
    else if (itemType === 'dataset') marker = '[DS]'
    else if (itemType === 'software') marker = '[CP]'
    else if (itemType === 'preprint') marker = '[PP]'
    else { marker = '[Z]' }

    if (isOnline && itemType !== 'webpage') {
      // Append /OL for online versions
      marker = marker.substring(0, marker.length - 1) + '/OL]'
    }
    return marker
  }

  private static cslType(itemType: string): string {
    if (itemType === 'journalArticle') { return 'article-journal' }
    if (itemType === 'book') { return 'book' }
    if (itemType === 'bookChapter') { return 'chapter' }
    if (itemType === 'conferencePaper') { return 'paper-conference' }
    if (itemType === 'thesis') { return 'thesis' }
    if (itemType === 'report') { return 'report' }
    if (itemType === 'webpage') { return 'webpage' }
    if (itemType === 'standard' || itemType === 'dataset' || itemType === 'software') return itemType
    if (itemType === 'preprint') return 'article'
    if (itemType === 'patent') { return 'patent' }
    return 'document'
  }

  private static referType(itemType: string): string {
    if (itemType === 'journalArticle') { return 'Journal Article' }
    if (itemType === 'book') { return 'Book' }
    if (itemType === 'bookChapter') { return 'Book Section' }
    if (itemType === 'conferencePaper') { return 'Conference Paper' }
    if (itemType === 'thesis') { return 'Thesis' }
    if (itemType === 'report') { return 'Report' }
    if (itemType === 'webpage') { return 'Web Page' }
    if (itemType === 'standard') { return 'Standard' }
    if (itemType === 'patent') { return 'Patent' }
    return 'Document'
  }

  private static refWorksType(itemType: string): string {
    if (itemType === 'journalArticle') { return 'Journal Article' }
    if (itemType === 'book') { return 'Book, Whole' }
    if (itemType === 'bookChapter') { return 'Book Section' }
    if (itemType === 'conferencePaper') { return 'Conference Paper' }
    if (itemType === 'thesis') { return 'Dissertation/Thesis' }
    if (itemType === 'report') { return 'Report' }
    if (itemType === 'webpage') { return 'Web Page' }
    if (itemType === 'standard') { return 'Report' }
    if (itemType === 'patent') { return 'Patent' }
    return 'Generic'
  }

  // ════════════════════════════════════════════════════════════
  //  PRIVATE HELPERS — ESCAPING
  // ════════════════════════════════════════════════════════════

  private static escapeBibtex(s: string, verbatim: boolean = false): string {
    // Preserve URL fragments, query separators and percent encoding in
    // verbatim fields while protecting the enclosing BibTeX delimiters.
    const special = verbatim ? /[\\{}]/g : /[\\&%$#_{}]/g
    return s.replace(special, (char: string): string =>
      char === '\\' ? '\\textbackslash{}' : '\\' + char)
  }

  private static escapeXml(s: string): string {
    let result: string = s
    result = CitationService.replaceAll(result, '&', '&amp;')
    result = CitationService.replaceAll(result, '<', '&lt;')
    result = CitationService.replaceAll(result, '>', '&gt;')
    result = CitationService.replaceAll(result, '"', '&quot;')
    result = CitationService.replaceAll(result, "'", '&apos;')
    return result
  }

  private static escapeJson(s: string): string {
    return JSON.stringify(s).slice(1, -1)
  }

  private static replaceAll(s: string, search: string, replacement: string): string {
    if (search.length === 0) {
      return s
    }
    // Guard: if replacement contains search, split-join would loop forever.
    // Use indexOf + substring approach instead, advancing past each replacement.
    if (replacement.indexOf(search) >= 0) {
      let result: string = ''
      let idx: number = 0
      let nextIdx: number = s.indexOf(search, idx)
      while (nextIdx >= 0) {
        result += s.substring(idx, nextIdx) + replacement
        idx = nextIdx + search.length
        nextIdx = s.indexOf(search, idx)
      }
      result += s.substring(idx)
      return result
    }
    return s.split(search).join(replacement)
  }

  private static bibtexPages(pages: string): string {
    // Convert single dash to double dash for BibTeX page ranges ("421-438" → "421--438")
    // But avoid converting already-double-dashed ranges ("421--438" should stay as-is)
    const doubleDashIdx: number = pages.indexOf('--')
    if (doubleDashIdx >= 0) {
      // Already has double dash, return as-is
      return pages
    }
    const dashIdx: number = pages.indexOf('-')
    if (dashIdx >= 0 && dashIdx > 0 && dashIdx < pages.length - 1) {
      return pages.substring(0, dashIdx) + '--' + pages.substring(dashIdx + 1)
    }
    return pages
  }

  // ════════════════════════════════════════════════════════════
  //  PRIVATE HELPERS — AUTHOR FORMATTING
  // ════════════════════════════════════════════════════════════

  /**
   * Format author list for APA style.
   * 1-20: all listed. 21+: first 19, ..., last.
   */
  private static formatAuthorListApa(authors: AuthorName[]): string {
    if (authors.length === 0) {
      return ''
    }
    if (authors.length === 1) {
      return authors[0].formatApa()
    }
    if (authors.length === 2) {
      return authors[0].formatApa() + ', & ' + authors[1].formatApa()
    }
    if (authors.length <= 20) {
      const parts: string[] = []
      for (let i: number = 0; i < authors.length - 1; i++) {
        parts.push(authors[i].formatApa() + ',')
      }
      parts.push('& ' + authors[authors.length - 1].formatApa())
      return parts.join(' ')
    }
    // 21+ authors: first 19, ..., last
    const parts: string[] = []
    for (let i: number = 0; i < 19; i++) {
      parts.push(authors[i].formatApa() + ',')
    }
    parts.push('...')
    parts.push('& ' + authors[authors.length - 1].formatApa())
    return parts.join(' ')
  }

  /**
   * Format author list for MLA style.
   * 1: "Family, Given". 2: "Family, Given, and Given Family". 3+: "Family, Given, et al."
   */
  private static formatAuthorListMla(authors: AuthorName[]): string {
    if (authors.length === 0) {
      return ''
    }
    if (authors.length === 1) {
      return authors[0].formatMla()
    }
    if (authors.length === 2) {
      return authors[0].formatMla() + ', and ' + authors[1].formatMlaSubsequent()
    }
    // 3+: first author + et al.
    return authors[0].formatMla() + ', et al.'
  }

  /**
   * Format author list for Chicago Bibliography.
   * First: "Family, Given,". Subsequent: "Given Family". Last: "and Given Family"
   */
  private static formatAuthorListChicagoBib(authors: AuthorName[]): string {
    if (authors.length === 0) {
      return ''
    }
    if (authors.length === 1) {
      return authors[0].formatChicagoBib()
    }
    if (authors.length === 2) {
      return authors[0].formatChicagoBib() + ', and ' + authors[1].formatMlaSubsequent()
    }
    const parts: string[] = []
    for (let i: number = 0; i < authors.length - 1; i++) {
      if (i === 0) {
        parts.push(authors[i].formatChicagoBib())
      } else {
        parts.push(authors[i].formatMlaSubsequent())
      }
    }
    parts.push('and ' + authors[authors.length - 1].formatMlaSubsequent())
    return parts.join(', ')
  }

  /**
   * Format author list for Harvard.
   * "Family, I.I.; Family, I.I."
   */
  private static formatAuthorListHarvard(authors: AuthorName[]): string {
    if (authors.length === 0) {
      return ''
    }
    const parts: string[] = []
    for (let i: number = 0; i < authors.length; i++) {
      parts.push(authors[i].formatHarvard())
    }
    return parts.join('; ')
  }

  /**
   * Format author list for Vancouver.
   * Up to 6, then "et al."
   */
  private static formatAuthorListVancouver(authors: AuthorName[]): string {
    if (authors.length === 0) {
      return ''
    }
    if (authors.length <= 6) {
      const parts: string[] = []
      for (let i: number = 0; i < authors.length; i++) {
        parts.push(authors[i].formatVancouver())
      }
      return parts.join(', ')
    }
    const parts: string[] = []
    for (let i: number = 0; i < 6; i++) {
      parts.push(authors[i].formatVancouver())
    }
    parts.push('et al')
    return parts.join(', ')
  }

  /**
   * Format author list for IEEE.
   * Up to 6, then "et al."
   */
  private static formatAuthorListIeee(authors: AuthorName[]): string {
    if (authors.length === 0) {
      return ''
    }
    if (authors.length === 1) {
      return authors[0].formatIeee()
    }
    if (authors.length === 2) {
      return authors[0].formatIeee() + ' and ' + authors[1].formatIeee()
    }
    if (authors.length <= 6) {
      const parts: string[] = []
      for (let i: number = 0; i < authors.length - 1; i++) {
        parts.push(authors[i].formatIeee())
      }
      return parts.join(', ') + ', and ' + authors[authors.length - 1].formatIeee()
    }
    const parts: string[] = []
    for (let i: number = 0; i < 6; i++) {
      parts.push(authors[i].formatIeee())
    }
    parts.push('et al.')
    return parts.join(', ')
  }

  /**
   * Format author list for ACS.
   * Semicolon between authors.
   */
  private static formatAuthorListAcs(authors: AuthorName[]): string {
    if (authors.length === 0) {
      return ''
    }
    const parts: string[] = []
    for (let i: number = 0; i < authors.length; i++) {
      parts.push(authors[i].formatAcs())
    }
    return parts.join('; ')
  }

  /**
   * Format author list for GB/T 7714.
   * Chinese: keep order, over 3: first 3 + "等" or "et al."
   * Western: "FAMILY G" format, over 3: first 3 + ","
   */
  private static formatAuthorListGbt(authors: AuthorName[]): string {
    if (authors.length === 0) {
      return ''
    }
    // Check if any Chinese authors
    const hasChinese: boolean = authors.length > 0 && authors[0].isChinese()

    if (authors.length <= 3) {
      const parts: string[] = []
      for (let i: number = 0; i < authors.length; i++) {
        parts.push(authors[i].formatGbtChinese())
      }
      return parts.join(', ')
    }
    // Over 3 authors: first 3 + 等/et al.
    const parts: string[] = []
    for (let i: number = 0; i < 3; i++) {
      parts.push(authors[i].formatGbtChinese())
    }
    if (hasChinese) {
      parts.push('等')
    } else {
      parts.push('et al.')
    }
    return parts.join(', ')
  }

  /**
   * Format author list for BibTeX.
   * "Family, Given and Family, Given"
   */
  private static formatAuthorListBibtex(authors: AuthorName[]): string {
    if (authors.length === 0) {
      return ''
    }
    const parts: string[] = []
    for (let i: number = 0; i < authors.length; i++) {
      const name = authors[i]
      parts.push(name.isOrganization ? '{' + CitationService.escapeBibtex(name.literal) + '}' :
        CitationService.escapeBibtex(name.formatBibtex()))
    }
    return parts.join(' and ')
  }

  // ════════════════════════════════════════════════════════════
  //  PRIVATE HELPERS — TEXT UTILITIES
  // ════════════════════════════════════════════════════════════

  /**
   * Convert title to sentence case (APA style).
   * Lowercase all except: first word, first word after colon, proper nouns.
   * Since proper noun detection is complex, we just lowercase and capitalize
   * first word and first word after colon.
   */
  private static sentenceCase(title: string): string {
    if (title.length === 0) {
      return ''
    }
    const lower: string = title.toLowerCase()
    // Capitalize first character
    let result: string = lower.charAt(0).toUpperCase() + lower.substring(1)
    // Capitalize first word after colon
    const colonIdx: number = result.indexOf(': ')
    if (colonIdx >= 0 && colonIdx + 2 < result.length) {
      result = result.substring(0, colonIdx + 2) +
        result.charAt(colonIdx + 2).toUpperCase() +
        result.substring(colonIdx + 3)
    }
    return result
  }

  /**
   * Get year string for display, or "n.d." if no year.
   */
  private static yearStr(year: number): string {
    return year > 0 ? year.toString() : 'n.d.'
  }

  /**
   * Abbreviate a journal title using the ISO 4 / NLM / CASSI abbreviation database.
   * Returns the abbreviation if found (with periods per ISO 4), otherwise ISO 4
   * word-by-word abbreviation, otherwise the original title.
   * Only use this for journal names — NOT for book titles, conference names, etc.
   * Chinese journal names are never abbreviated.
   */
  private static abbreviateJournal(journalTitle: string): string {
    return JournalAbbrevService.resolve(journalTitle)
  }

  /**
   * Get author text from article, parsing into AuthorName array.
   */
  private static getAuthors(article: LiteratureItem): AuthorName[] {
    if (article.author.length === 0) {
      return []
    }
    return AuthorName.parseAuthors(article.author)
  }

  // ════════════════════════════════════════════════════════════
  //  APA — TYPE-SPECIFIC FORMATTERS
  // ════════════════════════════════════════════════════════════

  private static apaJournal(article: LiteratureItem): string {
    const parts: string[] = []
    const authors: AuthorName[] = CitationService.getAuthors(article)
    if (authors.length > 0) {
      parts.push(CitationService.formatAuthorListApa(authors))
    }
    const year: string = CitationService.yearStr(article.year)
    parts.push('(' + year + ').')
    if (article.title.length > 0) {
      parts.push(CitationService.sentence(CitationService.sentenceCase(article.title)))
    }
    const pubParts: string[] = []
    if (article.publication.length > 0) {
      // APA uses full journal name, NOT abbreviated
      pubParts.push(article.publication)
    }
    if (article.volume.length > 0) {
      pubParts.push(article.volume)
      if (article.issue.length > 0) {
        pubParts[pubParts.length - 1] = pubParts[pubParts.length - 1] + '(' + article.issue + ')'
      }
    }
    if (article.pages.length > 0) {
      pubParts.push(article.pages)
    }
    if (pubParts.length > 0) {
      parts.push(CitationService.sentence(pubParts.join(', ')))
    }
    if (article.doi.length > 0) {
      parts.push('https://doi.org/' + CitationService.doi(article.doi))
    } else if (article.link.length > 0) {
      parts.push(article.link)
    }
    return parts.join(' ')
  }

  private static apaBook(article: LiteratureItem): string {
    const parts: string[] = []
    const authors: AuthorName[] = CitationService.getAuthors(article)
    if (authors.length > 0) {
      parts.push(CitationService.formatAuthorListApa(authors))
    }
    parts.push('(' + CitationService.yearStr(article.year) + ').')
    if (article.title.length > 0) {
      // APA: book titles keep original case (not sentence case) — but italic in HTML
      parts.push(CitationService.sentence(article.title))
    }
    if (article.publisher.trim().length > 0) {
      parts.push(CitationService.sentence(article.publisher.trim()))
    }
    if (article.doi.length > 0) {
      parts.push('https://doi.org/' + CitationService.doi(article.doi))
    }
    return parts.join(' ')
  }

  private static apaBookChapter(article: LiteratureItem): string {
    const parts: string[] = []
    const authors: AuthorName[] = CitationService.getAuthors(article)
    if (authors.length > 0) {
      parts.push(CitationService.formatAuthorListApa(authors))
    }
    parts.push('(' + CitationService.yearStr(article.year) + ').')
    if (article.title.length > 0) {
      parts.push(CitationService.sentence(CitationService.sentenceCase(article.title)))
    }
    if (article.publication.length > 0) {
      const inPart: string = 'In ' + article.publication
      if (article.pages.length > 0) {
        parts.push(inPart + ' (pp. ' + article.pages + ').')
      } else {
        parts.push(CitationService.sentence(inPart))
      }
    }
    if (article.publisher.trim().length > 0) {
      parts.push(CitationService.sentence(article.publisher.trim()))
    }
    if (article.doi.length > 0) {
      parts.push('https://doi.org/' + CitationService.doi(article.doi))
    }
    return parts.join(' ')
  }

  private static apaConference(article: LiteratureItem): string {
    const parts: string[] = []
    const authors: AuthorName[] = CitationService.getAuthors(article)
    if (authors.length > 0) {
      parts.push(CitationService.formatAuthorListApa(authors))
    }
    parts.push('(' + CitationService.yearStr(article.year) + ').')
    if (article.title.length > 0) {
      parts.push(CitationService.sentence(CitationService.sentenceCase(article.title)))
    }
    const confParts: string[] = []
    const confName: string = article.conference.length > 0 ? article.conference : article.publication
    if (confName.length > 0) {
      confParts.push(confName)
    }
    if (article.pages.length > 0) {
      confParts.push('pp. ' + article.pages)
    }
    if (confParts.length > 0) {
      parts.push(CitationService.sentence(confParts.join(', ')))
    }
    if (article.doi.length > 0) {
      parts.push('https://doi.org/' + CitationService.doi(article.doi))
    }
    return parts.join(' ')
  }

  private static apaThesis(article: LiteratureItem): string {
    const parts: string[] = []
    const authors: AuthorName[] = CitationService.getAuthors(article)
    if (authors.length > 0) {
      parts.push(CitationService.formatAuthorListApa(authors))
    }
    parts.push('(' + CitationService.yearStr(article.year) + ').')
    if (article.title.length > 0) {
      const institution: string = article.publisher.trim() || article.publication.trim()
      parts.push(article.title.trimEnd() + (LiteratureItem.canonicalType(article.itemType) === 'mastersthesis' ? " [Master's thesis" : LiteratureItem.canonicalType(article.itemType) === 'unclassifiedThesis' ? ' [Thesis' : ' [Doctoral dissertation') +
        (institution.length > 0 ? ', ' + institution : '') + '].')
    }
    if (article.link.length > 0) {
      parts.push(article.link)
    }
    return parts.join(' ')
  }

  private static apaWebpage(article: LiteratureItem): string {
    const parts: string[] = []
    const authors: AuthorName[] = CitationService.getAuthors(article)
    if (authors.length > 0) {
      parts.push(CitationService.formatAuthorListApa(authors))
    }
    parts.push('(' + CitationService.yearStr(article.year) + ').')
    if (article.title.length > 0) {
      parts.push(CitationService.sentence(article.title))
    }
    if (article.publication.length > 0) {
      parts.push(CitationService.sentence(article.publication))
    }
    if (article.link.length > 0) {
      parts.push(article.link)
    }
    return parts.join(' ')
  }

  private static apaReport(article: LiteratureItem): string {
    const parts: string[] = []
    const authors: AuthorName[] = CitationService.getAuthors(article)
    if (authors.length > 0) {
      parts.push(CitationService.formatAuthorListApa(authors))
    }
    parts.push('(' + CitationService.yearStr(article.year) + ').')
    if (article.title.length > 0) {
      parts.push(CitationService.sentence(article.title))
    }
    if (article.publisher.trim().length > 0) {
      parts.push(CitationService.sentence(article.publisher.trim()))
    }
    if (article.doi.length > 0) {
      parts.push('https://doi.org/' + CitationService.doi(article.doi))
    } else if (article.link.length > 0) {
      parts.push(article.link)
    }
    return parts.join(' ')
  }

  // ════════════════════════════════════════════════════════════
  //  MLA — TYPE-SPECIFIC FORMATTERS
  // ════════════════════════════════════════════════════════════

  private static mlaJournal(article: LiteratureItem): string {
    const parts: string[] = []
    const authors: AuthorName[] = CitationService.getAuthors(article)
    if (authors.length > 0) {
      parts.push(CitationService.formatAuthorListMla(authors) + '.')
    }
    if (article.title.length > 0) {
      parts.push('"' + CitationService.sentence(article.title) + '"')
    }
    const containerParts: string[] = []
    if (article.publication.length > 0) {
      containerParts.push(article.publication)
    }
    if (article.volume.length > 0) {
      containerParts.push('vol. ' + article.volume)
    }
    if (article.issue.length > 0) {
      containerParts.push('no. ' + article.issue)
    }
    if (article.year > 0) {
      containerParts.push(article.year.toString())
    }
    if (article.pages.length > 0) {
      containerParts.push('pp. ' + article.pages)
    }
    if (containerParts.length > 0) {
      parts.push(CitationService.sentence(containerParts.join(', ')))
    }
    if (article.doi.length > 0) {
      parts.push('https://doi.org/' + CitationService.doi(article.doi) + '.')
    } else if (article.link.length > 0) {
      parts.push(article.link + '.')
    }
    return parts.join(' ')
  }

  private static mlaBook(article: LiteratureItem): string {
    const parts: string[] = []
    const authors: AuthorName[] = CitationService.getAuthors(article)
    if (authors.length > 0) {
      parts.push(CitationService.formatAuthorListMla(authors) + '.')
    }
    if (article.title.length > 0) {
      parts.push(CitationService.sentence(article.title))
    }
    if (article.publisher.trim().length > 0) {
      const pubYear: string = article.year > 0 ? ', ' + article.year.toString() : ''
      parts.push(CitationService.sentence(article.publisher.trim() + pubYear))
    } else if (article.year > 0) {
      parts.push(article.year.toString() + '.')
    }
    return parts.join(' ')
  }

  private static mlaBookChapter(article: LiteratureItem): string {
    const parts: string[] = []
    const authors: AuthorName[] = CitationService.getAuthors(article)
    if (authors.length > 0) {
      parts.push(CitationService.formatAuthorListMla(authors) + '.')
    }
    if (article.title.length > 0) {
      parts.push('"' + CitationService.sentence(article.title) + '"')
    }
    if (article.publication.length > 0) {
      let bookPart: string = article.publication
      if (article.pages.length > 0) {
        bookPart += ', pp. ' + article.pages
      }
      parts.push(CitationService.sentence(bookPart))
    }
    if (article.publisher.trim().length > 0) {
      const pubYear: string = article.year > 0 ? ', ' + article.year.toString() : ''
      parts.push(CitationService.sentence(article.publisher.trim() + pubYear))
    }
    return parts.join(' ')
  }

  private static mlaConference(article: LiteratureItem): string {
    const parts: string[] = []
    const authors: AuthorName[] = CitationService.getAuthors(article)
    if (authors.length > 0) {
      parts.push(CitationService.formatAuthorListMla(authors) + '.')
    }
    if (article.title.length > 0) {
      parts.push('"' + CitationService.sentence(article.title) + '"')
    }
    const confName: string = article.conference.length > 0 ? article.conference : article.publication
    if (confName.length > 0) {
      parts.push(CitationService.sentence(confName))
    }
    if (article.year > 0) {
      parts.push(article.year.toString() + '.')
    }
    if (article.pages.length > 0) {
      parts.push('pp. ' + article.pages + '.')
    }
    return parts.join(' ')
  }

  private static mlaWebpage(article: LiteratureItem): string {
    const parts: string[] = []
    const authors: AuthorName[] = CitationService.getAuthors(article)
    if (authors.length > 0) {
      parts.push(CitationService.formatAuthorListMla(authors) + '.')
    }
    if (article.title.length > 0) {
      parts.push('"' + CitationService.sentence(article.title) + '"')
    }
    if (article.publication.length > 0) {
      parts.push(CitationService.sentence(article.publication))
    }
    if (article.link.length > 0) {
      parts.push(article.link + '.')
    }
    return parts.join(' ')
  }

  // ════════════════════════════════════════════════════════════
  //  CHICAGO — TYPE-SPECIFIC FORMATTERS
  // ════════════════════════════════════════════════════════════

  private static chicagoJournal(article: LiteratureItem): string {
    // Chicago Author-Date: Smith, John. 2023. "Example Paper." Nature 12, no. 3: 1–10.
    const parts: string[] = []
    const authors: AuthorName[] = CitationService.getAuthors(article)
    if (authors.length > 0) {
      parts.push(CitationService.formatAuthorListChicagoBib(authors) + '.')
    }
    // Year comes right after author in Chicago Author-Date
    if (article.year > 0) {
      parts.push(article.year.toString() + '.')
    }
    if (article.title.length > 0) {
      parts.push('"' + CitationService.sentence(article.title) + '"')
    }
    // Build publication: Journal Vol, no. Issue: Pages.
    let pubStr: string = ''
    if (article.publication.length > 0) {
      // Chicago uses full journal name, NOT abbreviated
      pubStr += article.publication
    }
    if (article.volume.length > 0) {
      pubStr += (pubStr.length > 0 ? ' ' : '') + article.volume
    }
    if (article.issue.length > 0) {
      pubStr += (pubStr.length > 0 ? ', ' : '') + 'no. ' + article.issue
    }
    if (article.pages.length > 0) {
      pubStr += (pubStr.length > 0 ? ': ' : '') + article.pages
    }
    if (pubStr.length > 0) {
      parts.push(CitationService.sentence(pubStr))
    }
    if (article.doi.length > 0) {
      parts.push('https://doi.org/' + CitationService.doi(article.doi) + '.')
    }
    return parts.join(' ')
  }

  private static chicagoBook(article: LiteratureItem): string {
    // Chicago Author-Date: Smith, John. 2023. Book Title. Publisher.
    const parts: string[] = []
    const authors: AuthorName[] = CitationService.getAuthors(article)
    if (authors.length > 0) {
      parts.push(CitationService.formatAuthorListChicagoBib(authors) + '.')
    }
    if (article.year > 0) {
      parts.push(article.year.toString() + '.')
    }
    if (article.title.length > 0) {
      parts.push(CitationService.sentence(article.title))
    }
    if (article.publisher.trim().length > 0) {
      parts.push(CitationService.sentence(article.publisher.trim()))
    }
    if (article.doi.length > 0) {
      parts.push('https://doi.org/' + CitationService.doi(article.doi) + '.')
    }
    return parts.join(' ')
  }

  private static chicagoBookChapter(article: LiteratureItem): string {
    // Chicago Author-Date: Smith, John. 2023. "Chapter Title." In Book Title, 345–367. Publisher.
    const parts: string[] = []
    const authors: AuthorName[] = CitationService.getAuthors(article)
    if (authors.length > 0) {
      parts.push(CitationService.formatAuthorListChicagoBib(authors) + '.')
    }
    if (article.year > 0) {
      parts.push(article.year.toString() + '.')
    }
    if (article.title.length > 0) {
      parts.push('"' + CitationService.sentence(article.title) + '"')
    }
    if (article.publication.length > 0) {
      const inPart: string = 'In ' + article.publication
      if (article.pages.length > 0) {
        parts.push(inPart + ', ' + article.pages + '.')
      } else {
        parts.push(CitationService.sentence(inPart))
      }
    }
    if (article.publisher.trim().length > 0) {
      parts.push(CitationService.sentence(article.publisher.trim()))
    }
    return parts.join(' ')
  }

  private static chicagoConference(article: LiteratureItem): string {
    // Chicago Author-Date: Smith, John. 2023. "Paper Title." Paper presented at Conference.
    const parts: string[] = []
    const authors: AuthorName[] = CitationService.getAuthors(article)
    if (authors.length > 0) {
      parts.push(CitationService.formatAuthorListChicagoBib(authors) + '.')
    }
    if (article.year > 0) {
      parts.push(article.year.toString() + '.')
    }
    if (article.title.length > 0) {
      parts.push('"' + CitationService.sentence(article.title) + '"')
    }
    const confName: string = article.conference.length > 0 ? article.conference : article.publication
    if (confName.length > 0) {
      parts.push(CitationService.sentence('Paper presented at ' + confName))
    }
    return parts.join(' ')
  }

  private static chicagoThesis(article: LiteratureItem): string {
    // Chicago Author-Date: Smith, John. 2023. "Thesis Title." PhD diss., University.
    const parts: string[] = []
    const authors: AuthorName[] = CitationService.getAuthors(article)
    if (authors.length > 0) {
      parts.push(CitationService.formatAuthorListChicagoBib(authors) + '.')
    }
    if (article.year > 0) {
      parts.push(article.year.toString() + '.')
    }
    if (article.title.length > 0) {
      parts.push('"' + CitationService.sentence(article.title) + '"')
    }
    const school: string = article.publisher.trim() || article.publication.trim()
    if (school.length > 0) {
      parts.push(CitationService.sentence((LiteratureItem.canonicalType(article.itemType) === 'mastersthesis' ? "Master's thesis, " : LiteratureItem.canonicalType(article.itemType) === 'unclassifiedThesis' ? 'Thesis, ' : 'PhD diss., ') + school))
    } else {
      parts.push(LiteratureItem.canonicalType(article.itemType) === 'mastersthesis' ? "Master's thesis" : LiteratureItem.canonicalType(article.itemType) === 'unclassifiedThesis' ? 'Thesis' : 'PhD diss.')
    }
    return parts.join(' ')
  }

  private static chicagoWebpage(article: LiteratureItem): string {
    // Chicago Author-Date: Smith, John. 2023. "Page Title." Website. URL.
    const parts: string[] = []
    const authors: AuthorName[] = CitationService.getAuthors(article)
    if (authors.length > 0) {
      parts.push(CitationService.formatAuthorListChicagoBib(authors) + '.')
    }
    if (article.year > 0) {
      parts.push(article.year.toString() + '.')
    }
    if (article.title.length > 0) {
      parts.push('"' + CitationService.sentence(article.title) + '"')
    }
    if (article.publication.length > 0) {
      parts.push(CitationService.sentence(article.publication))
    }
    if (article.link.length > 0) {
      parts.push(article.link + '.')
    }
    return parts.join(' ')
  }

  // ════════════════════════════════════════════════════════════
  //  HARVARD — TYPE-SPECIFIC FORMATTERS
  // ════════════════════════════════════════════════════════════

  private static harvardJournal(article: LiteratureItem): string {
    const parts: string[] = []
    const authors: AuthorName[] = CitationService.getAuthors(article)
    if (authors.length > 0) {
      parts.push(CitationService.formatAuthorListHarvard(authors))
    }
    parts.push('(' + CitationService.yearStr(article.year) + ')')
    if (article.title.length > 0) {
      parts.push(CitationService.sentence(CitationService.sentenceCase(article.title)))
    }
    if (article.publication.length > 0) {
      // Harvard uses full journal name, NOT abbreviated
      parts.push(article.publication + ',')
    }
    if (article.volume.length > 0) {
      parts.push(article.volume)
    }
    if (article.issue.length > 0) {
      parts.push('(' + article.issue + ')')
    }
    if (article.pages.length > 0) {
      parts.push('pp. ' + article.pages + '.')
    }
    if (article.doi.length > 0) {
      parts.push('Available at: https://doi.org/' + CitationService.doi(article.doi) + '.')
    } else if (article.link.length > 0) {
      parts.push('Available at: ' + article.link + '.')
    }
    return CitationService.finishOptionalFields(parts.join(' '))
  }

  private static harvardBook(article: LiteratureItem): string {
    const parts: string[] = []
    const authors: AuthorName[] = CitationService.getAuthors(article)
    if (authors.length > 0) {
      parts.push(CitationService.formatAuthorListHarvard(authors))
    }
    parts.push('(' + CitationService.yearStr(article.year) + ')')
    if (article.title.length > 0) {
      parts.push(CitationService.sentence(article.title))
    }
    if (article.publisher.trim().length > 0) {
      parts.push(CitationService.sentence(article.publisher.trim()))
    }
    return parts.join(' ')
  }

  private static harvardBookChapter(article: LiteratureItem): string {
    const parts: string[] = []
    const authors: AuthorName[] = CitationService.getAuthors(article)
    if (authors.length > 0) {
      parts.push(CitationService.formatAuthorListHarvard(authors))
    }
    parts.push('(' + CitationService.yearStr(article.year) + ')')
    if (article.title.length > 0) {
      parts.push(CitationService.sentence(CitationService.sentenceCase(article.title)))
    }
    if (article.publication.length > 0) {
      const inPart: string = 'In: ' + article.publication
      if (article.pages.length > 0) {
        parts.push(inPart + ', pp. ' + article.pages + '.')
      } else {
        parts.push(CitationService.sentence(inPart))
      }
    }
    if (article.publisher.trim().length > 0) {
      parts.push(CitationService.sentence(article.publisher.trim()))
    }
    return parts.join(' ')
  }

  private static harvardConference(article: LiteratureItem): string {
    const parts: string[] = []
    const authors: AuthorName[] = CitationService.getAuthors(article)
    if (authors.length > 0) {
      parts.push(CitationService.formatAuthorListHarvard(authors))
    }
    parts.push('(' + CitationService.yearStr(article.year) + ')')
    if (article.title.length > 0) {
      parts.push(CitationService.sentence(CitationService.sentenceCase(article.title)))
    }
    const confName: string = article.conference.length > 0 ? article.conference : article.publication
    if (confName.length > 0) {
      parts.push(CitationService.sentence('Paper presented at ' + confName))
    }
    return parts.join(' ')
  }

  private static harvardWebpage(article: LiteratureItem): string {
    const parts: string[] = []
    const authors: AuthorName[] = CitationService.getAuthors(article)
    if (authors.length > 0) {
      parts.push(CitationService.formatAuthorListHarvard(authors))
    }
    parts.push('(' + CitationService.yearStr(article.year) + ')')
    if (article.title.length > 0) {
      parts.push(CitationService.sentence(article.title))
    }
    if (article.publication.length > 0) {
      parts.push(CitationService.sentence(article.publication))
    }
    if (article.link.length > 0) {
      parts.push('Available at: ' + article.link + '.')
    }
    return parts.join(' ')
  }

  // ════════════════════════════════════════════════════════════
  //  VANCOUVER — TYPE-SPECIFIC FORMATTERS
  // ════════════════════════════════════════════════════════════

  private static vancouverJournal(article: LiteratureItem): string {
    const parts: string[] = []
    const authors: AuthorName[] = CitationService.getAuthors(article)
    if (authors.length > 0) {
      parts.push(CitationService.formatAuthorListVancouver(authors) + '.')
    }
    if (article.title.length > 0) {
      parts.push(CitationService.sentence(CitationService.sentenceCase(article.title)))
    }
    // Vancouver format: Journal. Year;Vol(Issue):Pages.
    let pubStr: string = ''
    if (article.publication.length > 0) {
      pubStr += CitationService.sentence(CitationService.abbreviateJournal(article.publication))
    }
    if (article.year > 0) {
      pubStr += (pubStr.length > 0 ? ' ' : '') + article.year.toString()
    }
    const volumeIssue: string = CitationService.volumeIssue(article)
    if (volumeIssue.length > 0) {
      pubStr += (article.year > 0 ? ';' : pubStr.length > 0 ? ' ' : '') + volumeIssue
    }
    if (article.pages.length > 0) {
      pubStr += (volumeIssue.length > 0 || article.year > 0 ? ':' : pubStr.length > 0 ? ' ' : '') + article.pages
    }
    if (pubStr.length > 0) {
      parts.push(CitationService.sentence(pubStr))
    }
    if (article.doi.length > 0) {
      parts.push('doi:' + CitationService.doi(article.doi))
    }
    return parts.join(' ')
  }

  private static vancouverBook(article: LiteratureItem): string {
    const parts: string[] = []
    const authors: AuthorName[] = CitationService.getAuthors(article)
    if (authors.length > 0) {
      parts.push(CitationService.formatAuthorListVancouver(authors) + '.')
    }
    if (article.title.length > 0) {
      parts.push(CitationService.sentence(article.title))
    }
    if (article.publisher.trim().length > 0) {
      parts.push(article.publisher.trim() + ';')
    }
    if (article.year > 0) {
      parts.push(article.year.toString() + '.')
    }
    return CitationService.finishOptionalFields(parts.join(' '))
  }

  private static vancouverBookChapter(article: LiteratureItem): string {
    const parts: string[] = []
    const authors: AuthorName[] = CitationService.getAuthors(article)
    if (authors.length > 0) {
      parts.push(CitationService.formatAuthorListVancouver(authors) + '.')
    }
    if (article.title.length > 0) {
      parts.push(CitationService.sentence(CitationService.sentenceCase(article.title)))
    }
    if (article.publication.length > 0) {
      const inPart: string = 'In: ' + article.publication
      if (article.pages.length > 0) {
        parts.push(CitationService.sentence(inPart) + ' p. ' + CitationService.sentence(article.pages))
      } else {
        parts.push(CitationService.sentence(inPart))
      }
    }
    if (article.publisher.trim().length > 0) {
      parts.push(article.publisher.trim() + ';')
    }
    if (article.year > 0) {
      parts.push(article.year.toString() + '.')
    }
    return CitationService.finishOptionalFields(parts.join(' '))
  }

  private static vancouverConference(article: LiteratureItem): string {
    const parts: string[] = []
    const authors: AuthorName[] = CitationService.getAuthors(article)
    if (authors.length > 0) {
      parts.push(CitationService.formatAuthorListVancouver(authors) + '.')
    }
    if (article.title.length > 0) {
      parts.push(CitationService.sentence(CitationService.sentenceCase(article.title)))
    }
    const confName: string = article.conference.length > 0 ? article.conference : article.publication
    if (confName.length > 0) {
      parts.push(confName + ';')
    }
    if (article.year > 0) {
      parts.push(article.year.toString() + '.')
    }
    return CitationService.finishOptionalFields(parts.join(' '))
  }

  private static vancouverThesis(article: LiteratureItem): string {
    const parts: string[] = []
    const authors: AuthorName[] = CitationService.getAuthors(article)
    if (authors.length > 0) {
      parts.push(CitationService.formatAuthorListVancouver(authors) + '.')
    }
    if (article.title.length > 0) {
      parts.push(CitationService.sentence(article.title))
    }
    const school: string = article.publisher.trim() || article.publication.trim()
    if (school.length > 0) {
      parts.push('[' + (LiteratureItem.canonicalType(article.itemType) === 'mastersthesis' ? "master's thesis" : LiteratureItem.canonicalType(article.itemType) === 'unclassifiedThesis' ? 'thesis' : 'dissertation') + ']. ' + school + ';')
    }
    if (article.year > 0) {
      parts.push(article.year.toString() + '.')
    }
    return CitationService.finishOptionalFields(parts.join(' '))
  }

  private static vancouverWebpage(article: LiteratureItem): string {
    const parts: string[] = []
    const authors: AuthorName[] = CitationService.getAuthors(article)
    if (authors.length > 0) {
      parts.push(CitationService.formatAuthorListVancouver(authors) + '.')
    }
    if (article.title.length > 0) {
      parts.push(CitationService.sentence(article.title))
    }
    if (article.publication.length > 0) {
      parts.push(CitationService.sentence(article.publication))
    }
    if (article.link.length > 0) {
      parts.push(article.link)
    }
    return parts.join(' ')
  }

  // ════════════════════════════════════════════════════════════
  //  IEEE — TYPE-SPECIFIC FORMATTERS
  // ════════════════════════════════════════════════════════════

  private static ieeeJournal(article: LiteratureItem): string {
    const parts: string[] = []
    const authors: AuthorName[] = CitationService.getAuthors(article)
    if (authors.length > 0) {
      parts.push(CitationService.formatAuthorListIeee(authors) + ',')
    }
    if (article.title.length > 0) {
      parts.push('"' + CitationService.sentence(article.title, ',') + '"')
    }
    const pubParts: string[] = []
    if (article.publication.length > 0) {
      pubParts.push(CitationService.abbreviateJournal(article.publication))
    }
    if (article.volume.length > 0) {
      pubParts.push('vol. ' + article.volume)
    }
    if (article.issue.length > 0) {
      pubParts.push('no. ' + article.issue)
    }
    if (article.pages.length > 0) {
      pubParts.push('pp. ' + article.pages)
    }
    if (article.year > 0) {
      pubParts.push(article.year.toString())
    }
    if (pubParts.length > 0) {
      parts.push(CitationService.sentence(pubParts.join(', ')))
    }
    if (article.doi.length > 0) {
      parts.push('doi: ' + CitationService.doi(article.doi) + '.')
    }
    return parts.join(' ')
  }

  private static ieeeBook(article: LiteratureItem): string {
    const parts: string[] = []
    const authors: AuthorName[] = CitationService.getAuthors(article)
    if (authors.length > 0) {
      parts.push(CitationService.formatAuthorListIeee(authors) + ',')
    }
    if (article.title.length > 0) {
      parts.push(CitationService.sentence(article.title))
    }
    if (article.publisher.trim().length > 0) {
      const pubYear: string = article.year > 0 ? ', ' + article.year.toString() : ''
      parts.push(CitationService.sentence(article.publisher.trim() + pubYear))
    }
    return parts.join(' ')
  }

  private static ieeeBookChapter(article: LiteratureItem): string {
    const parts: string[] = []
    const authors: AuthorName[] = CitationService.getAuthors(article)
    if (authors.length > 0) {
      parts.push(CitationService.formatAuthorListIeee(authors) + ',')
    }
    if (article.title.length > 0) {
      parts.push('"' + CitationService.sentence(article.title) + '"')
    }
    if (article.publication.length > 0) {
      parts.push('In ' + article.publication + ',')
    }
    if (article.pages.length > 0) {
      parts.push('pp. ' + article.pages + '.')
    }
    if (article.publisher.trim().length > 0) {
      const pubYear: string = article.year > 0 ? ', ' + article.year.toString() : ''
      parts.push(CitationService.sentence(article.publisher.trim() + pubYear))
    }
    return CitationService.finishOptionalFields(parts.join(' '))
  }

  private static ieeeConference(article: LiteratureItem): string {
    const parts: string[] = []
    const authors: AuthorName[] = CitationService.getAuthors(article)
    if (authors.length > 0) {
      parts.push(CitationService.formatAuthorListIeee(authors) + ',')
    }
    if (article.title.length > 0) {
      parts.push('"' + CitationService.sentence(article.title, ',') + '"')
    }
    const confName: string = article.conference.length > 0 ? article.conference : article.publication
    if (confName.length > 0) {
      parts.push(confName + ',')
    }
    if (article.pages.length > 0) {
      parts.push('pp. ' + article.pages + ',')
    }
    if (article.year > 0) {
      parts.push(article.year.toString() + '.')
    }
    if (article.doi.length > 0) {
      parts.push('doi: ' + CitationService.doi(article.doi) + '.')
    }
    return CitationService.finishOptionalFields(parts.join(' '))
  }

  private static ieeeThesis(article: LiteratureItem): string {
    const parts: string[] = []
    const authors: AuthorName[] = CitationService.getAuthors(article)
    if (authors.length > 0) {
      parts.push(CitationService.formatAuthorListIeee(authors) + ',')
    }
    if (article.title.length > 0) {
      parts.push('"' + CitationService.sentence(article.title, ',') + '"')
    }
    const school: string = article.publisher.trim() || article.publication.trim()
    if (school.length > 0) {
      parts.push((LiteratureItem.canonicalType(article.itemType) === 'mastersthesis' ? "Master's thesis, " : LiteratureItem.canonicalType(article.itemType) === 'unclassifiedThesis' ? 'Thesis, ' : 'Ph.D. dissertation, ') + school + ',')
    }
    if (article.year > 0) {
      parts.push(article.year.toString() + '.')
    }
    return CitationService.finishOptionalFields(parts.join(' '))
  }

  private static ieeeWebpage(article: LiteratureItem): string {
    const parts: string[] = []
    const authors: AuthorName[] = CitationService.getAuthors(article)
    if (authors.length > 0) {
      parts.push(CitationService.formatAuthorListIeee(authors) + ',')
    }
    if (article.title.length > 0) {
      parts.push('"' + CitationService.sentence(article.title) + '"')
    }
    if (article.link.length > 0) {
      parts.push(article.link + '.')
    }
    return parts.join(' ')
  }

  // ════════════════════════════════════════════════════════════
  //  ACS — TYPE-SPECIFIC FORMATTERS
  // ════════════════════════════════════════════════════════════

  private static acsJournal(article: LiteratureItem): string {
    const parts: string[] = []
    const authors: AuthorName[] = CitationService.getAuthors(article)
    if (authors.length > 0) {
      // formatAuthorListAcs already ends with '.' from last initial, no extra period needed
      parts.push(CitationService.acsEnsurePeriod(CitationService.formatAuthorListAcs(authors)))
    }
    if (article.title.length > 0) {
      parts.push(CitationService.sentence(article.title))
    }
    if (article.publication.length > 0) {
      let journalPart: string = CitationService.abbreviateJournal(article.publication)
      if (article.year > 0) {
        journalPart += ' ' + article.year.toString()
      }
      if (article.volume.length > 0) {
        journalPart += ', ' + article.volume
      }
      if (article.pages.length > 0) {
        journalPart += ', ' + article.pages
      }
      parts.push(CitationService.sentence(journalPart))
    }
    if (article.doi.length > 0) {
      parts.push('doi: ' + CitationService.doi(article.doi))
    }
    return parts.join(' ')
  }

  private static acsEnsurePeriod(authorStr: string): string {
    // formatAuthorListAcs may already end with '.' from last initial; avoid double period
    return authorStr.endsWith('.') ? authorStr : authorStr + '.'
  }

  private static acsBook(article: LiteratureItem): string {
    const parts: string[] = []
    const authors: AuthorName[] = CitationService.getAuthors(article)
    if (authors.length > 0) {
      parts.push(CitationService.acsEnsurePeriod(CitationService.formatAuthorListAcs(authors)))
    }
    if (article.title.length > 0) {
      parts.push(CitationService.sentence(article.title))
    }
    if (article.publisher.trim().length > 0) {
      const pubYear: string = article.year > 0 ? ', ' + article.year.toString() : ''
      parts.push(CitationService.sentence(article.publisher.trim() + pubYear))
    }
    return parts.join(' ')
  }

  private static acsBookChapter(article: LiteratureItem): string {
    const parts: string[] = []
    const authors: AuthorName[] = CitationService.getAuthors(article)
    if (authors.length > 0) {
      parts.push(CitationService.acsEnsurePeriod(CitationService.formatAuthorListAcs(authors)))
    }
    if (article.title.length > 0) {
      parts.push(CitationService.sentence(article.title))
    }
    if (article.publication.length > 0) {
      const inPart: string = 'In ' + article.publication
      if (article.pages.length > 0) {
        parts.push(inPart + '; pp ' + article.pages + '.')
      } else {
        parts.push(CitationService.sentence(inPart))
      }
    }
    if (article.publisher.trim().length > 0) {
      const pubYear: string = article.year > 0 ? ', ' + article.year.toString() : ''
      parts.push(CitationService.sentence(article.publisher.trim() + pubYear))
    }
    return parts.join(' ')
  }

  private static acsConference(article: LiteratureItem): string {
    const parts: string[] = []
    const authors: AuthorName[] = CitationService.getAuthors(article)
    if (authors.length > 0) {
      parts.push(CitationService.acsEnsurePeriod(CitationService.formatAuthorListAcs(authors)))
    }
    if (article.title.length > 0) {
      parts.push(CitationService.sentence(article.title))
    }
    const confName: string = article.conference.length > 0 ? article.conference : article.publication
    if (confName.length > 0) {
      parts.push(confName + ',')
    }
    if (article.year > 0) {
      parts.push(article.year.toString() + '.')
    }
    return CitationService.finishOptionalFields(parts.join(' '))
  }

  // ════════════════════════════════════════════════════════════
  //  GB/T 7714 — TYPE-SPECIFIC FORMATTERS
  // ════════════════════════════════════════════════════════════

  private static gbtJournal(article: LiteratureItem, isOnline: boolean): string {
    const parts: string[] = []
    const authors: AuthorName[] = CitationService.getAuthors(article)
    if (authors.length > 0) {
      parts.push(CitationService.formatAuthorListGbt(authors))
    }
    const marker: string = CitationService.gbtTypeMarker(CitationService.citationType(article), isOnline)
    if (article.title.length > 0) {
      parts.push(article.title + marker)
    } else {
      parts.push(marker)
    }
    // GB/T 7714 format: Publication, Year, Vol(Issue): Pages.
    let pubStr: string = ''
    if (article.publication.length > 0) {
      pubStr += article.publication
    }
    if (article.year > 0) {
      pubStr += (pubStr.length > 0 ? ', ' : '') + article.year.toString()
    }
    if (article.volume.length > 0) {
      pubStr += (pubStr.length > 0 ? ', ' : '') + article.volume
      if (article.issue.length > 0) {
        pubStr += '(' + article.issue + ')'
      }
    }
    if (article.pages.length > 0) {
      // GB/T 7714: pages preceded by colon, not comma
      pubStr += (pubStr.length > 0 ? ': ' : '') + article.pages
    }
    if (pubStr.length > 0) {
      parts.push(pubStr)
    }
    if (isOnline && article.link.length > 0) {
      parts.push(article.link)
    }
    return CitationService.joinSentences(parts)
  }

  private static gbtBook(article: LiteratureItem, isOnline: boolean): string {
    const parts: string[] = []
    const authors: AuthorName[] = CitationService.getAuthors(article)
    if (authors.length > 0) {
      parts.push(CitationService.formatAuthorListGbt(authors))
    }
    const marker: string = CitationService.gbtTypeMarker(CitationService.citationType(article), isOnline)
    if (article.title.length > 0) {
      parts.push(article.title + marker)
    } else {
      parts.push(marker)
    }
    if (article.publisher.trim().length > 0) {
      parts.push(article.publisher.trim())
    }
    if (article.year > 0) {
      parts.push(article.year.toString())
    }
    if (isOnline && article.link.length > 0) {
      parts.push(article.link)
    }
    return CitationService.joinSentences(parts)
  }

  private static gbtBookChapter(article: LiteratureItem, isOnline: boolean): string {
    const parts: string[] = []
    const authors: AuthorName[] = CitationService.getAuthors(article)
    if (authors.length > 0) {
      parts.push(CitationService.formatAuthorListGbt(authors))
    }
    const marker: string = CitationService.gbtTypeMarker(CitationService.citationType(article), isOnline)
    if (article.title.length > 0) {
      parts.push(article.title + marker)
    } else {
      parts.push(marker)
    }
    if (article.publication.length > 0) {
      parts.push(article.publication)
    }
    if (article.pages.length > 0) {
      parts.push(article.pages)
    }
    if (article.publisher.trim().length > 0) {
      parts.push(article.publisher.trim())
    }
    if (article.year > 0) {
      parts.push(article.year.toString())
    }
    if (isOnline && article.link.length > 0) {
      parts.push(article.link)
    }
    return CitationService.joinSentences(parts)
  }

  private static gbtConference(article: LiteratureItem, isOnline: boolean): string {
    const parts: string[] = []
    const authors: AuthorName[] = CitationService.getAuthors(article)
    if (authors.length > 0) {
      parts.push(CitationService.formatAuthorListGbt(authors))
    }
    const marker: string = CitationService.gbtTypeMarker(CitationService.citationType(article), isOnline)
    if (article.title.length > 0) {
      parts.push(article.title + marker)
    } else {
      parts.push(marker)
    }
    const confName: string = article.conference.length > 0 ? article.conference : article.publication
    if (confName.length > 0) {
      parts.push(confName)
    }
    if (article.publisher.trim().length > 0) {
      parts.push(article.publisher.trim())
    }
    if (article.year > 0) {
      parts.push(article.year.toString())
    }
    if (article.pages.length > 0) {
      parts.push(article.pages)
    }
    if (isOnline && article.link.length > 0) {
      parts.push(article.link)
    }
    return CitationService.joinSentences(parts)
  }

  private static gbtThesis(article: LiteratureItem, isOnline: boolean): string {
    const parts: string[] = []
    const authors: AuthorName[] = CitationService.getAuthors(article)
    if (authors.length > 0) {
      parts.push(CitationService.formatAuthorListGbt(authors))
    }
    const marker: string = CitationService.gbtTypeMarker(CitationService.citationType(article), isOnline)
    if (article.title.length > 0) {
      parts.push(article.title + marker)
    } else {
      parts.push(marker)
    }
    const school: string = article.publisher.trim() || article.publication.trim()
    if (school.length > 0) {
      parts.push(school)
    }
    if (article.year > 0) {
      parts.push(article.year.toString())
    }
    if (isOnline && article.link.length > 0) {
      parts.push(article.link)
    }
    return CitationService.joinSentences(parts)
  }

  private static gbtReport(article: LiteratureItem, isOnline: boolean): string {
    const parts: string[] = []
    const authors: AuthorName[] = CitationService.getAuthors(article)
    if (authors.length > 0) {
      parts.push(CitationService.formatAuthorListGbt(authors))
    }
    const marker: string = CitationService.gbtTypeMarker(CitationService.citationType(article), isOnline)
    if (article.title.length > 0) {
      parts.push(article.title + marker)
    } else {
      parts.push(marker)
    }
    const institution: string = article.publisher.trim() || article.publication.trim()
    if (institution.length > 0) {
      parts.push(institution)
    }
    if (article.year > 0) {
      parts.push(article.year.toString())
    }
    if (isOnline && article.link.length > 0) {
      parts.push(article.link)
    }
    return CitationService.joinSentences(parts)
  }

  private static gbtStandard(article: LiteratureItem, isOnline: boolean): string {
    const parts: string[] = []
    const marker: string = CitationService.gbtTypeMarker(CitationService.citationType(article), isOnline)
    // Standard format: 标准编号, 标题[S].
    // Use publication as standard number if available
    if (article.publication.length > 0) {
      parts.push(article.publication)
    }
    if (article.title.length > 0) {
      parts.push(article.title + marker)
    } else {
      parts.push(marker)
    }
    if (article.publisher.trim().length > 0) {
      parts.push(article.publisher.trim())
    }
    if (article.year > 0) {
      parts.push(article.year.toString())
    }
    if (isOnline && article.link.length > 0) {
      parts.push(article.link)
    }
    return parts.join(', ') + '.'
  }

  private static gbtPatent(article: LiteratureItem): string {
    const parts: string[] = []
    const authors: AuthorName[] = CitationService.getAuthors(article)
    if (authors.length > 0) {
      parts.push(CitationService.formatAuthorListGbt(authors))
    }
    const patentNumber: string = article.publication.length > 0 ? ': ' + article.publication : ''
    const online: boolean = article.link.length > 0
    parts.push(article.title + patentNumber + CitationService.gbtTypeMarker('patent', online))
    if (article.year > 0) parts.push(article.year.toString())
    if (online) parts.push(article.link)
    return CitationService.joinSentences(parts)
  }

  private static gbtWebpage(article: LiteratureItem): string {
    const parts: string[] = []
    const authors: AuthorName[] = CitationService.getAuthors(article)
    if (authors.length > 0) {
      parts.push(CitationService.formatAuthorListGbt(authors))
    }
    const marker: string = '[EB/OL]'
    if (article.title.length > 0) {
      parts.push(article.title + marker)
    } else {
      parts.push(marker)
    }
    if (article.year > 0) {
      parts.push(article.year.toString())
    }
    if (article.link.length > 0) {
      parts.push(article.link)
    }
    return CitationService.joinSentences(parts)
  }

  // ── Nature ───────────────────────────────────────────────
  static toNature(article: LiteratureItem, index: number): string {
    const prefix: string = index >= 0 ? (index + 1).toString() + '. ' : ''
    const type: string = CitationService.citationType(article)
    if (type === 'book') {
      return prefix + CitationService.natureBook(article)
    }
    if (type === 'bookChapter') {
      return prefix + CitationService.natureBookChapter(article)
    }
    if (type === 'conferencePaper') {
      return prefix + CitationService.natureConference(article)
    }
    if (type === 'thesis') {
      return prefix + CitationService.natureThesis(article)
    }
    if (type === 'webpage') {
      return prefix + CitationService.natureWebpage(article)
    }
    return prefix + CitationService.natureJournal(article)
  }

  static toNatureSingle(article: LiteratureItem): string {
    return CitationService.toNature(article, -1)
  }

  private static natureJournal(article: LiteratureItem): string {
    // Nature: J. Smith & J. Doe. Title. Nature 12, 1–10 (2023).
    const authors: AuthorName[] = CitationService.getAuthors(article)
    let result: string = ''
    if (authors.length > 0) {
      result += CitationService.formatAuthorListNature(authors) + ' '
    }
    if (article.title.length > 0) {
      result += CitationService.sentence(article.title) + ' '
    }
    const pubParts: string[] = []
    if (article.publication.length > 0) {
      // Nature uses abbreviated journal name
      pubParts.push(CitationService.abbreviateJournal(article.publication))
    }
    if (article.volume.length > 0) {
      pubParts.push(article.volume)
    }
    if (pubParts.length > 0) {
      result += pubParts.join(' ') + ', '
    }
    if (article.pages.length > 0) {
      result += article.pages + ' '
    }
    if (article.year > 0) {
      result += '(' + article.year.toString() + ').'
    }
    return CitationService.finishOptionalFields(result.trim())
  }

  private static natureBook(article: LiteratureItem): string {
    // Nature: J. Smith. Book Title (Publisher, 2023).
    const authors: AuthorName[] = CitationService.getAuthors(article)
    let result: string = ''
    if (authors.length > 0) {
      result += CitationService.formatAuthorListNature(authors) + ' '
    }
    if (article.title.length > 0) {
      result += article.title + ' '
    }
    const pub: string = article.publisher.trim()
    const year: string = article.year > 0 ? article.year.toString() : ''
    if (pub.length > 0 || year.length > 0) {
      result += '(' + pub + (pub.length > 0 && year.length > 0 ? ', ' : '') + year + ').'
    }
    return result.trim()
  }

  private static natureBookChapter(article: LiteratureItem): string {
    // Nature: J. Smith. Chapter Title. In Book Title (Publisher, 2023).
    const authors: AuthorName[] = CitationService.getAuthors(article)
    let result: string = ''
    if (authors.length > 0) {
      result += CitationService.formatAuthorListNature(authors) + ' '
    }
    if (article.title.length > 0) {
      result += CitationService.sentence(article.title) + ' '
    }
    if (article.publication.length > 0) {
      result += 'In ' + article.publication + ' '
    }
    const pub: string = article.publisher.trim()
    const year: string = article.year > 0 ? article.year.toString() : ''
    if (pub.length > 0 || year.length > 0) {
      result += '(' + pub + (pub.length > 0 && year.length > 0 ? ', ' : '') + year + ').'
    }
    return result.trim()
  }

  private static natureConference(article: LiteratureItem): string {
    const authors: AuthorName[] = CitationService.getAuthors(article)
    let result: string = ''
    if (authors.length > 0) {
      result += CitationService.formatAuthorListNature(authors) + ' '
    }
    if (article.title.length > 0) {
      result += CitationService.sentence(article.title) + ' '
    }
    const confName: string = article.conference.length > 0 ? article.conference : article.publication
    if (confName.length > 0) {
      result += confName + ' '
    }
    if (article.year > 0) {
      result += '(' + article.year.toString() + ').'
    }
    return result.trim()
  }

  private static natureThesis(article: LiteratureItem): string {
    const authors: AuthorName[] = CitationService.getAuthors(article)
    let result: string = ''
    if (authors.length > 0) {
      result += CitationService.formatAuthorListNature(authors) + ' '
    }
    if (article.title.length > 0) {
      result += CitationService.sentence(article.title) + ' '
    }
    const school: string = article.publisher.trim() || article.publication.trim()
    if (school.length > 0 || article.year > 0) {
      result += '(' + school + (school.length > 0 && article.year > 0 ? ', ' : '') +
        (article.year > 0 ? article.year.toString() : '') + ').'
    }
    return result.trim()
  }

  private static natureWebpage(article: LiteratureItem): string {
    const authors: AuthorName[] = CitationService.getAuthors(article)
    let result: string = ''
    if (authors.length > 0) {
      result += CitationService.formatAuthorListNature(authors) + ' '
    }
    if (article.title.length > 0) {
      result += CitationService.sentence(article.title) + ' '
    }
    if (article.link.length > 0) {
      result += article.link + ' '
    }
    if (article.year > 0) {
      result += '(' + article.year.toString() + ').'
    }
    return result.trim()
  }

  /**
   * Nature author format: Smith, J., Doe, J. & Lee, K.
   * Surname first, then initials. Up to 5 authors, then Smith, J. et al.
   */
  private static formatAuthorListNature(authors: AuthorName[]): string {
    if (authors.length === 0) {
      return ''
    }
    if (authors.length > 5) {
      return authors[0].formatApa() + ' et al.'
    }
    const parts: string[] = []
    for (let i: number = 0; i < authors.length; i++) {
      parts.push(authors[i].formatApa())
    }
    if (parts.length === 1) {
      return parts[0]
    }
    if (parts.length === 2) {
      return parts[0] + ' & ' + parts[1]
    }
    // 3-5: comma-separated with & before last
    return parts.slice(0, parts.length - 1).join(', ') + ' & ' + parts[parts.length - 1]
  }

  // ── AIP ──────────────────────────────────────────────────
  static toAip(article: LiteratureItem, index: number): string {
    const prefix: string = index >= 0 ? (index + 1).toString() + '. ' : ''
    const type: string = CitationService.citationType(article)
    if (type === 'book') {
      return prefix + CitationService.aipBook(article)
    }
    if (type === 'bookChapter') {
      return prefix + CitationService.aipBookChapter(article)
    }
    if (type === 'conferencePaper') {
      return prefix + CitationService.aipConference(article)
    }
    if (type === 'thesis') {
      return prefix + CitationService.aipThesis(article)
    }
    return prefix + CitationService.aipJournal(article)
  }

  static toAipSingle(article: LiteratureItem): string {
    return CitationService.toAip(article, -1)
  }

  private static aipJournal(article: LiteratureItem): string {
    // AIP: J. Smith, "Title," Nature 12, 1 (2023).
    const authors: AuthorName[] = CitationService.getAuthors(article)
    let result: string = ''
    if (authors.length > 0) {
      result += CitationService.formatAuthorListAip(authors) + ', '
    }
    if (article.title.length > 0) {
      result += '"' + article.title + '", '
    }
    if (article.publication.length > 0) {
      result += article.publication + ' '
    }
    if (article.volume.length > 0) {
      result += article.volume + ', '
    }
    if (article.pages.length > 0) {
      result += article.pages + ' '
    }
    if (article.year > 0) {
      result += '(' + article.year.toString() + ').'
    }
    return CitationService.finishOptionalFields(result.trim())
  }

  private static aipBook(article: LiteratureItem): string {
    // AIP: J. Smith, Book Title, 2nd ed. (Publisher, City, 2023).
    const authors: AuthorName[] = CitationService.getAuthors(article)
    let result: string = ''
    if (authors.length > 0) {
      result += CitationService.formatAuthorListAip(authors) + ', '
    }
    if (article.title.length > 0) {
      result += CitationService.sentence(article.title, ',') + ' '
    }
    const pub: string = article.publisher.trim()
    const year: string = article.year > 0 ? article.year.toString() : ''
    if (pub.length > 0 || year.length > 0) {
      result += '(' + pub + (pub.length > 0 && year.length > 0 ? ', ' : '') + year + ').'
    }
    return CitationService.sentence(result.trim().replace(/,$/, ''))
  }

  private static aipBookChapter(article: LiteratureItem): string {
    const authors: AuthorName[] = CitationService.getAuthors(article)
    let result: string = ''
    if (authors.length > 0) {
      result += CitationService.formatAuthorListAip(authors) + ', '
    }
    if (article.title.length > 0) {
      result += '"' + article.title + '", '
    }
    if (article.publication.length > 0) {
      result += article.publication + ', '
    }
    const pub: string = article.publisher.trim()
    const year: string = article.year > 0 ? article.year.toString() : ''
    if (pub.length > 0 || year.length > 0) {
      result += '(' + pub + (pub.length > 0 && year.length > 0 ? ', ' : '') + year + ').'
    }
    return CitationService.sentence(result.trim().replace(/,$/, ''))
  }

  private static aipConference(article: LiteratureItem): string {
    const authors: AuthorName[] = CitationService.getAuthors(article)
    let result: string = ''
    if (authors.length > 0) {
      result += CitationService.formatAuthorListAip(authors) + ', '
    }
    if (article.title.length > 0) {
      result += '"' + article.title + '", '
    }
    const confName: string = article.conference.length > 0 ? article.conference : article.publication
    if (confName.length > 0) {
      result += confName + ', '
    }
    if (article.pages.length > 0) {
      result += article.pages + ' '
    }
    if (article.year > 0) {
      result += '(' + article.year.toString() + ').'
    }
    return CitationService.finishOptionalFields(result.trim())
  }

  private static aipThesis(article: LiteratureItem): string {
    const authors: AuthorName[] = CitationService.getAuthors(article)
    let result: string = ''
    if (authors.length > 0) {
      result += CitationService.formatAuthorListAip(authors) + ', '
    }
    if (article.title.length > 0) {
      result += '"' + article.title + '", '
    }
    result += LiteratureItem.canonicalType(article.itemType) === 'mastersthesis' ? "Master's thesis, " : LiteratureItem.canonicalType(article.itemType) === 'unclassifiedThesis' ? 'Thesis, ' : 'Ph.D. thesis, '
    const school: string = article.publisher.trim() || article.publication.trim()
    if (school.length > 0) {
      result += school + ', '
    }
    if (article.year > 0) {
      result += '(' + article.year.toString() + ').'
    }
    return CitationService.finishOptionalFields(result.trim())
  }

  /**
   * AIP author format: J. Smith, K. Doe, and L. Lee (IEEE-like initials, all listed)
   */
  private static formatAuthorListAip(authors: AuthorName[]): string {
    if (authors.length === 0) {
      return ''
    }
    const parts: string[] = []
    for (let i: number = 0; i < authors.length; i++) {
      parts.push(authors[i].formatIeee())
    }
    if (parts.length === 1) {
      return parts[0]
    }
    if (parts.length === 2) {
      return parts[0] + ' and ' + parts[1]
    }
    return parts.slice(0, parts.length - 1).join(', ') + ', and ' + parts[parts.length - 1]
  }

  // ── AMA ──────────────────────────────────────────────────
  static toAma(article: LiteratureItem, index: number): string {
    const prefix: string = index >= 0 ? (index + 1).toString() + '. ' : ''
    const type: string = CitationService.citationType(article)
    if (type === 'book') {
      return prefix + CitationService.amaBook(article)
    }
    if (type === 'bookChapter') {
      return prefix + CitationService.amaBookChapter(article)
    }
    if (type === 'conferencePaper') {
      return prefix + CitationService.amaConference(article)
    }
    if (type === 'thesis') {
      return prefix + CitationService.amaThesis(article)
    }
    if (type === 'report') {
      return prefix + CitationService.amaReport(article)
    }
    if (type === 'webpage') {
      return prefix + CitationService.amaWebpage(article)
    }
    return prefix + CitationService.amaJournal(article)
  }

  static toAmaSingle(article: LiteratureItem): string {
    return CitationService.toAma(article, -1)
  }

  private static amaJournal(article: LiteratureItem): string {
    // AMA: Smith J. Title. Nature. 2023;12(3):1-10.
    const parts: string[] = []
    const authors: AuthorName[] = CitationService.getAuthors(article)
    if (authors.length > 0) {
      parts.push(CitationService.formatAuthorListAma(authors) + '.')
    }
    if (article.title.length > 0) parts.push(CitationService.sentence(article.title))
    if (article.publication.length > 0) {
      parts.push(CitationService.sentence(CitationService.abbreviateJournal(article.publication)))
    }
    const year: string = article.year > 0 ? article.year.toString() : ''
    let details: string = CitationService.volumeIssue(article)
    if (article.pages.length > 0) details += (details.length > 0 ? ':' : '') + article.pages
    if (year.length > 0 || details.length > 0) {
      parts.push(CitationService.sentence(year + (year.length > 0 && details.length > 0 ? ';' : '') + details))
    }
    if (article.doi.length > 0) parts.push('doi:' + CitationService.doi(article.doi))
    else if (article.link.length > 0) parts.push(article.link)
    return parts.join(' ')
  }

  private static addAmaImprint(parts: string[], publisher: string, year: number): void {
    const fields: string[] = []
    if (publisher.trim()) fields.push(publisher.trim())
    if (year > 0) fields.push(year.toString())
    if (fields.length > 0) parts.push(CitationService.sentence(fields.join('; ')))
  }

  private static amaBook(article: LiteratureItem): string {
    // AMA: Smith J, Doe J. Book Title. 2nd ed. Publisher; 2023.
    const parts: string[] = []
    const authors: AuthorName[] = CitationService.getAuthors(article)
    if (authors.length > 0) {
      parts.push(CitationService.formatAuthorListAma(authors) + '.')
    }
    if (article.title.length > 0) {
      parts.push(CitationService.sentence(article.title))
    }
    CitationService.addAmaImprint(parts, article.publisher, article.year)
    return parts.join(' ')
  }

  private static amaBookChapter(article: LiteratureItem): string {
    const parts: string[] = []
    const authors: AuthorName[] = CitationService.getAuthors(article)
    if (authors.length > 0) {
      parts.push(CitationService.formatAuthorListAma(authors) + '.')
    }
    if (article.title.length > 0) {
      parts.push(CitationService.sentence(article.title))
    }
    if (article.publication.length > 0) {
      parts.push(CitationService.sentence('In: ' + article.publication))
    }
    CitationService.addAmaImprint(parts, article.publisher, article.year)
    return parts.join(' ')
  }

  private static amaConference(article: LiteratureItem): string {
    const parts: string[] = []
    const authors: AuthorName[] = CitationService.getAuthors(article)
    if (authors.length > 0) {
      parts.push(CitationService.formatAuthorListAma(authors) + '.')
    }
    if (article.title.length > 0) {
      parts.push(CitationService.sentence(article.title))
    }
    const confName: string = article.conference.length > 0 ? article.conference : article.publication
    if (confName.length > 0) {
      parts.push(CitationService.sentence('In: ' + confName))
    }
    if (article.year > 0) {
      parts.push(article.year.toString() + '.')
    }
    if (article.pages.length > 0) {
      parts.push('p. ' + article.pages + '.')
    }
    return parts.join(' ')
  }

  private static amaThesis(article: LiteratureItem): string {
    const parts: string[] = []
    const authors: AuthorName[] = CitationService.getAuthors(article)
    if (authors.length > 0) {
      parts.push(CitationService.formatAuthorListAma(authors) + '.')
    }
    if (article.title.length > 0) {
      parts.push(CitationService.sentence(article.title))
    }
    parts.push(LiteratureItem.canonicalType(article.itemType) === 'mastersthesis' ? "[master's thesis]." : LiteratureItem.canonicalType(article.itemType) === 'unclassifiedThesis' ? '[thesis].' : '[dissertation].')
    const school: string = article.publisher.trim() || article.publication.trim()
    CitationService.addAmaImprint(parts, school, article.year)
    return parts.join(' ')
  }

  private static amaReport(article: LiteratureItem): string {
    const parts: string[] = []
    const authors: AuthorName[] = CitationService.getAuthors(article)
    if (authors.length > 0) {
      parts.push(CitationService.formatAuthorListAma(authors) + '.')
    }
    if (article.title.length > 0) {
      parts.push(CitationService.sentence(article.title))
    }
    // Imported reports may store the issuing institution in either field.
    const institution: string = article.publisher.trim() || article.publication.trim()
    const imprint: string[] = []
    if (institution.length > 0) imprint.push(institution)
    if (article.year > 0) imprint.push(article.year.toString())
    const series: string = article.publication.trim()
    if (series.length > 0 && series !== institution) parts.push(CitationService.sentence(series))
    if (imprint.length > 0) parts.push(CitationService.sentence(imprint.join('; ')))
    let details: string = CitationService.volumeIssue(article)
    if (article.pages.length > 0) details += (details.length > 0 ? ':' : '') + article.pages
    if (details.length > 0) parts.push(CitationService.sentence(details))
    if (article.doi.length > 0) {
      parts.push('doi:' + CitationService.doi(article.doi))
    } else if (article.link.length > 0) {
      parts.push(article.link)
    }
    return parts.join(' ')
  }

  private static amaWebpage(article: LiteratureItem): string {
    const parts: string[] = []
    const authors: AuthorName[] = CitationService.getAuthors(article)
    if (authors.length > 0) {
      parts.push(CitationService.formatAuthorListAma(authors) + '.')
    }
    if (article.title.length > 0) {
      parts.push(CitationService.sentence(article.title))
    }
    if (article.publisher.trim().length > 0) {
      parts.push(CitationService.sentence(article.publisher.trim()))
    }
    if (article.link.length > 0) {
      parts.push(article.link + '.')
    }
    if (article.year > 0) {
      parts.push('Accessed ' + article.year.toString() + '.')
    }
    return parts.join(' ')
  }

  /**
    * AMA author format: Smith J, Doe J, Lee K, et al.
    * Surname first, initials without periods, no space between initials.
    * 6+ authors: first 3 + et al.
    */
  private static formatAuthorListAma(authors: AuthorName[]): string {
    if (authors.length === 0) {
      return ''
    }
    if (authors.length >= 6) {
      const parts: string[] = []
      for (let i: number = 0; i < 3; i++) {
        parts.push(CitationService.formatAmaAuthor(authors[i]))
      }
      return parts.join(', ') + ', et al'
    }
    const parts: string[] = []
    for (let i: number = 0; i < authors.length; i++) {
      parts.push(CitationService.formatAmaAuthor(authors[i]))
    }
    return parts.join(', ')
  }

  private static formatAmaAuthor(a: AuthorName): string {
    if (a.isChinese()) {
      return a.literal
    }
    if (a.isOrganization) {
      return a.literal
    }
    const family: string = a.family
    const initials: string = AuthorName.getInitials(a.given, false, false)
    if (initials.length === 0) {
      return family
    }
    return family + ' ' + initials
  }

  // ── Chicago Notes ────────────────────────────────────────
  static toChicagoNotes(article: LiteratureItem, index: number): string {
    const noteNum: string = index >= 0 ? (index + 1).toString() + '. ' : ''
    const type: string = CitationService.citationType(article)
    if (type === 'book') {
      return noteNum + CitationService.chicagoNotesBook(article)
    }
    if (type === 'bookChapter') {
      return noteNum + CitationService.chicagoNotesBookChapter(article)
    }
    if (type === 'conferencePaper') {
      return noteNum + CitationService.chicagoNotesConference(article)
    }
    if (type === 'thesis') {
      return noteNum + CitationService.chicagoNotesThesis(article)
    }
    return noteNum + CitationService.chicagoNotesJournal(article)
  }

  static toChicagoNotesSingle(article: LiteratureItem): string {
    return CitationService.toChicagoNotes(article, -1)
  }

  private static chicagoNotesJournal(article: LiteratureItem): string {
    // Chicago Notes: John Smith, "Title," Nature 12, no. 3 (2023): 1–10.
    const authors: AuthorName[] = CitationService.getAuthors(article)
    const parts: string[] = []
    if (authors.length > 0) {
      parts.push(CitationService.formatAuthorListChicagoNotes(authors))
    }
    if (article.title.length > 0) {
      parts.push('"' + CitationService.sentence(article.title, ',') + '"')
    }
    // Build publication string: Journal Vol, no. Issue (Year): Pages.
    let pubStr: string = ''
    if (article.publication.length > 0) {
      // Chicago Notes uses full journal name, NOT abbreviated
      pubStr += article.publication
    }
    if (article.volume.length > 0) {
      pubStr += (pubStr.length > 0 ? ' ' : '') + article.volume
    }
    if (article.issue.length > 0) {
      // Chicago Notes: "12, no. 3" — comma before "no."
      pubStr += (pubStr.length > 0 ? ', ' : '') + 'no. ' + article.issue
    }
    if (article.year > 0) {
      pubStr += (pubStr.length > 0 ? ' ' : '') + '(' + article.year.toString() + ')'
    }
    if (article.pages.length > 0) {
      pubStr += (pubStr.length > 0 ? ': ' : '') + article.pages
    }
    if (pubStr.length > 0) {
      parts.push(CitationService.sentence(pubStr))
    }
    return parts.join(' ')
  }

  private static chicagoNotesBook(article: LiteratureItem): string {
    // Chicago Notes: John Smith, Book Title (Publisher, 2023).
    const authors: AuthorName[] = CitationService.getAuthors(article)
    const parts: string[] = []
    if (authors.length > 0) {
      parts.push(CitationService.formatAuthorListChicagoNotes(authors))
    }
    if (article.title.length > 0) {
      parts.push(article.title.trimEnd())
    }
    if (article.publisher.trim().length > 0 || article.year > 0) {
      const pub: string = article.publisher.trim()
      const year: string = article.year > 0 ? article.year.toString() : ''
      const details: string = '(' + pub + (pub.length > 0 && year.length > 0 ? ', ' : '') + year + ').'
      if (article.title.length > 0) {
        const last: number = parts.length - 1
        parts[last] = CitationService.sentence(parts[last], ',') + ' ' + details
      } else {
        parts.push(details)
      }
    }
    return parts.join(', ')
  }

  private static chicagoNotesBookChapter(article: LiteratureItem): string {
    const authors: AuthorName[] = CitationService.getAuthors(article)
    const parts: string[] = []
    if (authors.length > 0) parts.push(CitationService.formatAuthorListChicagoNotes(authors))
    const details: string[] = []
    if (article.publication.trim()) details.push('In ' + article.publication.trim())
    const pub: string = article.publisher.trim()
    const year: string = article.year > 0 ? article.year.toString() : ''
    if (pub || year) details.push('(' + pub + (pub && year ? ', ' : '') + year + ')')
    const tail: string = CitationService.sentence(details.join(', '))
    if (article.title.trim()) {
      const title: string = CitationService.sentence(article.title.trim(), tail ? ',' : '.')
      parts.push('"' + title + '"' + (tail ? ' ' + tail : ''))
    } else if (tail) {
      parts.push(tail)
    }
    return parts.join(', ')
  }

  private static chicagoNotesConference(article: LiteratureItem): string {
    const authors: AuthorName[] = CitationService.getAuthors(article)
    const parts: string[] = []
    if (authors.length > 0) {
      parts.push(CitationService.formatAuthorListChicagoNotes(authors))
    }
    if (article.title.length > 0) {
      parts.push('"' + CitationService.sentence(article.title, ',') + '"')
    }
    const confName: string = article.conference.length > 0 ? article.conference : article.publication
    if (confName.length > 0) {
      parts.push(CitationService.sentence(confName))
    }
    if (article.year > 0) {
      parts.push(article.year.toString() + '.')
    }
    return parts.join(' ')
  }

  private static chicagoNotesThesis(article: LiteratureItem): string {
    const authors: AuthorName[] = CitationService.getAuthors(article)
    const parts: string[] = []
    if (authors.length > 0) {
      parts.push(CitationService.formatAuthorListChicagoNotes(authors))
    }
    if (article.title.length > 0) {
      parts.push('"' + CitationService.sentence(article.title, ',') + '"')
    }
    const school: string = article.publisher.trim() || article.publication.trim()
    parts.push(LiteratureItem.canonicalType(article.itemType) === 'mastersthesis' ? "Master's thesis," : LiteratureItem.canonicalType(article.itemType) === 'unclassifiedThesis' ? 'Thesis,' : 'Ph.D. diss.,')
    if (school.length > 0) {
      parts.push(school + ',')
    }
    if (article.year > 0) {
      parts.push(article.year.toString() + '.')
    }
    return CitationService.finishOptionalFields(parts.join(' '))
  }

  /**
   * Chicago Notes author format: John Smith (first name first)
   * 1 author: John Smith
   * 2 authors: John Smith and Jane Doe
   * 3+ authors: John Smith et al.
   */
  private static formatAuthorListChicagoNotes(authors: AuthorName[]): string {
    if (authors.length === 0) {
      return ''
    }
    if (authors.length === 1) {
      // Chicago Notes: First author "Last, First"
      return authors[0].formatChicagoBib()
    }
    if (authors.length === 2) {
      // Chicago Notes: "Last, First, and First Last"
      return authors[0].formatChicagoBib() + ', and ' + authors[1].formatMlaSubsequent()
    }
    if (authors.length === 3) {
      // Chicago Notes: "Last, First, First Last, and First Last"
      return authors[0].formatChicagoBib() + ', ' + authors[1].formatMlaSubsequent() + ', and ' + authors[2].formatMlaSubsequent()
    }
    // 4+ authors: first author + et al.
    return authors[0].formatChicagoBib() + ' et al.'
  }

  // ── GB/T 7714 Author-Date ────────────────────────────────
  static toGbtAuthorDate(article: LiteratureItem): string {
    const type: string = CitationService.citationType(article)
    if (type === 'book') {
      return CitationService.gbtAuthorDateBook(article)
    }
    if (type === 'bookChapter') {
      return CitationService.gbtAuthorDateBookChapter(article)
    }
    if (type === 'conferencePaper') {
      return CitationService.gbtAuthorDateConference(article)
    }
    if (type === 'thesis') {
      return CitationService.gbtAuthorDateThesis(article)
    }
    if (type === 'webpage') {
      return CitationService.gbtAuthorDateWebpage(article)
    }
    if (type === 'report') {
      return CitationService.gbtAuthorDateReport(article)
    }
    return CitationService.gbtAuthorDateJournal(article)
  }

  private static gbtAuthorDateJournal(article: LiteratureItem): string {
    // GB/T Author-Date: 张三. 2023. 示例论文[J]. 自然, 12(3): 1-10.
    const parts: string[] = []
    const authors: AuthorName[] = CitationService.getAuthors(article)
    const marker: string = CitationService.gbtTypeMarker(CitationService.citationType(article), article.link.length > 0)
    if (authors.length > 0) {
      parts.push(CitationService.formatAuthorListGbt(authors))
    }
    if (article.year > 0) {
      parts.push(article.year.toString())
    }
    if (article.title.length > 0) {
      parts.push(article.title + marker)
    } else {
      parts.push(marker)
    }
    let source: string = article.publication
    const volume: string = CitationService.volumeIssue(article)
    if (volume.length > 0) source += (source.length > 0 ? ', ' : '') + volume
    if (article.pages.length > 0) source += (source.length > 0 ? ': ' : '') + article.pages
    if (source.length > 0) parts.push(source)
    if (article.link.length > 0) parts.push(article.link)
    else if (article.doi.length > 0) parts.push('DOI:' + CitationService.doi(article.doi))
    return CitationService.joinSentences(parts)
  }

  private static gbtAuthorDateBook(article: LiteratureItem): string {
    const parts: string[] = []
    const authors: AuthorName[] = CitationService.getAuthors(article)
    const marker: string = CitationService.gbtTypeMarker(CitationService.citationType(article), false)
    if (authors.length > 0) {
      parts.push(CitationService.formatAuthorListGbt(authors))
    }
    if (article.year > 0) {
      parts.push(article.year.toString())
    }
    if (article.title.length > 0) {
      parts.push(article.title + marker)
    } else {
      parts.push(marker)
    }
    if (article.publisher.trim().length > 0) {
      const place: string = '' // No place field in LiteratureItem
      if (place.length > 0) {
        parts.push(place + ': ' + article.publisher.trim())
      } else {
        parts.push(article.publisher.trim())
      }
    }
    return CitationService.joinSentences(parts)
  }

  private static gbtAuthorDateBookChapter(article: LiteratureItem): string {
    const parts: string[] = []
    const authors: AuthorName[] = CitationService.getAuthors(article)
    const marker: string = CitationService.gbtTypeMarker(CitationService.citationType(article), false)
    if (authors.length > 0) {
      parts.push(CitationService.formatAuthorListGbt(authors))
    }
    if (article.year > 0) {
      parts.push(article.year.toString())
    }
    if (article.title.length > 0) {
      parts.push(article.title + marker)
    } else {
      parts.push(marker)
    }
    if (article.publication.length > 0) {
      parts.push('// ' + article.publication)
    }
    if (article.publisher.trim().length > 0) {
      parts.push(article.publisher.trim())
    }
    if (article.pages.length > 0) {
      parts.push(article.pages)
    }
    return CitationService.joinSentences(parts)
  }

  private static gbtAuthorDateConference(article: LiteratureItem): string {
    const parts: string[] = []
    const authors: AuthorName[] = CitationService.getAuthors(article)
    const marker: string = CitationService.gbtTypeMarker(CitationService.citationType(article), false)
    if (authors.length > 0) {
      parts.push(CitationService.formatAuthorListGbt(authors))
    }
    if (article.year > 0) {
      parts.push(article.year.toString())
    }
    if (article.title.length > 0) {
      parts.push(article.title + marker)
    } else {
      parts.push(marker)
    }
    const confName: string = article.conference.length > 0 ? article.conference : article.publication
    if (confName.length > 0) {
      parts.push('//' + confName)
    }
    if (article.publisher.trim().length > 0) {
      parts.push(article.publisher.trim())
    }
    if (article.pages.length > 0) {
      parts.push(article.pages)
    }
    return CitationService.joinSentences(parts)
  }

  private static gbtAuthorDateThesis(article: LiteratureItem): string {
    const parts: string[] = []
    const authors: AuthorName[] = CitationService.getAuthors(article)
    const marker: string = CitationService.gbtTypeMarker(CitationService.citationType(article), false)
    if (authors.length > 0) {
      parts.push(CitationService.formatAuthorListGbt(authors))
    }
    if (article.year > 0) {
      parts.push(article.year.toString())
    }
    if (article.title.length > 0) {
      parts.push(article.title + marker)
    } else {
      parts.push(marker)
    }
    const school: string = article.publisher.trim() || article.publication.trim()
    if (school.length > 0) {
      parts.push(school)
    }
    return CitationService.joinSentences(parts)
  }

  private static gbtAuthorDateReport(article: LiteratureItem): string {
    const parts: string[] = []
    const authors: AuthorName[] = CitationService.getAuthors(article)
    const marker: string = CitationService.gbtTypeMarker(CitationService.citationType(article), false)
    if (authors.length > 0) {
      parts.push(CitationService.formatAuthorListGbt(authors))
    }
    if (article.year > 0) {
      parts.push(article.year.toString())
    }
    if (article.title.length > 0) {
      parts.push(article.title + marker)
    } else {
      parts.push(marker)
    }
    const institution: string = article.publisher.trim() || article.publication.trim()
    if (institution.length > 0) {
      parts.push(institution)
    }
    return CitationService.joinSentences(parts)
  }

  private static gbtAuthorDateWebpage(article: LiteratureItem): string {
    const parts: string[] = []
    const authors: AuthorName[] = CitationService.getAuthors(article)
    const marker: string = '[EB/OL]'
    if (authors.length > 0) {
      parts.push(CitationService.formatAuthorListGbt(authors))
    }
    if (article.year > 0) {
      parts.push(article.year.toString())
    }
    if (article.title.length > 0) {
      parts.push(article.title + marker)
    } else {
      parts.push(marker)
    }
    if (article.link.length > 0) {
      parts.push(article.link)
    }
    return CitationService.joinSentences(parts)
  }

  // Preserve the original identifiers for existing libraries and CSL JSON.
  static makeCiteKey(article: LiteratureItem): string {
    if (article.author.length > 0) {
      const authors: AuthorName[] = AuthorName.parseAuthors(article.author)
      if (authors.length > 0) {
        const firstAuthorFamily: string = authors[0].family.replace(new RegExp('[^a-zA-Z]', 'g'), '').toLowerCase()
        if (firstAuthorFamily.length > 0 && article.year > 0) {
          // Add first title keyword
          const titleWords: string[] = article.title.split(new RegExp('\\s+'))
          let titleKeyword: string = ''
          for (let i: number = 0; i < titleWords.length; i++) {
            const word: string = titleWords[i].replace(new RegExp('[^a-zA-Z]', 'g'), '').toLowerCase()
            if (word.length > 2) {
              titleKeyword = word
              break
            }
          }
          return firstAuthorFamily + article.year.toString() + (titleKeyword.length > 0 ? titleKeyword : '')
        }
        if (firstAuthorFamily.length > 0) {
          return firstAuthorFamily + article.id.toString()
        }
      }
    }
    return 'cite' + article.id.toString()
  }

  static formatSingle(article: LiteratureItem, formatIndex: number, index: number,
    useAbbrev: boolean = false, cslId: string = ''): string {
    switch (formatIndex) {
      case 0: return CitationService.toBibtex(article, useAbbrev)
      case 1: return CitationService.toApa(article)
      case 2: return CitationService.toMla(article)
      case 3: return CitationService.toChicago(article)
      case 4: return CitationService.toHarvard(article)
      case 5: return CitationService.toVancouver(article)
      case 6: return CitationService.toIeeeWithIndex(article, index)
      case 7: return CitationService.toAcs(article)
      case 8: return CitationService.toGbt7714(article)
      case 9: return CitationService.toRis(article, useAbbrev)
      case 10: return CitationService.toEndnoteXml(article, useAbbrev)
      case 11: return CitationService.toCslJson(article, useAbbrev, cslId)
      case 12: return CitationService.toRefer(article, useAbbrev)
      case 13: return CitationService.toRefWorks(article, useAbbrev)
      case 14: return CitationService.toMods(article, useAbbrev)
      case 15: return CitationService.toCoins(article, useAbbrev)
      case 16: return CitationService.toPlainText(article, index)
      case 17: return CitationService.toNature(article, index)
      case 18: return CitationService.toAip(article, index)
      case 19: return CitationService.toAma(article, index)
      case 20: return CitationService.toChicagoNotes(article, index)
      case 21: return CitationService.toGbtAuthorDate(article)
      default: return ''
    }
  }
}
