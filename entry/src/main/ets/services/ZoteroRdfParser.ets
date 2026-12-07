import { util, xml } from '@kit.ArkTS'
import { fileIo as fs } from '@kit.CoreFileKit'
import { LiteratureItem } from '../model/LiteratureItem'
import { Attachment } from '../model/Attachment'
import { Tag } from '../model/Tag'
import { Note } from '../model/Note'

class RdfAttribute {
  name: string = ''
  value: string = ''
}

class RdfNode {
  name: string = ''
  attributes: Array<RdfAttribute> = []
  text: string = ''
  children: Array<RdfNode> = []
}

export class ZoteroRdfCollection {
  key: string = ''
  name: string = ''
  parentKey: string = ''
  itemKeys: Array<string> = []
}

export class ZoteroRdfAttachment {
  attachment: Attachment = new Attachment()
  relativePath: string = ''
}

export class ZoteroRdfItem {
  key: string = ''
  item: LiteratureItem = new LiteratureItem()
  collectionKeys: Array<string> = []
  tags: Array<Tag> = []
  notes: Array<Note> = []
  attachments: Array<ZoteroRdfAttachment> = []
}

export class ZoteroRdfLibrary {
  collections: Array<ZoteroRdfCollection> = []
  items: Array<ZoteroRdfItem> = []
  missingAttachments: number = 0
  pdfAttachmentReferences: number = 0
  missingLinkedAttachments: number = 0
  missingStoredAttachments: number = 0
  missingExternalAttachments: number = 0
  missingOtherAttachments: number = 0
  resourceCount: number = 0
  typedResourceCount: number = 0
}

/** Parses Zotero's RDF/XML export without mutating the selected export folder. */
export class ZoteroRdfParser {
  private root: RdfNode | null = null
  private stack: Array<RdfNode> = []
  private pendingAttributes: Array<RdfAttribute> = []
  private resources: Map<string, RdfNode> = new Map<string, RdfNode>()
  private pendingTagToken: string = ''
  /** Alternative parent directory (e.g. the docs URI of the picked file's
   * folder) tried when the primary export root cannot reach files/. */
  private fallbackRoot: string = ''

  parse(rdfText: string, exportRoot: string, altRoot: string = ''): ZoteroRdfLibrary {
    const upper: string = rdfText.toUpperCase()
    if (upper.indexOf('<!DOCTYPE') >= 0 || upper.indexOf('<!ENTITY') >= 0) {
      throw new Error('Zotero RDF contains a forbidden XML entity declaration')
    }
    this.root = null
    this.stack = []
    this.pendingAttributes = []
    this.resources.clear()
    this.pendingTagToken = ''
    this.fallbackRoot = altRoot.replace(/\\/g, '/').replace(/\/$/, '')
    // XmlPullParser on some HarmonyOS releases exposes the RDF structure and
    // attributes but drops element text (including z:itemType). Build the RDF
    // tree from the source in one pass so names, attributes and text always
    // remain aligned. Keep the platform parser as a defensive fallback for a
    // malformed/unsupported document that yields no root node here.
    this.root = this.parseRawXmlTree(rdfText)
    if (this.root === null) {
      this.parseXml(rdfText)
      this.hydrateTextFromRawXml(rdfText)
    }
    const library: ZoteroRdfLibrary = new ZoteroRdfLibrary()
    if (this.root === null) return library
    this.indexResources(this.root)
    library.resourceCount = this.resources.size
    library.typedResourceCount = this.countTypedResources()
    const collectionByKey: Map<string, ZoteroRdfCollection> = this.parseCollections()
    const itemByKey: Map<string, ZoteroRdfItem> = this.parseItems(exportRoot, library)
    this.applyCollectionRelations(collectionByKey, itemByKey)
    library.collections = Array.from(collectionByKey.values())
    library.items = Array.from(itemByKey.values())
    return library
  }

