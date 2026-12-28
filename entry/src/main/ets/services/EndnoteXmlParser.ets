import { fileIo as fs } from '@kit.CoreFileKit'
import { hilog } from '@kit.PerformanceAnalysisKit'
import { LiteratureItem } from '../model/LiteratureItem'
import { Attachment } from '../model/Attachment'
import { Tag } from '../model/Tag'
import { Note } from '../model/Note'

const TAG: string = 'EndnoteXmlParser'
const DOMAIN: number = 0xA000

class EndnoteXmlAttribute {
  name: string = ''
  value: string = ''
}

class EndnoteXmlNode {
  name: string = ''
  attributes: Array<EndnoteXmlAttribute> = []
  text: string = ''
  children: Array<EndnoteXmlNode> = []
}

export class EndnoteXmlAttachment {
  attachment: Attachment = new Attachment()
  relativePath: string = ''
}

export class EndnoteXmlItem {
  sourceRecordKey: string = ''
  item: LiteratureItem = new LiteratureItem()
  tags: Array<Tag> = []
  notes: Array<Note> = []
  attachments: Array<EndnoteXmlAttachment> = []
  /** Flat category names (EndNote X9 groups) this record belongs to. */
  collectionNames: Array<string> = []
}

export class EndnoteXmlCollection {
  name: string = ''
}

export class EndnoteXmlLibrary {
  libraryName: string = ''
  items: Array<EndnoteXmlItem> = []
  collections: Array<EndnoteXmlCollection> = []
  pdfAttachmentReferences: number = 0
  missingAttachments: number = 0
  missingPortableAttachments: number = 0
  missingExternalAttachments: number = 0
  missingOtherAttachments: number = 0
}

/** Parses EndNote's Unicode XML export without evaluating DTDs or entities. */
export class EndnoteXmlParser {
  static looksLikeEndnoteXml(xmlText: string): boolean {
    const lower: string = xmlText.toLowerCase()
    return lower.indexOf('<record') >= 0 && lower.indexOf('<ref-type') >= 0
  }

  parse(xmlText: string, exportRoot: string): EndnoteXmlLibrary {
    const library: EndnoteXmlLibrary = new EndnoteXmlLibrary()
    const upper: string = xmlText.toUpperCase()
    if (upper.indexOf('<!DOCTYPE') >= 0 || upper.indexOf('<!ENTITY') >= 0) {
      throw new Error('EndNote XML 包含不受支持的 DTD 或实体声明')
    }
    const root: EndnoteXmlNode | null = this.parseRawXmlTree(xmlText)
    if (root === null) return library
    const records: Array<EndnoteXmlNode> = []
    this.collectDescendants(root, 'record', records)
    if (root.name === 'record') records.unshift(root)
    for (let i: number = 0; i < records.length; i++) {
      const sourceItem: EndnoteXmlItem | null = this.parseRecord(records[i], exportRoot, library)
      if (sourceItem !== null) library.items.push(sourceItem)
    }
    if (records.length > 0) {
      const database: EndnoteXmlNode | null = this.directChild(records[0], 'database')
      if (database !== null) {
        library.libraryName = this.attributeValue(database, 'name').trim()
        if (library.libraryName.length === 0) library.libraryName = this.nodeText(database)
      }
    }
    return library
  }