  private parseXml(xmlText: string): void {
    const encoder: util.TextEncoder = new util.TextEncoder()
    const bytes: Uint8Array = encoder.encodeInto(xmlText)
    const buffer: ArrayBuffer = new ArrayBuffer(bytes.byteLength)
    new Uint8Array(buffer).set(bytes)
    const parser: xml.XmlPullParser = new xml.XmlPullParser(buffer, 'UTF-8')
    const options: xml.ParseOptions = {
      ignoreNameSpace: true,
      supportDoctype: false,
      // Harmony reports a start tag, its text, and the end tag as separate
      // tag-value callbacks. Keep the latest callback token so the following
      // EventType token can consume the corresponding text value.
      tagValueCallbackFunction: (name: string, value: string): boolean => {
        this.pendingTagToken = name + value
        return true
      },
      tokenValueCallbackFunction: (eventType: xml.EventType, parseInfo: xml.ParseInfo): boolean => {
        this.handleToken(eventType, parseInfo)
        return true
      },
      attributeValueCallbackFunction: (name: string, value: string): boolean => {
        const attribute: RdfAttribute = new RdfAttribute()
        // Some HarmonyOS XML parser versions preserve namespace prefixes for
        // attributes even when ignoreNameSpace is enabled. Zotero relies on
        // rdf:about, rdf:resource and rdf:nodeID for every resource relation.
        attribute.name = this.localName(name)
        attribute.value = value
        this.pendingAttributes.push(attribute)
        return true
      }
    }
    parser.parseXml(options)
  }

  /**
   * Builds the subset of XML needed by Zotero RDF exports without evaluating
   * DTDs or external entities. A single pass is important here: it prevents
   * text from drifting to another node when the platform parser normalizes
   * namespaced or nested RDF resources differently.
   */
  private parseRawXmlTree(xmlText: string): RdfNode | null {
    let root: RdfNode | null = null
    const openNodes: Array<RdfNode> = []
    let cursor: number = 0
    while (cursor < xmlText.length) {
      const token: string = this.nextXmlToken(xmlText, cursor)
      if (token.length === 0) break
      cursor += token.length
      if (token.startsWith('<?') || token.startsWith('<!--') || token.startsWith('<!DOCTYPE')) continue
      if (token.startsWith('<![CDATA[')) {
        if (openNodes.length > 0) {
          openNodes[openNodes.length - 1].text += token.substring(9, token.length - 3)
        }
        continue
      }
      if (token.startsWith('</')) {
        const closingName: string = this.localName(token.substring(2, token.length - 1).trim())
        if (openNodes.length === 0 || openNodes[openNodes.length - 1].name !== closingName) {
          throw new Error('Zotero RDF has mismatched XML tags')
        }
        openNodes.pop()
        continue
      }
      if (token.startsWith('<')) {
        if (token.startsWith('<!')) continue
        const tagMatch: RegExpMatchArray | null = token.match(/^<\s*([^\s/>]+)/)
        if (tagMatch === null) continue
        const node: RdfNode = new RdfNode()
        node.name = this.localName(tagMatch[1])
        node.attributes = this.parseRawAttributes(token)
        if (openNodes.length > 0) {
          openNodes[openNodes.length - 1].children.push(node)
        } else if (root === null) {
          root = node
        }
        if (!/\/\s*>$/.test(token)) openNodes.push(node)
        continue
      }
      if (openNodes.length > 0) {
        openNodes[openNodes.length - 1].text += this.decodeXmlText(token)
      }
    }
    if (openNodes.length > 0) throw new Error('Zotero RDF is truncated or has mismatched XML tags')
    return root
  }

  /** Returns one XML/text token without materializing a second full token array. */
  private nextXmlToken(xmlText: string, offset: number): string {
    if (offset >= xmlText.length) return ''
    if (xmlText.charAt(offset) !== '<') {
      const nextTag: number = xmlText.indexOf('<', offset)
      return xmlText.substring(offset, nextTag < 0 ? xmlText.length : nextTag)
    }
    if (xmlText.startsWith('<!--', offset)) {
      const endComment: number = xmlText.indexOf('-->', offset + 4)
      if (endComment < 0) throw new Error('Zotero RDF contains an unterminated comment')
      return xmlText.substring(offset, endComment + 3)
    }
    if (xmlText.startsWith('<![CDATA[', offset)) {
      const endCdata: number = xmlText.indexOf(']]>', offset + 9)
      if (endCdata < 0) throw new Error('Zotero RDF contains unterminated CDATA')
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
    throw new Error('Zotero RDF contains an unterminated XML tag')
  }

  private parseRawAttributes(tagToken: string): Array<RdfAttribute> {
    const attributes: Array<RdfAttribute> = []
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
      if (tagToken.charAt(index) !== '=') {
        while (index < tagToken.length && !this.isXmlWhitespace(tagToken.charAt(index)) &&
          tagToken.charAt(index) !== '>') index++
        continue
      }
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
      const attribute: RdfAttribute = new RdfAttribute()
      attribute.name = this.localName(rawName)
      attribute.value = this.decodeXmlText(rawValue)
      attributes.push(attribute)
    }
    return attributes
  }

  private isXmlWhitespace(value: string): boolean {
    return value === ' ' || value === '\t' || value === '\r' || value === '\n'
  }

  /**
   * Some HarmonyOS XmlPullParser builds expose element/attribute tokens but
   * return an empty ParseInfo.getText() for namespaced RDF. The system parser
   * still owns structure and reference parsing; this linear scanner only
   * hydrates direct text nodes onto that already-built tree.
   */
  private hydrateTextFromRawXml(xmlText: string): void {
    if (this.root === null) return
    const nodes: Array<RdfNode> = []
    this.flattenNodes(this.root, nodes)
    for (let i: number = 0; i < nodes.length; i++) nodes[i].text = ''
    const openNodes: Array<RdfNode> = []
    let nodeIndex: number = 0
    let cursor: number = 0
    while (cursor < xmlText.length) {
      const token: string = this.nextXmlToken(xmlText, cursor)
      if (token.length === 0) break
      cursor += token.length
      if (token.startsWith('<?') || token.startsWith('<!--') || token.startsWith('<!DOCTYPE')) continue
      if (token.startsWith('<![CDATA[')) {
        if (openNodes.length > 0) {
          openNodes[openNodes.length - 1].text += token.substring(9, token.length - 3)
        }
        continue
      }
      if (token.startsWith('</')) {
        if (openNodes.length > 0) openNodes.pop()
        continue
      }
      if (token.startsWith('<')) {
        if (token.startsWith('<!')) continue
        const tagMatch: RegExpMatchArray | null = token.match(/^<\s*([^\s/>]+)/)
        if (tagMatch === null) continue
        const expected: string = this.localName(tagMatch[1])
        while (nodeIndex < nodes.length && nodes[nodeIndex].name !== expected) nodeIndex++
        if (nodeIndex >= nodes.length) continue
        const node: RdfNode = nodes[nodeIndex]
        nodeIndex++
        openNodes.push(node)
        if (/\/\s*>$/.test(token)) openNodes.pop()
        continue
      }
      if (openNodes.length > 0) {
        openNodes[openNodes.length - 1].text += this.decodeXmlText(token)
      }
    }
  }

  private flattenNodes(node: RdfNode, target: Array<RdfNode>): void {
    target.push(node)
    for (let i: number = 0; i < node.children.length; i++) this.flattenNodes(node.children[i], target)
  }

  private decodeXmlText(value: string): string {
    let decoded: string = value
      .replace(/&lt;/g, '<')
      .replace(/&gt;/g, '>')
      .replace(/&quot;/g, '"')
      .replace(/&apos;/g, "'")
      .replace(/&amp;/g, '&')
    decoded = decoded.replace(/&#x([0-9a-fA-F]+);/g,
      (_match: string, hex: string): string => this.fromCodePoint(parseInt(hex, 16)))
    decoded = decoded.replace(/&#([0-9]+);/g,
      (_match: string, decimal: string): string => this.fromCodePoint(parseInt(decimal, 10)))
    return decoded
  }

  private fromCodePoint(codePoint: number): string {
    if (codePoint <= 0xFFFF) return String.fromCharCode(codePoint)
    const adjusted: number = codePoint - 0x10000
    return String.fromCharCode(0xD800 + (adjusted >> 10), 0xDC00 + (adjusted & 0x3FF))
  }