  private parseRecord(
    record: EndnoteXmlNode,
    exportRoot: string,
    library: EndnoteXmlLibrary
  ): EndnoteXmlItem | null {
    const imported: EndnoteXmlItem = new EndnoteXmlItem()
    imported.sourceRecordKey = this.directText(record, 'rec-number')
    const item: LiteratureItem = new LiteratureItem()
    const refType: EndnoteXmlNode | null = this.directChild(record, 'ref-type')
    const refTypeName: string = refType === null ? '' : this.attributeValue(refType, 'name')
    const refTypeNumber: string = refType === null ? '' : this.nodeText(refType)
    item.itemType = this.mapReferenceType(refTypeName, refTypeNumber)
    // A generic EndNote section can also be a preface or appendix. Preserve
    // the original type unless the record explicitly identifies a chapter.
    if (item.itemType === 'bookSection' && /^(?:book chapter|chapter|图书章节)$/i.test(this.directText(record, 'type-of-work').trim())) {
      item.itemType = 'bookChapter'
    }
    if (item.itemType === 'thesis') {
      const degree = this.directText(record, 'type-of-work') || this.directText(record, 'degree')
      item.itemType = /master|硕士/i.test(degree) ? 'mastersthesis' :
        /ph\.?\s?d|doctor|博士/i.test(degree) ? 'thesis' : 'unclassifiedThesis'
    }
    item.title = this.pathText(record, 'titles', 'title')
    if (item.title.length === 0) item.title = this.directText(record, 'title')
    item.author = this.parseAuthors(record)
    item.year = this.parseYear(this.pathText(record, 'dates', 'year'))
    if (item.year === 0) item.year = this.parseYear(this.directText(record, 'year'))
    if (item.year === 0) item.year = this.parseYear(this.pathText(record, 'dates', 'pub-dates'))
    item.publication = this.pathText(record, 'periodical', 'full-title')
    const secondaryTitle: string = this.pathText(record, 'titles', 'secondary-title') ||
      this.directText(record, 'secondary-title')
    if (item.publication.length === 0) item.publication = secondaryTitle
    item.volume = this.directText(record, 'volume')
    item.issue = this.directText(record, 'number')
    item.pages = this.directText(record, 'pages')
    item.publisher = this.directText(record, 'publisher')
    item.place = this.directText(record, 'pub-location')
    item.edition = this.directText(record, 'edition')
    item.accessDate = this.directText(record, 'access-date')
    item.conference = this.directText(record, 'conference-name')
    if (item.itemType === 'conferencePaper' && item.conference.length === 0) {
      item.conference = secondaryTitle
    }
    item.doi = this.normalizeDoi(this.directText(record, 'electronic-resource-num'))
    if (item.doi.length === 0) item.doi = this.normalizeDoi(this.directText(record, 'doi'))
    item.summary = this.directText(record, 'abstract')
    item.link = this.parseWebLink(record)
    item.dateAdded = Date.now()
    item.dateModified = item.dateAdded
    imported.item = item
    this.parseKeywords(record, imported)
    this.parseNotes(record, imported)
    this.parseAttachments(record, exportRoot, imported, library)
    if (item.title.trim().length === 0 && item.author.trim().length === 0 && item.doi.trim().length === 0) {
      return null
    }
    return imported
  }

  private parseAuthors(record: EndnoteXmlNode): string {
    const contributors: EndnoteXmlNode | null = this.directChild(record, 'contributors')
    if (contributors === null) return ''
    let authors: EndnoteXmlNode | null = this.directChild(contributors, 'authors')
    if (authors === null) authors = this.directChild(contributors, 'secondary-authors')
    if (authors === null) return ''
    const authorNodes: Array<EndnoteXmlNode> = this.directChildren(authors, 'author')
    const names: Array<string> = []
    for (let i: number = 0; i < authorNodes.length; i++) {
      const name: string = this.nodeText(authorNodes[i])
      if (name.length > 0) names.push(name)
    }
    return names.join('; ')
  }

  private parseKeywords(record: EndnoteXmlNode, imported: EndnoteXmlItem): void {
    const keywords: EndnoteXmlNode | null = this.directChild(record, 'keywords')
    const keywordNodes: Array<EndnoteXmlNode> = this.directChildren(keywords ?? record, 'keyword')
    const names: Array<string> = []
    for (let i: number = 0; i < keywordNodes.length; i++) {
      const name: string = this.nodeText(keywordNodes[i])
      if (name.length === 0 || names.indexOf(name) >= 0) continue
      const tag: Tag = new Tag()
      tag.name = name
      imported.tags.push(tag)
      names.push(name)
    }
    imported.item.keywords = names.join(', ')
  }