  private handleToken(eventType: xml.EventType, parseInfo: xml.ParseInfo): void {
    const callbackToken: string = this.pendingTagToken
    this.pendingTagToken = ''
    if (eventType === xml.EventType.START_TAG) {
      const node: RdfNode = new RdfNode()
      // Normalize both prefixed (z:itemType) and namespace-stripped
      // (itemType) parser output to one representation.
      node.name = this.localName(parseInfo.getName())
      node.attributes = this.pendingAttributes
      this.pendingAttributes = []
      if (this.stack.length > 0) {
        this.stack[this.stack.length - 1].children.push(node)
      } else {
        this.root = node
      }
      this.stack.push(node)
    } else if (eventType === xml.EventType.END_TAG) {
      if (this.stack.length > 0) this.stack.pop()
    } else if (eventType === xml.EventType.TEXT || eventType === xml.EventType.CDSECT ||
      eventType === xml.EventType.ENTITY_REFERENCE) {
      if (this.stack.length > 0) {
        const parsedText: string = parseInfo.getText()
        this.stack[this.stack.length - 1].text += parsedText.length > 0 ? parsedText : callbackToken
      }
    }
  }

  private indexResources(node: RdfNode): void {
    const key: string = this.subjectKey(node)
    if (key.length > 0 && (node.children.length > 0 || node.text.trim().length > 0)) {
      this.resources.set(key, node)
    }
    for (let i: number = 0; i < node.children.length; i++) this.indexResources(node.children[i])
  }

  private countTypedResources(): number {
    let count: number = 0
    const entries: Array<[string, RdfNode]> = Array.from(this.resources.entries())
    for (let i: number = 0; i < entries.length; i++) {
      if (this.directText(entries[i][1], 'itemType').trim().length > 0) count++
    }
    return count
  }

  private parseCollections(): Map<string, ZoteroRdfCollection> {
    const collections: Map<string, ZoteroRdfCollection> = new Map<string, ZoteroRdfCollection>()
    const entries: Array<[string, RdfNode]> = Array.from(this.resources.entries())
    for (let i: number = 0; i < entries.length; i++) {
      const key: string = entries[i][0]
      const node: RdfNode = entries[i][1]
      if (!this.isCollection(node)) continue
      const collection: ZoteroRdfCollection = new ZoteroRdfCollection()
      collection.key = key
      collection.name = this.directText(node, 'title').trim()
      if (collection.name.length === 0) collection.name = '未命名分类'
      const parts: Array<RdfNode> = this.directChildren(node, 'hasPart')
      for (let j: number = 0; j < parts.length; j++) {
        const partKey: string = this.referenceKey(parts[j])
        if (partKey.length > 0) collection.itemKeys.push(partKey)
      }
      collections.set(key, collection)
    }
    return collections
  }

  private parseItems(exportRoot: string, library: ZoteroRdfLibrary): Map<string, ZoteroRdfItem> {
    const items: Map<string, ZoteroRdfItem> = new Map<string, ZoteroRdfItem>()
    const entries: Array<[string, RdfNode]> = Array.from(this.resources.entries())
    for (let i: number = 0; i < entries.length; i++) {
      const key: string = entries[i][0]
      const node: RdfNode = entries[i][1]
      const itemType: string = this.directText(node, 'itemType').trim()
      if (itemType.length === 0 || itemType === 'attachment' || itemType === 'note') continue
      const record: ZoteroRdfItem = new ZoteroRdfItem()
      record.key = key
      record.item = this.parseLiteratureItem(node, itemType)
      record.tags = this.parseTags(node)
      record.notes = this.parseNotes(node)
      record.attachments = this.parseAttachments(node, exportRoot, library)
      items.set(key, record)
    }
    return items
  }

  private parseLiteratureItem(node: RdfNode, itemType: string): LiteratureItem {
    const item: LiteratureItem = new LiteratureItem()
    item.itemType = itemType
    item.title = this.directText(node, 'title').trim()
    item.author = this.parseCreators(node)
    const dateText: string = this.firstNonEmpty([
      this.directText(node, 'date'), this.directText(node, 'issued'), this.directText(node, 'dateSubmitted')
    ])
    item.year = this.parseYear(dateText)
    item.summary = this.firstNonEmpty([
      this.directText(node, 'abstract'), this.directText(node, 'description')
    ])
    item.pages = this.directText(node, 'pages').trim()
    item.conference = this.referencedText(node, 'presentedAt', 'title')
    item.publisher = this.referencedText(node, 'publisher', 'name')
    item.link = this.parseUrl(node)
    const chain: Array<RdfNode> = this.containerChain(node)
    item.publication = this.firstFieldInNodes(chain, 'title')
    item.volume = this.firstFieldInNodes(chain, 'volume')
    item.issue = this.firstFieldInNodes(chain, 'number')
    item.doi = this.parseDoi(chain)
    const tags: Array<Tag> = this.parseTags(node)
    const tagNames: Array<string> = []
    for (let i: number = 0; i < tags.length; i++) tagNames.push(tags[i].name)
    item.keywords = tagNames.join(', ')
    item.dateAdded = Date.now()
    item.dateModified = item.dateAdded
    item.fileType = 'pdf'
    return item
  }

  private parseCreators(node: RdfNode): string {
    const creatorProperties: Array<string> = ['authors', 'editors', 'contributors', 'creators', 'creator']
    const names: Array<string> = []
    for (let i: number = 0; i < creatorProperties.length; i++) {
      const property: RdfNode | null = this.directChild(node, creatorProperties[i])
      if (property === null) continue
      const visited: Array<RdfNode> = []
      this.collectCreatorNames(property, names, visited)
      if (names.length > 0 && (creatorProperties[i] === 'authors' || creatorProperties[i] === 'creator')) break
    }
    if (names.length === 0) {
      const directAuthor: string = this.directText(node, 'creator').trim()
      if (directAuthor.length > 0) names.push(directAuthor)
    }
    return names.join(', ')
  }

  private collectCreatorNames(node: RdfNode, names: Array<string>, visited: Array<RdfNode>): void {
    if (visited.indexOf(node) >= 0) return
    visited.push(node)
    const key: string = this.referenceKey(node)
    if (key.length > 0) {
      const target: RdfNode | null = this.resources.get(key) ?? null
      if (target !== null && target !== node) {
        this.collectCreatorNames(target, names, visited)
        return
      }
    }
    if (node.text.trim().length > 0 && node.children.length === 0) {
      const textName: string = node.text.trim()
      if (textName.length > 0 && names.indexOf(textName) < 0) names.push(textName)
      return
    }
    const surname: string = this.directText(node, 'surname').trim()
    const givenName: string = this.directText(node, 'givenName').trim()
    const fullName: string = this.directText(node, 'name').trim()
    const creatorName: string = fullName.length > 0 ? fullName :
      (givenName.length > 0 ? givenName + ' ' + surname : surname)
    if (creatorName.trim().length > 0 && names.indexOf(creatorName.trim()) < 0) names.push(creatorName.trim())
    for (let i: number = 0; i < node.children.length; i++) {
      const child: RdfNode = node.children[i]
      if (child.name === 'li' || child.name.match(/^_\d+$/) !== null || child.name === 'Seq' ||
        child.name === 'Bag' || child.name === 'Person' || child.name === 'Description' ||
        child.name === 'creator' || child.name === 'author') {
        this.collectCreatorNames(child, names, visited)
      }
    }
  }

  private parseTags(node: RdfNode): Array<Tag> {
    const tags: Array<Tag> = []
    const subjects: Array<RdfNode> = this.directChildren(node, 'subject')
    for (let i: number = 0; i < subjects.length; i++) {
      let value: string = subjects[i].text.trim()
      const target: RdfNode | null = this.resolveNode(subjects[i])
      if (value.length === 0 && target !== null) value = this.directText(target, 'value').trim()
      if (value.length === 0 || this.hasTag(tags, value)) continue
      const tag: Tag = new Tag()
      tag.name = value
      tags.push(tag)
    }
    return tags
  }

  private parseNotes(node: RdfNode): Array<Note> {
    const notes: Array<Note> = []
    const refs: Array<RdfNode> = this.directChildren(node, 'isReferencedBy')
    for (let i: number = 0; i < refs.length; i++) {
      const target: RdfNode | null = this.resolveNode(refs[i])
      if (target === null) continue
      const content: string = this.directText(target, 'value').trim()
      if (content.length === 0) continue
      const note: Note = new Note()
      note.content = content
      note.dateAdded = Date.now()
      note.dateModified = note.dateAdded
      notes.push(note)
    }
    return notes
  }