  private parseNotes(record: EndnoteXmlNode, imported: EndnoteXmlItem): void {
    const fieldNames: Array<string> = ['notes', 'research-notes']
    for (let i: number = 0; i < fieldNames.length; i++) {
      const content: string = this.directText(record, fieldNames[i])
      if (content.length === 0) continue
      const note: Note = new Note()
      note.content = content
      note.dateAdded = imported.item.dateAdded
      note.dateModified = imported.item.dateModified
      imported.notes.push(note)
    }
  }

  private parseWebLink(record: EndnoteXmlNode): string {
    const urls: EndnoteXmlNode | null = this.directChild(record, 'urls')
    const webUrls: EndnoteXmlNode | null = urls ? this.directChild(urls, 'web-urls') : null
    const urlNodes: Array<EndnoteXmlNode> = this.directChildren(webUrls ?? urls ?? record, 'url')
    for (let i: number = 0; i < urlNodes.length; i++) {
      const link: string = this.nodeText(urlNodes[i])
      const lower: string = link.toLowerCase()
      if (lower.startsWith('http://') || lower.startsWith('https://')) return link
    }
    return urlNodes.length > 0 ? this.nodeText(urlNodes[0]) : ''
  }

  private parseAttachments(
    record: EndnoteXmlNode,
    exportRoot: string,
    imported: EndnoteXmlItem,
    library: EndnoteXmlLibrary
  ): void {
    const urls: EndnoteXmlNode | null = this.directChild(record, 'urls')
    if (urls === null) return
    const pdfUrls: EndnoteXmlNode | null = this.directChild(urls, 'pdf-urls')
    if (pdfUrls === null) return
    const urlNodes: Array<EndnoteXmlNode> = this.directChildren(pdfUrls, 'url')
    const seenPaths: Array<string> = []
    for (let i: number = 0; i < urlNodes.length; i++) {
      const rawLink: string = this.nodeText(urlNodes[i])
      if (rawLink.length === 0) continue
      library.pdfAttachmentReferences++
      const relativePath: string = this.portablePdfPath(rawLink)
      if (relativePath.length === 0) {
        library.missingAttachments++
        if (this.isExternalAttachmentLink(rawLink)) {
          library.missingExternalAttachments++
        } else {
          library.missingOtherAttachments++
        }
        continue
      }
      if (seenPaths.indexOf(relativePath.toLowerCase()) >= 0) continue
      if (!relativePath.toLowerCase().endsWith('.pdf')) {
        library.missingAttachments++
        library.missingOtherAttachments++
        continue
      }
      // Direct convention first: <root>/PDF/<name>. When that misses —
      // exports reorganized into <name>.Data/PDF/ or custom trees — fall
      // back to a one-time bounded filename index over the export root.
      let sourcePath: string = exportRoot + '/' + relativePath
      if (!this.fileExists(sourcePath)) {
        const name: string = this.fileName(relativePath)
        const indexed: string = this.lookupByFileName(exportRoot, name)
        hilog.info(DOMAIN, TAG, `attach direct-miss: ${relativePath} -> index=${indexed.length > 0 ? indexed : 'MISS'}`)
        if (indexed.length === 0) {
          library.missingAttachments++
          library.missingPortableAttachments++
          continue
        }
        sourcePath = indexed
      }
      const fileSize: number = this.fileSize(sourcePath)
      if (fileSize < 0) {
        library.missingAttachments++
        library.missingPortableAttachments++
        continue
      }
      const sourceAttachment: EndnoteXmlAttachment = new EndnoteXmlAttachment()
      sourceAttachment.relativePath = relativePath
      sourceAttachment.attachment.fileName = this.fileName(relativePath)
      sourceAttachment.attachment.fileSize = fileSize
      sourceAttachment.attachment.mimeType = 'application/pdf'
      sourceAttachment.attachment.isPrimary = imported.attachments.length === 0
      sourceAttachment.attachment.createdTime = imported.item.dateAdded
      imported.attachments.push(sourceAttachment)
      seenPaths.push(relativePath.toLowerCase())
    }
  }