  private parseAttachments(
    node: RdfNode,
    exportRoot: string,
    library: ZoteroRdfLibrary
  ): Array<ZoteroRdfAttachment> {
    const attachments: Array<ZoteroRdfAttachment> = []
    const links: Array<RdfNode> = this.directChildren(node, 'link')
    for (let i: number = 0; i < links.length; i++) {
      const target: RdfNode | null = this.resolveNode(links[i])
      if (target === null || this.directText(target, 'itemType').trim() !== 'attachment') continue
      const mimeType: string = this.directText(target, 'type').trim()
      const rawPath: string = this.attachmentPath(target)
      const isPdf: boolean = mimeType === 'application/pdf' || rawPath.toLowerCase().endsWith('.pdf')
      if (!isPdf) continue
      library.pdfAttachmentReferences++
      const relativePath: string = this.safeAttachmentRelativePath(exportRoot, rawPath)
      let usablePath: string = relativePath.length > 0 ? exportRoot + '/' + relativePath : ''
      if (usablePath.length === 0 || !this.fileExists(usablePath)) {
        // The primary root may be unreachable on phone sandboxes when only the
        // .rdf file itself was picked — retry through the folder's docs URI.
        if (usablePath.length > 0 && this.fallbackRoot.length > 0) {
          const altPath: string = this.fallbackRoot + '/' + relativePath
          if (this.fileExists(altPath)) usablePath = altPath
        }
      }
      if (usablePath.length === 0 || !this.fileExists(usablePath)) {
        library.missingAttachments++
        const diagnosticPath: string = this.decodeAttachmentPath(rawPath)
        const diagnosticLower: string = diagnosticPath.toLowerCase()
        if (diagnosticLower.startsWith('attachments:')) {
          library.missingLinkedAttachments++
        } else if (diagnosticLower.startsWith('storage:')) {
          library.missingStoredAttachments++
        } else if (diagnosticLower.startsWith('file://') || diagnosticPath.startsWith('/') ||
          diagnosticPath.match(/^[a-zA-Z]:[\\/]/) !== null) {
          library.missingExternalAttachments++
        } else {
          library.missingOtherAttachments++
        }
        continue
      }
      const record: ZoteroRdfAttachment = new ZoteroRdfAttachment()
      const attachment: Attachment = new Attachment()
      attachment.id = this.safeId(this.subjectKey(target))
      attachment.fileName = this.fileName(relativePath)
      attachment.fileSize = this.fileSize(usablePath)
      attachment.mimeType = mimeType.length > 0 ? mimeType : 'application/pdf'
      attachment.isPrimary = attachments.length === 0
      attachment.createdTime = Date.now()
      record.attachment = attachment
      record.relativePath = relativePath
      attachments.push(record)
    }
    return attachments
  }

  private applyCollectionRelations(
    collections: Map<string, ZoteroRdfCollection>,
    items: Map<string, ZoteroRdfItem>
  ): void {
    const collectionList: Array<ZoteroRdfCollection> = Array.from(collections.values())
    for (let i: number = 0; i < collectionList.length; i++) {
      const parent: ZoteroRdfCollection = collectionList[i]
      for (let j: number = 0; j < parent.itemKeys.length; j++) {
        const childKey: string = parent.itemKeys[j]
        const childCollection: ZoteroRdfCollection | undefined = collections.get(childKey)
        if (childCollection !== undefined) {
          childCollection.parentKey = parent.key
          continue
        }
        const item: ZoteroRdfItem | undefined = items.get(childKey)
        if (item !== undefined && item.collectionKeys.indexOf(parent.key) < 0) item.collectionKeys.push(parent.key)
      }
    }
  }

  private containerChain(node: RdfNode): Array<RdfNode> {
    const chain: Array<RdfNode> = [node]
    let current: RdfNode = node
    for (let i: number = 0; i < 3; i++) {
      const property: RdfNode | null = this.directChild(current, 'isPartOf')
      if (property === null) break
      const target: RdfNode | null = this.resolveNode(property)
      if (target === null || chain.indexOf(target) >= 0) break
      chain.push(target)
      current = target
    }
    return chain
  }

  private parseDoi(nodes: Array<RdfNode>): string {
    for (let i: number = 0; i < nodes.length; i++) {
      const identifiers: Array<RdfNode> = this.directChildren(nodes[i], 'identifier')
      for (let j: number = 0; j < identifiers.length; j++) {
        let value: string = identifiers[j].text.trim()
        const target: RdfNode | null = this.resolveNode(identifiers[j])
        if (value.length === 0 && target !== null) value = this.directText(target, 'value').trim()
        const match: RegExpMatchArray | null = value.match(/^DOI\s+(.+)$/i)
        if (match !== null) return match[1].trim()
      }
    }
    return ''
  }

  private parseUrl(node: RdfNode): string {
    const identifiers: Array<RdfNode> = this.directChildren(node, 'identifier')
    for (let i: number = 0; i < identifiers.length; i++) {
      let value: string = identifiers[i].text.trim()
      const target: RdfNode | null = this.resolveNode(identifiers[i])
      if (value.length === 0 && target !== null) value = this.directText(target, 'value').trim()
      if (value.startsWith('http://') || value.startsWith('https://')) return value
    }
    const about: string = this.attribute(node, 'about')
    return about.startsWith('http://') || about.startsWith('https://') ? about : ''
  }

  private attachmentPath(node: RdfNode): string {
    const pathNode: RdfNode | null = this.directChild(node, 'path')
    if (pathNode !== null) return this.firstNonEmpty([
      pathNode.text.trim(), this.attribute(pathNode, 'resource')
    ])
    const resourceNode: RdfNode | null = this.directChild(node, 'resource')
    if (resourceNode !== null) return this.firstNonEmpty([
      resourceNode.text.trim(), this.attribute(resourceNode, 'resource')
    ])
    return ''
  }

  private safeAttachmentRelativePath(exportRoot: string, rawPath: string): string {
    if (rawPath.length === 0) return ''
    let decoded: string = this.decodeAttachmentPath(rawPath)
    if (decoded.toLowerCase().startsWith('file://')) decoded = decoded.substring('file://'.length)
    const root: string = exportRoot.replace(/\\/g, '/').replace(/\/$/, '')
    // Windows file URIs use file:///C:/..., while the selected root is C:/...
    if (decoded.startsWith('/') && root.match(/^[a-zA-Z]:\//) !== null) {
      decoded = decoded.substring(1)
    }
    if (decoded.toLowerCase().startsWith(root.toLowerCase() + '/')) {
      decoded = decoded.substring(root.length + 1)
    }
    if (decoded.toLowerCase().startsWith('attachments:')) {
      let linkedPath: string = decoded.substring('attachments:'.length)
      while (linkedPath.startsWith('./')) linkedPath = linkedPath.substring(2)
      if (!this.isSafeRelativePath(linkedPath)) return ''
      if (this.fileExists(exportRoot + '/' + linkedPath)) return linkedPath
      const nestedPath: string = 'attachments/' + linkedPath
      return this.fileExists(exportRoot + '/' + nestedPath) ? nestedPath : ''
    }
    // A storage: path is internal to another Zotero profile and does not carry
    // its eight-character storage directory key. It is intentionally rejected;
    // a portable RDF export must convert it to files/<attachment-id>/<name>.
    if (decoded.toLowerCase().startsWith('storage:')) return ''
    while (decoded.startsWith('./')) decoded = decoded.substring(2)
    return this.isSafeRelativePath(decoded) ? decoded : ''
  }

  private isSafeRelativePath(path: string): boolean {
    return path.length > 0 && !path.startsWith('/') && !path.startsWith('\\') &&
      path.indexOf(':') < 0 && path.indexOf('../') < 0 && path.indexOf('..\\') < 0
  }

  private decodeAttachmentPath(rawPath: string): string {
    let decoded: string = rawPath
    try {
      decoded = decodeURIComponent(rawPath)
    } catch (_e) {
      decoded = rawPath
    }
    return decoded.replace(/\\/g, '/')
  }

  private resolveNode(property: RdfNode): RdfNode | null {
    const key: string = this.referenceKey(property)
    if (key.length > 0) return this.resources.get(key) ?? null
    if (property.children.length > 0) return property.children[0]
    return null
  }

  private referenceKey(node: RdfNode): string {
    const resource: string = this.attribute(node, 'resource')
    if (resource.length > 0) return resource
    const nodeId: string = this.attribute(node, 'nodeID')
    if (nodeId.length > 0) return '_:' + nodeId
    if (node.children.length > 0) return this.subjectKey(node.children[0])
    return ''
  }

  private subjectKey(node: RdfNode): string {
    const about: string = this.attribute(node, 'about')
    if (about.length > 0) return about
    const nodeId: string = this.attribute(node, 'nodeID')
    if (nodeId.length > 0) return '_:' + nodeId
    const id: string = this.attribute(node, 'ID')
    return id.length > 0 ? '#' + id : ''
  }

  private isCollection(node: RdfNode): boolean {
    if (node.name === 'Collection') return true
    const types: Array<RdfNode> = this.directChildren(node, 'type')
    for (let i: number = 0; i < types.length; i++) {
      const value: string = this.firstNonEmpty([types[i].text.trim(), this.attribute(types[i], 'resource')])
      if (value.endsWith('#Collection')) return true
    }
    return false
  }

  private referencedText(node: RdfNode, propertyName: string, fieldName: string): string {
    const property: RdfNode | null = this.directChild(node, propertyName)
    if (property === null) return ''
    const target: RdfNode | null = this.resolveNode(property)
    return target === null ? '' : this.directText(target, fieldName).trim()
  }

  private firstFieldInNodes(nodes: Array<RdfNode>, fieldName: string): string {
    for (let i: number = 1; i < nodes.length; i++) {
      const value: string = this.directText(nodes[i], fieldName).trim()
      if (value.length > 0) return value
    }
    return this.directText(nodes[0], fieldName).trim()
  }

  private directText(node: RdfNode, name: string): string {
    const child: RdfNode | null = this.directChild(node, name)
    return child === null ? '' : child.text.trim()
  }

  private directChild(node: RdfNode, name: string): RdfNode | null {
    for (let i: number = 0; i < node.children.length; i++) {
      if (node.children[i].name === name) return node.children[i]
    }
    return null
  }

  private directChildren(node: RdfNode, name: string): Array<RdfNode> {
    const matches: Array<RdfNode> = []
    for (let i: number = 0; i < node.children.length; i++) {
      if (node.children[i].name === name) matches.push(node.children[i])
    }
    return matches
  }

  private attribute(node: RdfNode, name: string): string {
    const expected: string = this.localName(name)
    for (let i: number = 0; i < node.attributes.length; i++) {
      if (this.localName(node.attributes[i].name) === expected) return node.attributes[i].value
    }
    return ''
  }

  private localName(name: string): string {
    const trimmed: string = name.trim()
    let delimiter: number = trimmed.lastIndexOf(':')
    delimiter = Math.max(delimiter, trimmed.lastIndexOf('}'))
    delimiter = Math.max(delimiter, trimmed.lastIndexOf('#'))
    delimiter = Math.max(delimiter, trimmed.lastIndexOf('/'))
    delimiter = Math.max(delimiter, trimmed.lastIndexOf('|'))
    return delimiter >= 0 ? trimmed.substring(delimiter + 1) : trimmed
  }

  private parseYear(value: string): number {
    const match: RegExpMatchArray | null = value.match(/(?:^|\D)(1[5-9]\d{2}|20\d{2}|21\d{2})(?:\D|$)/)
    return match === null ? 0 : Number(match[1])
  }

  private hasTag(tags: Array<Tag>, name: string): boolean {
    const normalized: string = name.trim().toLowerCase()
    for (let i: number = 0; i < tags.length; i++) {
      if (tags[i].name.trim().toLowerCase() === normalized) return true
    }
    return false
  }

  private firstNonEmpty(values: Array<string>): string {
    for (let i: number = 0; i < values.length; i++) {
      if (values[i].trim().length > 0) return values[i].trim()
    }
    return ''
  }

  private safeId(value: string): string {
    return value.replace(/^#item_/, '').replace(/[^0-9a-zA-Z]/g, '').toUpperCase()
  }

  private fileName(path: string): string {
    const slash: number = path.lastIndexOf('/')
    return slash >= 0 ? path.substring(slash + 1) : path
  }

  private fileExists(path: string): boolean {
    try {
      return fs.accessSync(path)
    } catch (_e) {
    }
    // Some provider mounts reject plain paths for files next to a picked
    // document while accepting the same location as a file:// URI.
    try {
      return fs.accessSync('file://' + path)
    } catch (_e) {
      return false
    }
  }

  private fileSize(path: string): number {
    try {
      return fs.statSync(path).size
    } catch (_e) {
      return 0
    }
  }
}