  private portablePdfPath(rawLink: string): string {
    let link: string = this.decodePercent(rawLink.trim()).replace(new RegExp('\\\\', 'g'), '/')
    const lower: string = link.toLowerCase()
    if (lower.startsWith('internal-pdf://')) {
      link = link.substring('internal-pdf://'.length)
      if (this.isExternalPath(link)) return ''
      while (link.startsWith('./')) link = link.substring(2)
      if (!link.toLowerCase().startsWith('pdf/')) link = 'PDF/' + link
    } else {
      while (link.startsWith('./')) link = link.substring(2)
    }
    return this.isSafeRelativePath(link) ? link : ''
  }

  // Lazy, bounded filename index over the export root: built on the first
  // direct-path miss, maps lowercase file name -> first absolute path found.
  private nameIndex: Map<string, string> = new Map<string, string>()
  private nameIndexBuilt: boolean = false
  private static readonly NAME_INDEX_MAX_ENTRIES: number = 5000
  private static readonly NAME_INDEX_MAX_DEPTH: number = 6

  private lookupByFileName(exportRoot: string, name: string): string {
    if (!this.nameIndexBuilt) {
      this.nameIndexBuilt = true
      this.buildNameIndex(exportRoot, 0)
    }
    const hit: string | undefined = this.nameIndex.get(name.toLowerCase())
    return hit !== undefined ? hit : ''
  }

  private buildNameIndex(dir: string, depth: number): void {
    if (depth > EndnoteXmlParser.NAME_INDEX_MAX_DEPTH) return
    if (this.nameIndex.size >= EndnoteXmlParser.NAME_INDEX_MAX_ENTRIES) return
    let names: Array<string> = []
    try {
      names = this.listDir(dir)
    } catch (_e) {
      return
    }
    for (let i = 0; i < names.length; i++) {
      if (this.nameIndex.size >= EndnoteXmlParser.NAME_INDEX_MAX_ENTRIES) return
      const child: string = dir + '/' + names[i]
      let isDir: boolean = false
      try {
        isDir = this.is_directory(child)
      } catch (_e) {
        continue
      }
      if (isDir) {
        this.buildNameIndex(child, depth + 1)
        continue
      }
      const lower: string = names[i].toLowerCase()
      if (!this.nameIndex.has(lower)) {
        this.nameIndex.set(lower, child)
      }
    }
  }

  private isExternalPath(value: string): boolean {
    const normalized: string = value.trim().replace(new RegExp('\\\\', 'g'), '/')
    const lower: string = normalized.toLowerCase()
    const drivePattern: RegExp = new RegExp('^[a-z]:/', 'i')
    return normalized.startsWith('/') || drivePattern.test(normalized) || lower.startsWith('file://') ||
      lower.startsWith('http://') || lower.startsWith('https://')
  }

  private isExternalAttachmentLink(rawLink: string): boolean {
    let link: string = this.decodePercent(rawLink.trim()).replace(new RegExp('\\\\', 'g'), '/')
    if (link.toLowerCase().startsWith('internal-pdf://')) {
      link = link.substring('internal-pdf://'.length)
    }
    return this.isExternalPath(link)
  }

  private isSafeRelativePath(path: string): boolean {
    return path.length > 0 && !path.startsWith('/') && !path.startsWith('\\') &&
      path.indexOf('../') < 0 && path.indexOf('..\\') < 0 && path.indexOf(':') < 0
  }

  private mapReferenceType(name: string, number: string): string {
    const normalized: string = name.trim().toLowerCase()
    if (normalized === 'book' || normalized === 'edited book' || normalized === 'electronic book') return 'book'
    if (normalized === 'book section' || normalized === 'electronic book section') return 'bookSection'
    if (normalized === 'book chapter') return 'bookChapter'
    if (normalized === 'conference paper' || normalized === 'conference proceedings') return 'conferencePaper'
    if (normalized === 'thesis') return 'thesis'
    if (normalized === 'report' || normalized === 'government document') return 'report'
    if (normalized === 'generic') return 'misc'
    if (normalized === 'dataset') return 'dataset'
    if (normalized === 'computer program') return 'software'
    if (normalized === 'preprint') return 'preprint'
    if (normalized === 'standard') return 'standard'
    if (normalized === 'patent') return 'patent'
    if (normalized === 'web page' || normalized === 'blog' || normalized === 'online database') return 'webpage'
    if (normalized === 'newspaper article') return 'newspaperArticle'
    if (normalized === 'journal article' || normalized === 'electronic article') return 'journalArticle'
    const code: string = number.trim()
    if (code === '1') return 'book'
    if (code === '5') return 'bookSection'
    if (code === '10') return 'conferencePaper'
    if (code === '14') return 'report'
    if (code === '16') return 'webpage'
    if (code === '26') return 'patent'
    if (code === '32') return 'thesis'
    if (code === '13') return 'misc'
    if (code === '39') return 'standard'
    return 'journalArticle'
  }

  private normalizeDoi(value: string): string {
    let normalized: string = value.trim()
    normalized = normalized.replace(new RegExp('^doi\\s*:\\s*', 'i'), '')
    normalized = normalized.replace(new RegExp('^https?://(dx\\.)?doi\\.org/', 'i'), '')
    const doiPattern: RegExp = new RegExp('10\\.\\d{4,9}/[-._;()/:A-Z0-9]+', 'i')
    const match: RegExpMatchArray | null = normalized.match(doiPattern)
    return match === null ? '' : match[0].replace(new RegExp('[.,;]+$'), '')
  }

  private parseYear(value: string): number {
    const yearPattern: RegExp = new RegExp('(?:^|\\D)(1[5-9]\\d{2}|20\\d{2}|21\\d{2})(?:\\D|$)')
    const match: RegExpMatchArray | null = value.match(yearPattern)
    return match === null ? 0 : Number(match[1])
  }

  private parseRawXmlTree(xmlText: string): EndnoteXmlNode | null {
    let root: EndnoteXmlNode | null = null
    const openNodes: Array<EndnoteXmlNode> = []
    const tagPattern: RegExp = new RegExp('^<\\s*([^\\s/>]+)')
    const selfClosingPattern: RegExp = new RegExp('/\\s*>$')
    let cursor: number = 0
    while (cursor < xmlText.length) {
      const token: string = this.nextXmlToken(xmlText, cursor)
      if (token.length === 0) break
      cursor += token.length
      if (token.startsWith('<?') || token.startsWith('<!--')) continue
      if (token.startsWith('<![CDATA[')) {
        if (openNodes.length > 0) {
          openNodes[openNodes.length - 1].text += token.substring(9, token.length - 3)
        }
        continue
      }
      if (token.startsWith('</')) {
        const closingName: string = this.closingTagName(token)
        if (openNodes.length === 0 || closingName.length === 0 ||
          openNodes[openNodes.length - 1].name !== closingName) {
          throw new Error('EndNote XML 标签嵌套不完整或不匹配')
        }
        const closedNode: EndnoteXmlNode = openNodes[openNodes.length - 1]
        openNodes.pop()
        if (openNodes.length > 0 && closedNode.text.length > 0) {
          openNodes[openNodes.length - 1].text += ' ' + closedNode.text
        }
        continue
      }
      if (token.startsWith('<')) {
        if (token.startsWith('<!')) continue
        const tagMatch: RegExpMatchArray | null = token.match(tagPattern)
        if (tagMatch === null) continue
        const node: EndnoteXmlNode = new EndnoteXmlNode()
        node.name = this.localName(tagMatch[1])
        node.attributes = this.parseRawAttributes(token)
        if (openNodes.length > 0) {
          openNodes[openNodes.length - 1].children.push(node)
        } else if (root === null) {
          root = node
        }
        if (!selfClosingPattern.test(token)) openNodes.push(node)
        continue
      }
      if (openNodes.length > 0) openNodes[openNodes.length - 1].text += this.decodeXmlText(token)
    }
    if (openNodes.length > 0) throw new Error('EndNote XML 在文件结尾前被截断')
    return root
  }

  /** Scan one token at a time so parsing does not allocate a full token array. */
  private nextXmlToken(xmlText: string, offset: number): string {
    if (offset >= xmlText.length) return ''
    if (xmlText.charAt(offset) !== '<') {
      const nextTag: number = xmlText.indexOf('<', offset)
      return xmlText.substring(offset, nextTag < 0 ? xmlText.length : nextTag)
    }
    if (xmlText.startsWith('<!--', offset)) {
      const endComment: number = xmlText.indexOf('-->', offset + 4)
      if (endComment < 0) throw new Error('EndNote XML 包含未闭合注释')
      return xmlText.substring(offset, endComment + 3)
    }
    if (xmlText.startsWith('<![CDATA[', offset)) {
      const endCdata: number = xmlText.indexOf(']]>', offset + 9)
      if (endCdata < 0) throw new Error('EndNote XML 包含未闭合 CDATA')
      return xmlText.substring(offset, endCdata + 3)
    }
    let index: number = offset + 1
    let quote: string = ''
    while (index < xmlText.length) {
      const character: string = xmlText.charAt(index)
      if (quote.length > 0) {
        if (character === quote) quote = ''
      } else if (character === '"' || character === "'") {
        quote = character
      } else if (character === '>') {
        return xmlText.substring(offset, index + 1)
      }
      index++
    }
    throw new Error('EndNote XML 包含未闭合标签')
  }

  private closingTagName(token: string): string {
    let index: number = 2
    while (index < token.length && this.isXmlWhitespace(token.charAt(index))) index++
    const start: number = index
    while (index < token.length && !this.isXmlWhitespace(token.charAt(index)) &&
      token.charAt(index) !== '>') index++
    return start < index ? this.localName(token.substring(start, index)) : ''
  }

  private parseRawAttributes(tagToken: string): Array<EndnoteXmlAttribute> {
    const attributes: Array<EndnoteXmlAttribute> = []
    let index: number = 1
    while (index < tagToken.length && this.isXmlWhitespace(tagToken.charAt(index))) index++
    while (index < tagToken.length && !this.isXmlWhitespace(tagToken.charAt(index)) &&
      tagToken.charAt(index) !== '/' && tagToken.charAt(index) !== '>') index++
    while (index < tagToken.length) {
      while (index < tagToken.length && this.isXmlWhitespace(tagToken.charAt(index))) index++
      if (index >= tagToken.length || tagToken.charAt(index) === '/' || tagToken.charAt(index) === '>') break
      const nameStart: number = index
      while (index < tagToken.length && !this.isXmlWhitespace(tagToken.charAt(index)) &&
        tagToken.charAt(index) !== '=' && tagToken.charAt(index) !== '/' && tagToken.charAt(index) !== '>') index++
      const rawName: string = tagToken.substring(nameStart, index)
      while (index < tagToken.length && this.isXmlWhitespace(tagToken.charAt(index))) index++
      if (tagToken.charAt(index) !== '=') continue
      index++
      while (index < tagToken.length && this.isXmlWhitespace(tagToken.charAt(index))) index++
      const quote: string = tagToken.charAt(index)
      let rawValue: string = ''
      if (quote === '"' || quote === "'") {
        index++
        const valueStart: number = index
        while (index < tagToken.length && tagToken.charAt(index) !== quote) index++
        rawValue = tagToken.substring(valueStart, index)
        if (index < tagToken.length) index++
      } else {
        const valueStart: number = index
        while (index < tagToken.length && !this.isXmlWhitespace(tagToken.charAt(index)) &&
          tagToken.charAt(index) !== '/' && tagToken.charAt(index) !== '>') index++
        rawValue = tagToken.substring(valueStart, index)
      }
      const attribute: EndnoteXmlAttribute = new EndnoteXmlAttribute()
      attribute.name = this.localName(rawName)
      attribute.value = this.decodeXmlText(rawValue)
      attributes.push(attribute)
    }
    return attributes
  }

  private collectDescendants(node: EndnoteXmlNode, name: string, result: Array<EndnoteXmlNode>): void {
    for (let i: number = 0; i < node.children.length; i++) {
      if (node.children[i].name === name) result.push(node.children[i])
      this.collectDescendants(node.children[i], name, result)
    }
  }

  private directChild(node: EndnoteXmlNode, name: string): EndnoteXmlNode | null {
    for (let i: number = 0; i < node.children.length; i++) {
      if (node.children[i].name === name) return node.children[i]
    }
    return null
  }

  private directChildren(node: EndnoteXmlNode, name: string): Array<EndnoteXmlNode> {
    const result: Array<EndnoteXmlNode> = []
    for (let i: number = 0; i < node.children.length; i++) {
      if (node.children[i].name === name) result.push(node.children[i])
    }
    return result
  }

  private directText(node: EndnoteXmlNode, name: string): string {
    const child: EndnoteXmlNode | null = this.directChild(node, name)
    return child === null ? '' : this.nodeText(child)
  }

  private pathText(node: EndnoteXmlNode, parentName: string, childName: string): string {
    const parent: EndnoteXmlNode | null = this.directChild(node, parentName)
    return parent === null ? '' : this.directText(parent, childName)
  }

  private nodeText(node: EndnoteXmlNode): string {
    return node.text.replace(new RegExp('\\s+', 'g'), ' ').trim()
  }

  private attributeValue(node: EndnoteXmlNode, name: string): string {
    for (let i: number = 0; i < node.attributes.length; i++) {
      if (node.attributes[i].name === name) return node.attributes[i].value
    }
    return ''
  }

  private decodeXmlText(value: string): string {
    return value.replace(new RegExp('&lt;', 'g'), '<')
      .replace(new RegExp('&gt;', 'g'), '>')
      .replace(new RegExp('&quot;', 'g'), '"')
      .replace(new RegExp('&apos;', 'g'), "'")
      .replace(new RegExp('&amp;', 'g'), '&')
  }

  private decodePercent(value: string): string {
    try {
      return decodeURIComponent(value)
    } catch (_e) {
      return value
    }
  }

  private localName(name: string): string {
    const trimmed: string = name.trim()
    const delimiter: number = trimmed.lastIndexOf(':')
    return (delimiter >= 0 ? trimmed.substring(delimiter + 1) : trimmed).toLowerCase()
  }

  private isXmlWhitespace(value: string): boolean {
    return value === ' ' || value === '\t' || value === '\r' || value === '\n'
  }

  private listDir(dir: string): Array<string> {
    try {
      return fs.listFileSync(dir)
    } catch (_e) {
      return []
    }
  }

  private is_directory(path: string): boolean {
    try {
      return fs.statSync(path).isDirectory()
    } catch (_e) {
      return false
    }
  }

  private fileExists(path: string): boolean {
    try {
      return fs.accessSync(path)
    } catch (_e) {
      return false
    }
  }

  private fileSize(path: string): number {
    try {
      return fs.statSync(path).size
    } catch (_e) {
      return -1
    }
  }

  private fileName(path: string): string {
    const normalized: string = path.replace(new RegExp('\\\\', 'g'), '/')
    const slash: number = normalized.lastIndexOf('/')
    return slash >= 0 ? normalized.substring(slash + 1) : normalized
  }
}
