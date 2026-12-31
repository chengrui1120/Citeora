import { hash as fileHash, picker } from '@kit.CoreFileKit'
import { ServiceMsg } from '../utils/ServiceMsg'
import { fileIo as fs } from '@kit.CoreFileKit'
import { fileShare } from '@kit.CoreFileKit'
import { fileUri } from '@kit.CoreFileKit'
import { common, Want, wantConstant } from '@kit.AbilityKit'
import { BusinessError, zlib } from '@kit.BasicServicesKit'
import { PreferencesUtil } from '../utils/PreferencesUtil'
import { FolderPickerHelper } from '../utils/FolderPickerHelper'
import { DBHelper } from '../model/DBHelper'
import { Attachment } from '../model/Attachment'
import { LiteratureItem } from '../model/LiteratureItem'
import { Collection } from '../model/Collection'
import { Tag } from '../model/Tag'
import { CloudOrganization, OrganizationLinkChange } from '../model/CloudOrganization'
import { Note } from '../model/Note'
import { hilog } from '@kit.PerformanceAnalysisKit'
import { AsyncHasher, Sha256Compat, SyncHasher } from '../utils/Sha256Compat'
import { taskpool } from '@kit.ArkTS'
import { verifyLockedImport } from '../utils/ImportDigest'

const DOMAIN: number = 0xA000
const TAG: string = 'StorageService'
const STORAGE_DIR: string = 'Storage'
const COLLECTIONS_DIR: string = 'Collections'
// The user-visible sandbox projection deliberately matches the WebDAV root.
// Storage/ remains the compatibility-safe authoritative store until every
// existing installation has completed a verified migration.
const INTERNAL_LIBRARY_DIR: string = 'Citeora'
const INCOMING_DIR: string = '.citeora-incoming'
const TRASH_DIR: string = '.citeora-trash'
const METADATA_FILE: string = 'metadata.json'

interface PublicationCopy {
  id: string
  fileName: string
  digest: string
}

interface RetainedDuplicate {
  row: Attachment
  path: string
  registrations: string[]
  removed: boolean
  original: string
  digest: string
}

class ItemMetadataFile {
  publicationCopies?: PublicationCopy[]
  schemaVersion: number = 1
  itemKey: string = ''
  item: LiteratureItem = new LiteratureItem()
  attachment: Attachment | null = null
  attachments: Array<Attachment> = []
  collections: Array<Collection> = []
  tags: Array<Tag> = []
  notes: Array<Note> = []
  generatedAt: number = 0
}

export class StorageMigrationResult {
  success: boolean = false
  migrated: number = 0
  failed: number = 0
  skipped: number = 0
  oldDataRemoved: boolean = false
  message: string = ''
}

class MigrationReplacement {
  destinationPath: string = ''
  backupPath: string = ''
}

// Bound metadata for malformed input while allowing long annotation histories.
const MAX_PDF_REVISIONS: number = 8192

export interface ImportVerification {
  expected?: string
  confirm?: () => boolean
  // An archive or a byte comparison, never a PDF publication proof.
  digestOnly?: boolean
}

export interface DirectoryProgress {
  phase: string
  completed: number
  total: number
  name: string
}

export type DirectoryObserver = (event: DirectoryProgress) => void

// One counter per pass, never global. A file advances only after the actual
// copy and verification succeed. Watching progress cannot abort publication.
class DirectoryCounter {
  private phase: string = ''
  private completed: number = 0
  private total: number = -1
  private observer: DirectoryObserver

  constructor(observer: DirectoryObserver) {
    this.observer = observer
  }

  start(phase: string, total: number): void {
    this.phase = phase
    this.completed = 0
    this.total = total
    this.report('')
  }

  async files(trashed: boolean): Promise<void> {
    let total: number = -1
    try {
      total = await DBHelper.queryMirrorAttachmentCount(trashed)
    } catch (_unavailable) {
      // The count is a display hint, never an input to the sync.
    }
    this.start(trashed ? 'trash' : 'mirror', total)
  }

  report(name: string, finished: boolean = false): void {
    if (name && this.completed >= this.total) this.total = -1
    if (finished) this.completed++
    try {
      this.observer({ phase: this.phase, completed: this.completed, total: this.total, name: name })
    } catch (_ui) {
    }
  }
}

interface PendingImport {
  row: Attachment
  digest: string
  stamp: string
}

interface HeldFile {
  proofRevision?: number
  proofJournal?: string
  restoreBeforeDigest?: string
  restoreBeforeSize?: number
  restoreDigestPending?: boolean
  restoreShortBackupStamp?: string
  unpublished?: boolean
  deferredStamp?: string
  copiedStamp?: string
  restoreStamp?: string
  restoreSourceStamp?: string
  restoreDigest?: string
  path: string
  temporary: string
  root: string
  digest: string
  row: Attachment
}

interface PurgeProof {
  key: string
  value: string
}

interface PurgeMoveEvidence {
  partial?: string
  backup?: string
}

interface PurgeEditReceipt extends PurgeMoveEvidence {
  stream?: boolean
  path: string
  size: number
  digest: string
  copy?: string
  inode?: string
}

interface PendingPurgeEdit extends PurgeMoveEvidence {
  isolation?: string
  receipt?: string
  copy?: string
  inode?: string
  busy?: boolean
  retry?: number
  path: string
  bytes: Uint8Array
  digest: string
}

interface PurgePlan {
  row: Attachment
  proofs: PurgeProof[]
}

interface RecoveryTarget {
  source: string
  path: string
  directory: string
}

function pdfNames(text: string): string {
  // Decode name escapes only inside names. Escaped delimiters remain
  // part of the name and must not turn into dictionary punctuation.
  return text.replace(/\/[^ \t\r\n()[\]<>/%]+/g, (name: string): string =>
    name.replace(/#[0-9a-fA-F]{2}/g, (pair: string): string => {
      const value: string = String.fromCharCode(parseInt(pair.substring(1), 16))
      return /[a-zA-Z0-9]/.test(value) ? value : pair
    }))
}

function pdfReferences(text: string): string[] | null {
  const refs: string[] = []
  const items: string[] = text.trim() ? text.trim().split(/ +/) : []
  if (items.length % 3 !== 0) return null
  for (let i: number = 0; i < items.length; i += 3) {
    if (!/^\+?\d+$/.test(items[i]) || !/^\+?\d+$/.test(items[i + 1]) || items[i + 2] !== 'R') return null
    refs.push(Number(items[i]) + ':' + Number(items[i + 1]))
  }
  return refs
}

function pdfValueTokens(): RegExp {
  return /<<|>>|<[^>]*>|\[|\]|\(\)|\/[^ \t\r\n()[\]<>/%]*|\+?\d+ +\+?\d+ +R\b|[^ \t\r\n()[\]<>/%]+/g
}

// A filter is a name or one flat array of names. Dereference members
// individually so nulls and nested arrays cannot disappear during comparison.
function pdfContentFilters(value: string, resolve?: (token: string) => string): string {
  if (!value || value === 'null') return ''
  const name: RegExp = /^\/[^ \t\r\n()[\]<>/%]+$/
  let names: string = value
  if (value.startsWith('[') && value.endsWith(']')) {
    const tokens: RegExp = pdfValueTokens()
    tokens.lastIndex = 1
    names = ''
    while (tokens.lastIndex < value.length) {
      const previous: number = tokens.lastIndex
      const match: RegExpExecArray | null = tokens.exec(value)
      if (!match || value.slice(previous, match.index).trim()) return '?'
      if (match[0] === ']' && tokens.lastIndex === value.length) break
      const member: string = resolve ? resolve(match[0]) : match[0]
      if (!name.test(member)) return '?'
      names += member
    }
  } else if (!name.test(value)) return '?'
  return names.replace(/\/Fl(?=\/|$)/g, '/FlateDecode').replace(/\/LZW(?=\/|$)/g, '/LZWDecode')
    .replace(/\/AHx(?=\/|$)/g, '/ASCIIHexDecode').replace(/\/A85(?=\/|$)/g, '/ASCII85Decode')
    .replace(/\/RL(?=\/|$)/g, '/RunLengthDecode')
}

// Keep each filter's parameters together. A nested dictionary can
// contain its own /Predictor without affecting the enclosing filter.
function pdfDecodeArray(options: string): string[] {
  const tokens: RegExp = pdfValueTokens()
  const result: string[] = []
  const closing: string[] = []
  let start: number = 1
  tokens.lastIndex = 1
  while (tokens.lastIndex < options.length) {
    const previous: number = tokens.lastIndex
    const match: RegExpExecArray | null = tokens.exec(options)
    if (!match || options.slice(previous, match.index).trim()) break
    const token: string = match[0]
    if (!closing.length) {
      if (token === ']' && tokens.lastIndex === options.length) return result
      if (token !== '<<' && token !== 'null' && !/^\+?\d+ +\+?\d+ +R$/.test(token)) break
      start = match.index
    }
    if (token === '<<') closing.push('>>')
    else if (token === '[') closing.push(']')
    else if ((token === '>>' || token === ']') && closing.pop() !== token) break
    if (!closing.length) result.push(options.substring(start, tokens.lastIndex))
  }
  throw new Error('Invalid PDF decode parameter array')
}

// Consume one complete value per key, including arrays and indirect
// references. Names inside values never define the enclosing object.
function pdfDictionary(dict: string): Map<string, string> {
  const fields: Map<string, string> = new Map<string, string>()
  const start: number = dict.indexOf('<<')
  if (start < 0) return fields
  const tokens: RegExp = pdfValueTokens()
  tokens.lastIndex = start + 2
  let key: string = ''
  let value: number = 0
  let depth: number = 0
  let match: RegExpExecArray | null = tokens.exec(dict)
  while (match) {
    const token: string = match[0]
    if (!key) {
      if (token === '>>') break
      if (token.startsWith('/')) key = token
    } else {
      if (!depth) value = match.index
      if (token === '<<' || token === '[') depth++
      else if (token === '>>' || token === ']') depth--
      if (depth < 0) break
      if (!depth) {
        fields.set(key, dict.substring(value, tokens.lastIndex))
        key = ''
      }
    }
    match = tokens.exec(dict)
  }
  return fields
}

function directPdfKeys(dict: string): string {
  const fields: Map<string, string> = pdfDictionary(dict)
  const result: string[] = []
  for (const key of fields.keys()) {
    if (/^\/(?:Type|Subtype|Size|Length|N|First|Root|Prev|XRefStm|W|Index|Filter)$/.test(key)) {
      result.push(key, fields.get(key) ?? '')
    }
  }
  return result.join(' ') + ' >>'
}

function pdfIndirectReferences(text: string): string[] {
  const refs: string[] = []
  const pattern: RegExp = /(?:^|[ \[>])\+?(\d+) +\+?(\d+) +R\b/g
  let match: RegExpExecArray | null = pattern.exec(text)
  while (match) {
    refs.push(Number(match[1]) + ':' + Number(match[2]))
    match = pattern.exec(text)
  }
  return refs
}

class PdfPageNode {
  leaf: boolean = false
  count: number = -1
  references: string[] = []
  indirect: string = ''
  countRef: string = ''
  resources: string[] = []
}

// Resolve each revision against its own active index. A later redefinition
// of the same object must not change the meaning of an older trailer.
class PdfObjectIndex {
  positions: Map<number, string> = new Map<number, string>()
  catalogs: Map<number, string> = new Map<number, string>()
  pages: Map<number, PdfPageNode> = new Map<number, PdfPageNode>()
  containers: Map<number, number[]> = new Map<number, number[]>()
  streams: Set<number> = new Set<number>()
  structuralStreams: Set<number> = new Set<number>()
  invalidContents: Set<number> = new Set<number>()
  streamLengths: Map<number, PdfStreamLength> = new Map<number, PdfStreamLength>()
  private filterValues: Map<number, string> = new Map<number, string>()
  private parameterValues: Map<number, string> = new Map<number, string>()
  private parameterBindings: Map<number, string[]> = new Map<number, string[]>()
  private filterBindings: Map<number, string> = new Map<number, string>()
  private resolvedFilters: Map<number, string> = new Map<number, string>()
  private deferred: PdfIndexPayload[] = []
  private deferredBytes: number = 0
  private dependencies: Map<number, string[]> = new Map<number, string[]>()
  private arrays: Map<number, string[]> = new Map<number, string[]>()
  private integers: Map<number, number> = new Map<number, number>()
  private indirectTypes: Map<number, Map<string, string>> = new Map<number, Map<string, string>>()
  private nextMember: number = -1
  header: number = 0
  private active: Map<number, number> = new Map<number, number>()
  private slots: Map<number, number> = new Map<number, number>()
  private root: string = ''
  private highest: number = 0

  record(position: number, dict: string): void {
    dict = dict.trim().replace(/^\d+ +\d+ +obj\b */, '').replace(/ *endobj$/, '').trim()
    if (dict.includes(' R')) {
      const dependencies: string[] = pdfIndirectReferences(dict)
      if (dependencies.length) this.dependencies.set(position, dependencies)
    }
    if (this.streams.has(position)) return
    if (dict.startsWith('<<')) {
      // The presence of /Type does not disqualify a decode dictionary.
      this.parameterValues.set(position, /\/(?:Predictor|EarlyChange)\b/.test(dict) ? dict : '<<>>')
    } else if (dict.startsWith('[') && (dict.includes('<<') || dict.includes('null'))) {
      this.parameterValues.set(position, dict)
    }
    if (dict.startsWith('/') || (dict.startsWith('[') && dict.includes('/')) || dict === 'null') {
      this.filterValues.set(position, dict)
    }
    if (dict.startsWith('[') && dict.endsWith(']')) {
      const refs: string[] | null = pdfReferences(dict.slice(1, -1))
      if (refs) {
        this.arrays.set(position, refs)
        if (refs.length <= 8) this.filterValues.set(position, dict)
      }
      return
    }
    if (/^(?:\+?\d+|-0+)$/.test(dict)) this.integers.set(position, Number(dict))
    if (!dict.startsWith('<<') || !/\/Type\b/.test(dict)) return
    const fields: Map<string, string> = pdfDictionary(dict)
    const type: string = fields.get('/Type') ?? ''
    if (/^\+?\d+ +\+?\d+ +R$/.test(type)) {
      // The referenced name may follow this object, or be compressed.
      // Resolve against the active index of each revision.
      this.indirectTypes.set(position, fields)
      return
    }
    this.recordPage(position, type, fields)
  }

  private recordPage(position: number, type: string, fields: Map<string, string>): void {
    if (type === '/Catalog') {
      const ref: RegExpMatchArray | null = fields.get('/Pages')?.match(/^\+?(\d+) +\+?(\d+) +R$/) ?? null
      if (ref) this.catalogs.set(position, Number(ref[1]) + ':' + Number(ref[2]))
    } else if (type === '/Pages' || type === '/Page') {
      const node: PdfPageNode = new PdfPageNode()
      // A revision can release unused objects, but not resources still
      // referenced by the page (for example its font or image streams).
      node.resources = pdfIndirectReferences(fields.get('/Resources') ?? '')
      node.leaf = type === '/Page'
      const value: string = fields.get(node.leaf ? '/Contents' : '/Kids') ?? ''
      const refs: RegExpMatchArray | null = value.match(/^(?:\[([^\]]*)\]|\+?(\d+) +\+?(\d+) +R)$/)
      if (refs && refs[1] !== undefined) {
        const entries: string[] | null = pdfReferences(refs[1])
        if (!entries) return
        node.references = entries
      } else if (refs) node.indirect = Number(refs[2]) + ':' + Number(refs[3])
      else if (!node.leaf || (value && value !== 'null')) return
      if (!node.leaf) {
        const count: RegExpMatchArray | null = fields.get('/Count')?.match(/^\+?(\d+)(?: +\+?(\d+) +R)?$/) ?? null
        if (!count) return
        if (count[2] !== undefined) node.countRef = Number(count[1]) + ':' + Number(count[2])
        else node.count = Number(count[1])
      }
      this.pages.set(position, node)
    }
  }

  recordMember(id: number, text: string): number {
    if (this.positions.size >= 524288) return 0
    const position: number = this.nextMember--
    this.positions.set(position, id + ':0')
    this.record(position, text)
    return position
  }

  inUse(id: number): boolean {
    return this.active.has(id)
  }

  resetEntries(): void {
    this.active.clear()
    this.slots.clear()
    this.highest = 0
    this.root = ''
  }

  update(id: number, type: number, value: number, extra: number, limit: number): boolean {
    if (type === 0) {
      this.active.delete(id)
      this.slots.delete(id)
      return true
    }
    if (!id || !Number.isSafeInteger(id) || !Number.isSafeInteger(value) || !value ||
      !Number.isSafeInteger(extra) || this.active.size >= 524288 && !this.active.has(id)) return false
    this.highest = Math.max(this.highest, id)
    if (type === 2) {
      this.active.set(id, -value)
      this.slots.set(id, extra)
      return true
    }
    if (type !== 1) return false
    const key: string = id + ':' + extra
    const offset: number = this.positions.get(value) === key ? value : value + this.header
    if (offset > limit || this.positions.get(offset) !== key) return false
    this.active.set(id, offset)
    this.slots.delete(id)
    return true
  }

  private resolve(ref: string): number {
    const id: number = Number(ref.split(':')[0])
    const offset: number = this.active.get(id) ?? 0
    if (offset >= 0) return this.positions.get(offset) === ref ? offset : 0
    const container: number = this.active.get(-offset) ?? 0
    const members: number[] | undefined = this.containers.get(container)
    if (!members) return 0
    const member: number = members[this.slots.get(id) ?? -1] ?? 0
    return this.positions.get(member) === ref ? member : 0
  }

  private pageCount(node: PdfPageNode): number {
    if (node.leaf) return 1
    if (!node.countRef) return node.count
    return this.integers.get(this.resolve(node.countRef)) ?? -1
  }

  // Indirect lengths and filter names may follow the stream. Retain
  // only these exceptional payloads until the revision index is active.
  defer(payload: PdfIndexPayload): boolean {
    this.deferredBytes += payload.data.length
    if (this.deferredBytes > 64 * 1024 * 1024) return false
    this.deferred.push(payload)
    return true
  }

  private filterName(value: string): string {
    return pdfContentFilters(this.parameters(value), (token: string): string => this.parameters(token))
  }

  private parameters(value: string): string {
    const ref: RegExpMatchArray | null = value.match(/^\+?(\d+) +\+?(\d+) +R$/)
    if (!ref) return value
    const position: number = this.resolve(Number(ref[1]) + ':' + Number(ref[2]))
    return this.integers.has(position) ? String(this.integers.get(position)) :
      (this.parameterValues.get(position) ?? this.filterValues.get(position) ?? '?')
  }

  // Decode and re-check exactly the same effective options. References
  // can point to the entire array, one dictionary or an individual value.
  decodeOptions(raw: string, filter: string, content: number, arrayFilter: boolean): Map<string, string>[] {
    const options: string = this.parameters(raw)
    // The bundled reader pairs an array of filters with an array of options
    // and a single name with a dictionary. It ignores a mismatched container.
    const arrayOptions: boolean = options.startsWith('[')
    if (options === '?') throw new Error('Unresolved PDF decode parameters')
    const params: string[] = arrayFilter !== arrayOptions ? [] :
      (arrayOptions ? pdfDecodeArray(options) : [options])
    const filters: string[] = filter.substring(1).split('/')
    const result: Map<string, string>[] = []
    const signature: number[] = []
    for (let i: number = 0; i < filters.length; i++) {
      const option: string = this.parameters(params[i] ?? '')
      if (option && option !== 'null' && !option.startsWith('<<')) throw new Error('Invalid PDF decode parameters')
      const fields: Map<string, string> = pdfDictionary(option)
      const value = (key: string, fallback: number): number => {
        const text: string = this.parameters(fields.get(key) ?? 'null')
        const n: number = text === 'null' ? fallback : Number(text)
        if (!Number.isSafeInteger(n)) throw new Error('Invalid PDF decode option')
        if (text === 'null') fields.delete(key)
        else fields.set(key, String(n))
        signature.push(n)
        return n
      }
      if (filters[i] === 'LZWDecode') value('/EarlyChange', 1)
      if ((filters[i] === 'FlateDecode' || filters[i] === 'LZWDecode') && value('/Predictor', 1) !== 1) {
        value('/Colors', 1)
        value('/Columns', 1)
        value('/BitsPerComponent', 8)
      }
      result.push(fields)
    }
    // A reference to the filter can also change which parameters are
    // effective, even when the options themselves are written inline.
    if (content >= 0 && (raw.includes(' R') || (raw.length > 0 && this.filterBindings.has(content)))) {
      const key: string = signature.join(',')
      const previous: string[] | undefined = this.parameterBindings.get(content)
      if (previous && previous[2] !== key) throw new Error('PDF decode parameters changed')
      if (!previous) this.parameterBindings.set(content, [raw, filter, key, arrayFilter ? 'array' : 'name'])
    }
    return result
  }

  private validLength(position: number): boolean {
    const length: PdfStreamLength | undefined = this.streamLengths.get(position)
    if (!length) return true
    const declared: number = length.ref ? (this.integers.get(this.resolve(length.ref)) ?? -1) : length.direct
    return declared >= 0 && declared <= length.bytes && length.bytes - declared <= length.separator
  }

  private validContent(position: number): boolean {
    // An incremental revision must not silently change a previously
    // verified stream by replacing only its parameter dictionary.
    const filter: string | undefined = this.filterBindings.get(position)
    if (filter && this.filterName(filter) !== this.resolvedFilters.get(position)) return false
    const parameters: string[] | undefined = this.parameterBindings.get(position)
    if (parameters) {
      try {
        const arrayFilter: boolean = filter ? this.parameters(filter).startsWith('[') : parameters[3] === 'array'
        this.decodeOptions(parameters[0], parameters[1], position, arrayFilter)
      } catch (_invalid) {
        return false
      }
    }
    return this.streams.has(position) && !this.structuralStreams.has(position) &&
      !this.invalidContents.has(position) && this.validLength(position)
  }

  async validRoot(root: string, size: number): Promise<boolean> {
    // Decode object streams before resolving compressed filter names.
    for (const payload of this.deferred) {
      if (payload.container >= 0 && !await this.resolvePayload(payload)) return false
    }
    for (const payload of this.deferred) {
      if (payload.content >= 0 && !await this.resolvePayload(payload)) this.invalidContents.add(payload.content)
    }
    this.deferred = []
    this.deferredBytes = 0
    return this.validPageTree(root, size)
  }

  validPageTree(root: string, size: number): boolean {
    if (root) this.root = root
    if (this.highest >= size || !this.root) return false
    for (const position of this.indirectTypes.keys()) {
      const fields: Map<string, string> | undefined = this.indirectTypes.get(position)
      if (!fields) continue
      this.pages.delete(position)
      this.catalogs.delete(position)
      this.recordPage(position, this.parameters(fields.get('/Type') ?? ''), fields)
    }
    for (const id of this.slots.keys()) {
      const container: number = -(this.active.get(id) ?? 0)
      if (!this.resolve(id + ':0') || !this.validLength(this.active.get(container) ?? 0)) return false
    }
    const position: number = this.resolve(this.root)
    const pages: number = this.resolve(this.catalogs.get(position) ?? '')
    if (!pages || this.pages.get(pages)?.leaf) return false
    const pending: number[] = [pages]
    const visited: Set<number> = new Set<number>()
    const resources: Set<number> = new Set<number>()
    while (pending.length) {
      const current: number = pending.pop() ?? 0
      const node: PdfPageNode | undefined = this.pages.get(current)
      if (!node || visited.has(current)) return false
      visited.add(current)
      const queue: string[] = node.resources.slice()
      while (queue.length) {
        const resource: number = this.resolve(queue.pop() ?? '')
        if (!resource) return false
        if (resources.has(resource)) continue
        resources.add(resource)
        const nested: string[] | undefined = this.dependencies.get(resource)
        if (nested) for (const ref of nested) queue.push(ref)
      }
      let references: string[] = node.references
      if (node.indirect) {
        const indirect: number = this.resolve(node.indirect)
        if (node.leaf && this.validContent(indirect)) continue
        const array: string[] | undefined = this.arrays.get(indirect)
        if (!array) return false
        references = array
      }
      if (!node.leaf && !references.length) return false
      let total: number = 0
      for (let i: number = 0; i < references.length; i++) {
        const target: number = this.resolve(references[i])
        if (!target) return false
        if (node.leaf) {
          if (!this.validContent(target)) return false
          continue
        }
        const child: PdfPageNode | undefined = this.pages.get(target)
        if (!child) return false
        total += this.pageCount(child)
        pending.push(target)
      }
      if (!node.leaf && this.pageCount(node) !== total) return false
    }
    return true
  }

  private async resolvePayload(payload: PdfIndexPayload): Promise<boolean> {
    const length: PdfStreamLength | null = payload.indirect
    if (length) {
      const declared: number = this.integers.get(this.resolve(length.ref)) ?? -1
      // Only bytes OUTSIDE the declared stream can be an EOL marker.
      // In particular a compressed payload may itself end in CR.
      const extra: number = payload.used - declared
      if (declared < 0 || declared > 16 * 1024 * 1024 || extra < 0 || extra > 2 ||
        (extra === 1 && payload.data[declared] !== 10 && payload.data[declared] !== 13) ||
        (extra === 2 && (payload.data[declared] !== 13 || payload.data[declared + 1] !== 10))) return false
      length.bytes = declared
      payload.used = declared
      payload.data = payload.data.slice(0, declared)
    }
    if (payload.filterRef) {
      this.filterBindings.set(payload.content, payload.filterRef)
      payload.arrayFilter = this.parameters(payload.filterRef).startsWith('[')
      payload.filter = this.filterName(payload.filterRef)
      this.resolvedFilters.set(payload.content, payload.filter)
    }
    return payload.valid(this, true)
  }
}

// XRef payloads are captured from the same blocks as the digest. Never
// allocate based on an unchecked /Size or expand beyond the expected rows.
class PdfStreamLength {
  ref: string = ''
  direct: number = -1
  bytes: number = -1
  separator: number = 0
}

class PdfIndexPayload {
  filterRef: string = ''
  arrayFilter: boolean = false
  parameters: string = ''
  storedUntil: number = 0
  // A stored block after compressed blocks need not start on a byte
  // boundary. Its LEN/NLEN pair, however, always does. A pair alone is
  // not proof: random compressed bytes can have the same pattern.
  possibleStoredDelimiter(end: number): boolean {
    if (!(this.filter.startsWith('/FlateDecode') || this.filterRef) || end < 7 ||
      (this.data[0] & 15) !== 8 || ((this.data[0] << 8) + this.data[1]) % 31 !== 0) return false
    const first: number = Math.max(3, end - 65535 - 4)
    for (let i: number = end - 4; i >= first; i--) {
      if ((this.data[i] ^ this.data[i + 2]) !== 255 || (this.data[i + 1] ^ this.data[i + 3]) !== 255) continue
      if (i + 4 + this.data[i] + (this.data[i + 1] << 8) > end) return true
    }
    return false
  }

  earlyChange: number = 1
  content: number = -1
  indirect: PdfStreamLength | null = null
  standalone: boolean = false
  detached: boolean = false
  container: number = -1
  first: number = 0
  members: number = 0
  ranges: number[] = []
  offsetWidth: number = 0
  predictor: number = 1
  limit: number = 0
  table: number[] = []
  root: string = ''
  size: number = 0
  checkRoot: boolean = false
  data: Uint8Array
  used: number = 0
  expected: number
  indexBytes: number = 0
  filter: string
  columns: number
  stride: number
  typeWidth: number

  constructor(length: number = 0, expected: number = 0, filter: string = '', columns: number = 0,
    stride: number = 0, typeWidth: number = 0) {
    this.data = new Uint8Array(length)
    this.expected = expected
    this.filter = filter
    this.columns = columns
    this.stride = stride
    this.typeWidth = typeWidth
  }

  // Measure first. Allocate output only if another filter needs the bytes.
  private runLength(bytes: Uint8Array, output?: Uint8Array): number {
    let total: number = 0
    for (let cursor: number = 0; cursor < bytes.length;) {
      const code: number = bytes[cursor++]
      if (code === 128) return total
      const count: number = code < 128 ? code + 1 : 257 - code
      const encoded: number = code < 128 ? count : 1
      if (total + count > 32 * 1024 * 1024 || cursor + encoded > bytes.length) return -1
      if (output) {
        if (code < 128) output.set(bytes.subarray(cursor, cursor + count), total)
        else output.fill(bytes[cursor], total, total + count)
      }
      total += count
      cursor += encoded
    }
    return -1
  }

  private lzw(bytes: Uint8Array, output?: Uint8Array): number {
    const lengths: Uint16Array = new Uint16Array(4096)
    const starts: Uint32Array = new Uint32Array(4096)
    let width: number = 9
    let next: number = 258
    let previous: number = 0
    let total: number = 0
    let pending: number = 0
    let bits: number = 0
    let cursor: number = 0
    while (true) {
      while (bits < width) {
        if (cursor >= bytes.length) return -1
        pending = (pending << 8) | bytes[cursor++]
        bits += 8
      }
      bits -= width
      const code: number = (pending >>> bits) & ((1 << width) - 1)
      if (code === 257) return total
      if (code === 256) {
        width = 9
        next = 258
        previous = 0
        continue
      }
      if (code > next || (code === next && !previous)) return -1
      const size: number = code < 256 ? 1 : (code === next ? previous + 1 : lengths[code])
      if (total + size > 32 * 1024 * 1024) return -1
      if (output) {
        if (code < 256) output[total] = code
        else {
          const start: number = code === next ? total - previous : starts[code]
          for (let i: number = 0; i < size; i++) output[total + i] = output[start + i]
        }
      }
      if (previous && next < lengths.length) {
        starts[next] = total - previous
        lengths[next++] = previous + 1
        if (width < 12 && next + this.earlyChange === (1 << width)) width++
      }
      total += size
      previous = size
    }
  }

  private decodeHex(bytes: Uint8Array): Uint8Array {
    const output: Uint8Array = new Uint8Array(Math.ceil(bytes.length / 2))
    let digits: number = 0
    for (let i: number = 0; i < bytes.length; i++) {
      const c: number = bytes[i]
      if (c === 62) return output.slice(0, Math.ceil(digits / 2))
      if (c === 0 || c === 9 || c === 10 || c === 12 || c === 13 || c === 32) continue
      const nibble: number = c >= 48 && c <= 57 ? c - 48 :
        (c | 32) >= 97 && (c | 32) <= 102 ? (c | 32) - 87 : -1
      if (nibble < 0) break
      output[digits >> 1] |= digits % 2 ? nibble : nibble << 4
      digits++
    }
    return new Uint8Array(0)
  }

  private decode85(bytes: Uint8Array): Uint8Array {
    const out: Uint8Array = new Uint8Array(Math.min(bytes.length * 4, 32 * 1024 * 1024))
    let written: number = 0
    let value: number = 0
    let digits: number = 0
    for (let i: number = 0; i < bytes.length; i++) {
      const c: number = bytes[i]
      if (c === 0 || c === 9 || c === 10 || c === 12 || c === 13 || c === 32) continue
      if (c === 122 && !digits) {
        written += 4
        if (written > out.length) break
        continue
      }
      const end: boolean = c === 126 && bytes[i + 1] === 62
      if (end) {
        if (digits === 1) break
        for (let j: number = digits; j > 0 && j < 5; j++) value = value * 85 + 84
      } else {
        if (c < 33 || c > 117) break
        value = value * 85 + c - 33
        if (++digits < 5) continue
      }
      if (value > 0xffffffff || written + digits - 1 > out.length) break
      for (let j: number = 0; j < digits - 1; j++) out[written++] = value >>> (24 - 8 * j)
      if (end) return out.slice(0, written)
      digits = 0
      value = 0
    }
    return new Uint8Array(0)
  }

  // XRef predictors operate on byte rows. Compact PNG filter bytes in place.
  private undoPredictor(bytes: Uint8Array, pixel: number = 1): boolean {
    if (this.predictor === 1) return true
    let dest: number = 0
    let src: number = 0
    while (src < bytes.length) {
      const filter: number = this.predictor === 2 ? 1 : bytes[src++]
      if (filter > 4) return false
      for (let x: number = 0; x < this.columns; x++) {
        const left: number = x >= pixel ? bytes[dest - pixel] : 0
        const up: number = dest >= this.columns ? bytes[dest - this.columns] : 0
        const corner: number = x >= pixel && dest >= this.columns ? bytes[dest - this.columns - pixel] : 0
        let add: number = 0
        if (filter === 1) add = left
        if (filter === 2) add = up
        if (filter === 3) add = (left + up) >> 1
        if (filter === 4) {
          const a: number = Math.abs(up - corner)
          const b: number = Math.abs(left - corner)
          const c: number = Math.abs(left + up - 2 * corner)
          add = a <= b && a <= c ? left : (b <= c ? up : corner)
        }
        bytes[dest++] = bytes[src++] + add
      }
    }
    return true
  }

  private numberAt(bytes: Uint8Array, from: number, end: number): number {
    let value: number = 0
    for (let i: number = from; i < end; i++) value = value * 256 + bytes[i]
    return value
  }

  private memberText(bytes: Uint8Array, start: number, end: number): string {
    let text: string = ''
    let depth: number = 0
    let comment: boolean = false
    for (let i: number = start; i < end; i++) {
      const c: number = bytes[i]
      if (comment) {
        if (c !== 10 && c !== 13) continue
        comment = false
      }
      if (depth) {
        if (c === 92) i++
        else if (c === 40) depth++
        else if (c === 41) depth--
      } else if (c === 40) {
        text += '()'
        depth++
      } else if (c === 37) comment = true
      else text += c <= 32 ? ' ' : String.fromCharCode(c)
    }
    return depth ? '' : pdfNames(text.trim())
  }

  private readMembers(index: PdfObjectIndex, bytes: Uint8Array): boolean {
    if (this.first <= 0 || this.first >= bytes.length || this.members > 524288 ||
      this.first < this.members * 4 - 1 || this.first > 8 * 1024 * 1024) return false
    const header: string[] = this.memberText(bytes, 0, this.first).split(/ +/)
    if (header.length !== this.members * 2 || !header.every((token: string): boolean => /^\+?\d+$/.test(token))) return false
    const positions: number[] = []
    for (let i: number = 0; i < header.length; i += 2) {
      const id: number = Number(header[i])
      const start: number = this.first + Number(header[i + 1])
      const end: number = i + 3 < header.length ? this.first + Number(header[i + 3]) : bytes.length
      if (!Number.isSafeInteger(id) || !id || (!i && start !== this.first) || end <= start ||
        end > bytes.length || end - start > 4 * 1024 * 1024) return false
      const text: string = this.memberText(bytes, start, end)
      if (!text) return false
      const position: number = index.recordMember(id, text)
      if (!position) return false
      positions.push(position)
    }
    index.containers.set(this.container, positions)
    return true
  }

  private async inflate(bytes: Uint8Array): Promise<Uint8Array> {
    // Object streams have no declared decoded length. Grow only up to
    // the same hard cap as other index data.
    const cap: number = 32 * 1024 * 1024
    const source: Uint8Array = bytes.byteLength === bytes.buffer.byteLength ? bytes : bytes.slice()
    let length: number = this.expected || Math.min(cap, Math.max(65536, bytes.length * 4))
    while (length > 0) {
      const zip: zlib.Zip = await zlib.createZip()
      try {
        const out: ArrayBuffer = new ArrayBuffer(length)
        const result: zlib.ZipOutputInfo = await zip.uncompress(out, source.buffer)
        if (result.status === zlib.ReturnStatus.OK) return new Uint8Array(out, 0, result.destLen)
      } catch (_short) {
        // Some providers throw on insufficient output space.
      }
      if (this.expected || length === cap) break
      length = Math.min(cap, length * 4)
    }
    throw new Error('Invalid compressed PDF stream or output limit exceeded')
  }

  private pagePredictor(bytes: Uint8Array, fields: Map<string, string>, last: boolean): Uint8Array {
    this.predictor = Number(fields.get('/Predictor') ?? '1')
    if (this.predictor === 1) return bytes
    const colors: number = Number(fields.get('/Colors') ?? '1')
    const columns: number = Number(fields.get('/Columns') ?? '1')
    const bits: number = Number(fields.get('/BitsPerComponent') ?? '8')
    if (!Number.isInteger(this.predictor) ||
      (this.predictor !== 2 && (this.predictor < 10 || this.predictor > 15)) ||
      !Number.isSafeInteger(colors) || colors <= 0 || !Number.isSafeInteger(columns) || columns <= 0 ||
      ![1, 2, 4, 8, 16].includes(bits)) throw new Error('Invalid PDF predictor')
    this.columns = Math.ceil(columns * colors * bits / 8)
    const row: number = this.columns + (this.predictor === 2 ? 0 : 1)
    if (!Number.isSafeInteger(row) || bytes.length % row !== 0) throw new Error('Incomplete PDF predictor row')
    if (this.predictor === 2 && bits !== 8) {
      // TIFF differences are per sample, including sub-byte and 16-bit
      // components. Ignore the padding at the end of each scanline.
      if (last) return bytes
      const mask: number = (1 << bits) - 1
      for (let start: number = 0; start < bytes.length; start += row) {
        for (let sample: number = colors; sample < columns * colors; sample++) {
          const current: number = start + Math.floor(sample * bits / 8)
          const prior: number = start + Math.floor((sample - colors) * bits / 8)
          if (bits === 16) {
            const sum: number = ((bytes[current] + bytes[prior]) << 8) + bytes[current + 1] + bytes[prior + 1]
            bytes[current] = sum >>> 8
            bytes[current + 1] = sum
          } else {
            const shift: number = 8 - bits - (sample * bits % 8)
            const left: number = 8 - bits - ((sample - colors) * bits % 8)
            const sum: number = ((bytes[current] >> shift) + (bytes[prior] >> left)) & mask
            bytes[current] = (bytes[current] & ~(mask << shift)) | (sum << shift)
          }
        }
      }
      return bytes
    }
    if (!this.undoPredictor(bytes, Math.ceil(colors * bits / 8))) throw new Error('Invalid PDF predictor row')
    return this.predictor === 2 ? bytes : bytes.slice(0, bytes.length - bytes.length / row)
  }

  private async decodeFilters(index: PdfObjectIndex): Promise<Uint8Array> {
    let bytes: Uint8Array = this.data
    if (!this.filter) return bytes
    if (!/^(?:\/[A-Za-z0-9]+){1,16}$/.test(this.filter)) throw new Error('Invalid PDF filters')
    const filters: string[] = this.filter.substring(1).split('/')
    const options: Map<string, string>[] = index.decodeOptions(this.parameters, this.filter, this.content, this.arrayFilter)
    for (let i: number = 0; i < filters.length; i++) {
      const filter: string = filters[i]
      const last: boolean = i === filters.length - 1
      const fields: Map<string, string> = options[i]
      if (filter === 'ASCIIHexDecode' || filter === 'ASCII85Decode') {
        bytes = filter === 'ASCIIHexDecode' ? this.decodeHex(bytes) : this.decode85(bytes)
        if (!bytes.length) throw new Error('Invalid ASCII stream')
      } else if (filter === 'FlateDecode') {
        if (bytes.length < 6 || (bytes[0] & 15) !== 8 || ((bytes[0] << 8) + bytes[1]) % 31 !== 0) {
          throw new Error('Invalid PDF Flate header')
        }
        bytes = await this.inflate(bytes)
      } else if (filter === 'RunLengthDecode' || filter === 'LZWDecode') {
        this.earlyChange = filter === 'LZWDecode' ? Number(fields.get('/EarlyChange') ?? '1') : 1
        if (this.earlyChange !== 0 && this.earlyChange !== 1) throw new Error('Invalid PDF EarlyChange')
        const lzw: boolean = filter === 'LZWDecode'
        const length: number = lzw ? this.lzw(bytes) : this.runLength(bytes)
        if (length < 0) throw new Error('Invalid PDF stream')
        if (last && (!lzw || !fields.has('/Predictor'))) return bytes
        const output: Uint8Array = new Uint8Array(length)
        if (lzw) this.lzw(bytes, output)
        else this.runLength(bytes, output)
        bytes = output
      } else throw new Error('Unsupported PDF filter')
      if (filter === 'FlateDecode' || filter === 'LZWDecode') {
        bytes = this.pagePredictor(bytes, fields, last && this.content >= 0)
      }
    }
    return bytes
  }

  applyTable(index: PdfObjectIndex): boolean {
    let changed: boolean = false
    for (let i: number = 0; i < this.table.length; i += 4) {
      if (!this.table[i + 1] && this.table[i + 2] >= this.size) return false
      if (this.table[i + 1] || index.inUse(this.table[i])) changed = true
      if (!index.update(this.table[i], this.table[i + 1], this.table[i + 2], this.table[i + 3], this.limit)) return false
    }
    return changed
  }

  async valid(index: PdfObjectIndex, resolved: boolean = false): Promise<boolean> {
    try {
      if (this.checkRoot) return await index.validRoot(this.root, this.size)
      if (!resolved && (this.indirect || this.filterRef ||
        (!this.indexBytes && /\d+ +\+?\d+ +R\b/.test(this.parameters)))) {
        return index.defer(this)
      }
      if (this.standalone) index.resetEntries()
      if (this.table.length) return this.applyTable(index)
      const bytes: Uint8Array = await this.decodeFilters(index)
      if (this.content >= 0) return true
      if (this.container >= 0) return this.readMembers(index, bytes)
      if (bytes.length !== this.indexBytes) return false
      let cursor: number = 0
      let inUse: boolean = false
      for (let i: number = 0; i < this.ranges.length; i += 2) {
        for (let j: number = 0; j < this.ranges[i + 1]; j++) {
          const second: number = cursor + this.typeWidth
          const third: number = second + this.offsetWidth
          const type: number = this.typeWidth ? this.numberAt(bytes, cursor, second) : 1
          const value: number = this.numberAt(bytes, second, third)
          const extra: number = this.numberAt(bytes, third, cursor + this.stride)
          if ((type === 0 || type === 2) && value >= this.size) return false
          const id: number = this.ranges[i] + j
          if (this.detached) {
            // Still decode all rows of an obsolete stream. Their offsets
            // belong to the old file and cannot select any active object.
            if (type > 2 || (type && (!id || !value || !Number.isSafeInteger(value) ||
              !Number.isSafeInteger(extra)))) return false
          } else if (!index.update(id, type, value, extra, this.limit)) return false
          if (type) inUse = true
          cursor += this.stride
        }
      }
      return inUse
    } catch (_invalid) {
      if (this.content >= 0) {
        index.invalidContents.add(this.content)
        return true
      }
      return false
    }
  }
}

// Read the trailer in the hash pass. Keep only a bounded prefix of each
// line, even in a binary stream or a very long trailing comment.
class PdfRevisionScanner {
  private probeBuffer: ArrayBuffer | null = null

  // An embedded delimiter is normally a truncated stream. Only an
  // explicit output-space error warrants growth. Reuse the same buffer
  // and pass sourceLen so repeated probes never copy the input prefix.
  private async completeDeflate(capture: PdfIndexPayload, end: number): Promise<boolean> {
    const limit: number = Math.min(32 * 1024 * 1024, Math.max(65536, end * 1032))
    if (!this.probeBuffer) this.probeBuffer = new ArrayBuffer(65536)
    while (true) {
      try {
        const zip: zlib.Zip = await zlib.createZip()
        const result: zlib.ZipOutputInfo = await zip.uncompress(this.probeBuffer, capture.data.buffer, end)
        if (result.status !== zlib.ReturnStatus.BUF_ERROR) return result.status === zlib.ReturnStatus.OK
      } catch (error) {
        if ((error as BusinessError).code !== 17800007) return false
      }
      if (this.probeBuffer.byteLength >= limit) return false
      this.probeBuffer = new ArrayBuffer(Math.min(limit, this.probeBuffer.byteLength * 4))
    }
  }
  ends: number[] = []
  // A tail-only probe may start after the xref. Only the complete hash
  // pass is allowed to confirm a new revision.
  tailOnly: boolean = false
  // Only the separate, uncached scan of a newly copied legacy attachment
  // may follow a linearized first-page table from an incremental trailer.
  legacyCopyOnly: boolean = false
  private followedFirstPage: boolean = false
  trailingData: boolean = false
  private line: string = ''
  private start: number = 0
  private skip: boolean = false
  private streamDepth: number = 0
  private streamBytes: number = 0
  private endToken: number = 0
  private plainLength: PdfStreamLength | null = null
  private plainStart: number = -1
  private plainEol: number = 0
  private plainCR: boolean = false
  private tokenEol: number = 0
  private indirectEnd: number = -1
  private indirectObjectEnd: number = 0
  private indirectComment: boolean = false
  private afterCR: boolean = false
  private declaredLength: number = 0
  private dictionaryClosed: boolean = false
  private nestedDictionary: boolean = false
  private nestedObject: boolean = false
  private headerOffset: number = -1
  private headerMatch: number = 0
  private objectPrefix: string = ''
  private prefixOffset: number = -1
  private objectStart: number = -1
  private tableStart: number = -1
  private tableRows: number = 0
  private sectionStart: string = ''
  private tableObject: number = 0
  private tableInUse: boolean = false
  private tableInvalid: boolean = false
  private objects: PdfObjectIndex = new PdfObjectIndex()
  private table: number[] = []
  private root: string = ''
  private size: number = 0
  private trailerText: string = ''
  private indexes: PdfIndexPayload[] = []
  private standaloneStream: PdfIndexPayload | null = null
  private initialStream: PdfIndexPayload | null = null
  private needsFullTable: boolean = false
  private capturing: PdfIndexPayload | null = null
  private invalidIndex: boolean = false
  private literalDepth: number = 0
  private escaped: boolean = false
  private textStream: boolean = false
  private stringDepth: number = 0
  private stringEscape: boolean = false
  private tableComplete: boolean = false
  private trailer: boolean = false
  private trailerDepth: number = 0
  private hasSize: boolean = false
  private sizePending: boolean = false
  private objectDictionary: string = ''
  private pendingIndex: number = -1
  private xrefObject: boolean = false
  private typePending: boolean = false
  private xrefStart: number = -1
  private previousXref: number = -1
  private revisionStream: number = -1
  private firstPageXref: number = -1
  private firstPageNext: number = -1
  private selectedXref: number = -1
  private linearized: boolean = false
  private compressedSpaces: number = 0
  private indexed: boolean = false
  private awaitingOffset: boolean = false
  private offsetReady: boolean = false

  incomplete(): boolean {
    return this.invalidIndex || this.streamDepth > 0 || (!this.tailOnly && (this.headerOffset < 0 || !this.ends.length)) ||
      (this.trailingData && (this.ends.length > 0 || this.indexed))
  }

  canPreserveLegacyCopy(): boolean {
    if (!this.legacyCopyOnly || this.tailOnly || this.needsFullTable || this.headerOffset < 0 || this.streamDepth ||
      this.trailingData || !this.root || this.objects.invalidContents.size) return false
    if (this.followedFirstPage) return this.ends.length === 2 && !this.invalidIndex
    // A legacy file may contain noncanonical xref entries or page trees.
    // Still require a complete trailer, the root object and actual pages.
    if (this.ends.length !== 1 || !this.invalidIndex || !this.objects.streams.size) return false
    let root: boolean = false
    for (const ref of this.objects.positions.values()) {
      if (ref === this.root) {
        root = true
        break
      }
    }
    if (!root) return false
    let leaf: boolean = false
    let tree: boolean = false
    for (const node of this.objects.pages.values()) {
      if (node.leaf) leaf = true
      else if (node.count > 0) tree = true
      if (leaf && tree) return true
    }
    return false
  }

  async checkIndexes(): Promise<void> {
    // A linearized first-page table precedes the objects it indexes.
    // Hold that table until the main section is read, even across chunks.
    if (this.linearized && !this.ends.length && this.indexes.length <= 2) return
    for (let i: number = 0; i < this.indexes.length; i++) {
      // The following classic trailer may identify a hybrid revision
      // and supply /Prev for its companion stream.
      if (this.indexes[i] === this.standaloneStream) {
        this.indexes = this.indexes.slice(i)
        return
      }
      if (!this.invalidIndex && !await this.indexes[i].valid(this.objects)) this.invalidIndex = true
    }
    this.indexes = []
  }

  // Synchronous lookup can check classic cross-reference tables. A
  // compressed index needs the asynchronous publication validator.
  readablePageTree(): boolean {
    if (this.incomplete()) return false
    if (this.linearized || this.indexes.some((part: PdfIndexPayload): boolean =>
      !part.checkRoot && !part.detached && !part.table.length && part.content < 0)) return true
    for (const part of this.indexes) {
      if (part.checkRoot) {
        if (!this.objects.validPageTree(part.root, part.size)) return false
      } else if (part.table.length) {
        if (part.standalone) this.objects.resetEntries()
        if (!part.applyTable(this.objects)) return false
      }
    }
    return true
  }

  async consumeBlock(bytes: Uint8Array, offset: number): Promise<void> {
    let start: number = 0
    let checked: boolean = false
    while (start < bytes.length) {
      start = this.consume(bytes, offset, start, checked)
      const capture: PdfIndexPayload | null = this.capturing
      if (start >= bytes.length || !capture) break
      // Revisit this byte only after checking the ambiguous end marker.
      // The final indirect length and full decode are still mandatory.
      checked = await this.completeDeflate(capture, this.indirectEnd)
      if (!checked) {
        this.indirectEnd = -1
        this.indirectObjectEnd = 0
      }
    }
  }

  consume(bytes: Uint8Array, offset: number, start: number = 0, checked: boolean = false): number {
    // Match the envelope probe even with a BOM or a non-whitespace
    // preamble. The marker can straddle two short reads.
    if (!this.tailOnly && this.headerOffset < 0 && offset < 1024) {
      const limit: number = Math.min(bytes.length, 1024 - offset)
      for (let i: number = 0; i < limit; i++) {
        this.headerMatch = bytes[i] === '%PDF-'.charCodeAt(this.headerMatch) ?
          this.headerMatch + 1 : (bytes[i] === 37 ? 1 : 0)
        if (this.headerMatch === 5) {
          this.headerOffset = offset + i - 4
          this.objects.header = this.headerOffset
          break
        }
      }
    }
    for (let i: number = start; i < bytes.length && this.ends.length <= MAX_PDF_REVISIONS; i++) {
      const c: number = bytes[i]
      if (this.plainLength && this.streamDepth) {
        if (this.plainStart < 0) this.plainStart = offset + i + (this.afterCR && c === 10 ? 1 : 0)
        if (this.endToken === 0) this.tokenEol = this.plainEol
        this.plainEol = c === 13 ? 1 : (c === 10 ? (this.plainCR ? 2 : 1) : 0)
        this.plainCR = c === 13
      }
      if (this.afterCR) {
        this.afterCR = false
        if (c === 10) continue
      }
      if (this.streamBytes > 0) {
        const skip: number = Math.min(this.streamBytes, bytes.length - i)
        if (this.capturing) {
          this.capturing.data.set(bytes.subarray(i, i + skip), this.capturing.used)
          this.capturing.used += skip
          if (this.streamBytes === skip) {
            if (this.capturing.indexBytes && !this.ends.length && !this.linearized) {
              // A writer can rebuild a PDF with a complete classic table
              // while retaining old XRef objects. Hold at most one payload
              // across blocks until startxref or a hybrid trailer selects it.
              if (this.initialStream) {
                this.initialStream.detached = true
                this.indexes.push(this.initialStream)
                this.needsFullTable = true
              }
              this.initialStream = this.capturing
            } else this.indexes.push(this.capturing)
            this.capturing = null
          }
        }
        this.streamBytes -= skip
        i += skip - 1
        continue
      }
      if (this.capturing?.indirect) {
        const capture: PdfIndexPayload = this.capturing
        if (this.indirectObjectEnd === 6 && (c <= 32 || c === 37)) {
          if (!checked && capture.possibleStoredDelimiter(this.indirectEnd)) return i
          checked = false
          this.finishIndirect(capture)
          this.capturing = null
          this.streamDepth--
          this.endToken = 0
          this.line = 'endobj'
        } else {
          if (capture.used === capture.data.length) {
            if (capture.used >= 16 * 1024 * 1024 + 4096) {
              this.invalidIndex = true
              this.capturing = null
              continue
            }
            const larger: Uint8Array = new Uint8Array(Math.min(capture.used * 2, 16 * 1024 * 1024 + 4096))
            larger.set(capture.data)
            capture.data = larger
          }
          capture.data[capture.used++] = c
          this.scanIndirectEnd(capture, c)
          continue
        }
      }
      // Discard literal contents before line folding or comment handling.
      // Nested parentheses, '%' and '>>' can all be ordinary string data.
      if (!this.streamDepth && !this.tailOnly) {
        if (this.stringDepth) {
          if (this.stringEscape) this.stringEscape = false
          else if (c === 92) this.stringEscape = true
          else if (c === 40) this.stringDepth++
          else if (c === 41) this.stringDepth--
          continue
        }
        if (c === 40 && !this.line.includes('%') &&
          (this.objectStart >= 0 || this.trailer || this.line.includes('<<') || /^\d+ \d+ obj\b/.test(this.line))) {
          this.stringDepth = 1
          this.line += '()'
          continue
        }
      }
      // Literal strings in unfiltered, indirect-length streams can span
      // lines and quote complete PDF objects. Ignore their delimiters.
      if (this.streamDepth > 0 && this.textStream) {
        if (this.literalDepth > 0) {
          if (this.escaped) this.escaped = false
          else if (c === 92) this.escaped = true
          else if (c === 40) this.literalDepth++
          else if (c === 41) this.literalDepth--
          continue
        }
        if (c === 40 && !this.line.startsWith('%')) {
          this.literalDepth = 1
          this.endToken = 0
          continue
        }
      }
      if (c === 13 || c === 10) {
        this.endLine()
        this.afterCR = c === 13
        continue
      }
      const space: boolean = c === 0 || c === 9 || c === 12 || c === 32
      // With an indirect length the last payload byte may be adjacent to
      // endstream. Recognize the delimiter even across a read boundary.
      if (this.streamDepth > 0 && this.endToken < 9) {
        this.endToken = c === 'endstream'.charCodeAt(this.endToken) ? this.endToken + 1 : (c === 101 ? 1 : 0)
        if (this.plainLength && this.endToken === 9 && this.streamDepth === 1) {
          this.plainLength.bytes = offset + i - 8 - this.plainStart
          this.plainLength.separator = this.tokenEol
        }
      } else if (this.endToken === 9 && !space) {
        this.endToken = 0
      }
      // A long dictionary can end in ">>stream" on the same line.
      if (this.skip) {
        if ((c !== 62 && c !== 47) || this.line.startsWith('%')) continue
        this.skip = false
        this.line = this.line.endsWith('>') ? '>' : ''
      }
      if (!this.line.length) {
        if (space) continue
        this.start = offset + i
        this.compressedSpaces = 0
        // Other lines cannot be trailer tokens.
        if (c !== 37 && c !== 115 && c !== 101 && c !== 60 && c !== 62 && c !== 47 && c !== 120 && c !== 116 &&
          c !== 91 && c !== 93 && c !== 43 && (c !== 45 || this.objectStart < 0) &&
          c !== 111 && c !== 82 && c !== 110 &&
          (c < 48 || c > 57)) {
          this.skip = true
          this.trailingData = true
          this.awaitingOffset = false
          this.offsetReady = false
          continue
        }
      }
      // Bound the token buffer without losing the physical EOF offset.
      if (space && this.line.endsWith(' ')) {
        if (!this.line.includes('%')) this.compressedSpaces++
        continue
      }
      this.line += space ? ' ' : String.fromCharCode(c)
      if (this.streamDepth && this.line === '<<') this.nestedDictionary = true
      // endobj may share a line with the following table or object.
      // Restart the token at its physical offset, before folding spaces.
      if (!this.streamDepth && space && !this.line.includes('%') && /(?:^|[ >])endobj $/.test(this.line)) {
        if (this.line.length > 7) this.observeXref(this.line.slice(0, -7).trim())
        this.observeXref('endobj')
        this.line = ''
        this.trailingData = true
        continue
      }
      if (this.line.length >= 256) {
        // Continue a long page tree or resource dictionary at a token
        // boundary. Dropping the rest of the line loses later references.
        if (!this.streamDepth && !this.tailOnly && !this.line.includes('%') &&
          (this.objectStart >= 0 || /^\d+ \d+ obj\b/.test(this.line))) {
          // Keep the closing delimiters with a possible "stream" suffix.
          // Replaying them in both halves can close a parent dictionary.
          const tail: RegExpMatchArray | null = this.line.match(/>> *[a-z]{0,6} *$/)
          const cut: number = this.line.lastIndexOf(' ', this.line.length - (tail ? tail[0].length : 0) - 1)
          if (cut > 0) {
            this.observeXref(this.line.substring(0, cut))
            this.line = this.line.substring(cut + 1)
            continue
          }
        }
        // Preserve partial closing delimiters and names across the buffer
        // boundary. A long dictionary need never be held in full.
        const suffix: RegExpMatchArray | null = this.line.startsWith('%') ? null :
          this.line.match(/(?:>>? *[a-z]{0,6}|\/[A-Za-z]{0,8} *\/?[A-Za-z]{0,5})$/)
        if (!this.streamDepth && !this.line.startsWith('%')) this.observeXref(this.line)
        if (suffix) {
          this.line = suffix[0]
        } else {
          this.skip = true
        }
      }
    }
    return bytes.length
  }

  private validOffset(text: string): boolean {
    if (this.tailOnly) return true
    // An incremental revision's xref must lie inside that revision. An
    // offset into an older revision cannot substantiate a new EOF.
    const digits: RegExpMatchArray | null = text.match(/\d+/)
    if (!digits) return false
    const offset: number = Number(digits[0])
    const relative: number = offset + Math.max(0, this.headerOffset)
    const lower: number = this.ends.length ? this.ends[this.ends.length - 1] : 1
    // Some writers count from the PDF header after a leading BOM or EOL.
    const selected: number | undefined = [this.xrefStart, this.linearized ? this.firstPageXref : -1].find(
      (index: number): boolean => (offset === index || relative === index) && index >= lower && index < this.start)
    if (offset <= 0 || selected === undefined) return false
    // The first-page table may be the actual startxref of a linearized
    // revision. Require its forward /Prev to identify the physical main table.
    this.selectedXref = selected === this.firstPageXref && this.firstPageNext > 0 &&
      (this.firstPageNext === this.xrefStart || this.firstPageNext + this.headerOffset === this.xrefStart) ?
      selected : this.xrefStart
    return true
  }

  private indexAt(position: number): void {
    // A linearized document can point back to its first-page table even
    // though the main table is physically later in the file.
    if (this.linearized && this.firstPageXref < 0) this.firstPageXref = position
    this.xrefStart = position
  }

  private observeSize(text: string): void {
    if (/\/Size +[+]?0*[1-9]\d*(?: |\/|>|%|$)/.test(text) ||
      (this.sizePending && /^[+]?0*[1-9]\d*(?: |\/|>|%|$)/.test(text))) this.hasSize = true
    this.sizePending = /\/Size *(?:%.*)?$/.test(text)
  }

  // XRef streams have a direct length. For unfiltered data /W and
  // /Index (or the default [0 Size]) define the exact payload size.
  private indexLength(): number {
    const rawDict: string = this.objectDictionary.replace(/\+(\d+)/g, '$1')
    const dict: string = directPdfKeys(rawDict)
    const length: RegExpMatchArray | null = dict.match(/\/Length +(\d+)(?= *(?:\/|>>))/)
    const widths: RegExpMatchArray | null = dict.match(/\/W *\[ *(\d+) +(\d+) +(\d+) *\]/)
    const size: RegExpMatchArray | null = dict.match(/\/Size +(\d+)\b/)
    if (!length || !widths || !size) return 0
    const bytes: number = Number(length[1])
    const stride: number = Number(widths[1]) + Number(widths[2]) + Number(widths[3])
    const total: number = Number(size[1])
    if (!Number.isSafeInteger(bytes) || !bytes || !Number.isSafeInteger(stride) || !stride ||
      !Number.isSafeInteger(total) || !total) return 0
    let rows: number = total
    let ranges: number[] = [0, total]
    if (/\/Index\b/.test(dict)) {
      const range: RegExpMatchArray | null = dict.match(/\/Index *\[([\d ]+)\]/)
      if (!range) return 0
      const parts: string[] = range[1].trim().split(/ +/)
      if (parts.length % 2 !== 0) return 0
      rows = 0
      ranges = []
      for (let i: number = 0; i < parts.length; i += 2) {
        const count: number = Number(parts[i + 1])
        if (!count || Number(parts[i]) + count > total ||
          (i && Number(parts[i]) < Number(parts[i - 2]) + Number(parts[i - 1]))) return 0
        ranges.push(Number(parts[i]), count)
        rows += count
      }
    }
    if (!rows || !this.validTrailer(dict, true)) return 0
    const fields: Map<string, string> = pdfDictionary(rawDict)
    const names: string = fields.get('/F') ?? fields.get('/Filter') ?? ''
    const filter: string = pdfContentFilters(names)
    if (!filter && bytes !== rows * stride) return 0
    if (filter && filter !== '/FlateDecode' && filter !== '/ASCIIHexDecode' &&
      filter !== '/ASCIIHexDecode/FlateDecode' && filter !== '/ASCII85Decode' &&
      filter !== '/ASCII85Decode/FlateDecode') return 0
    // Only the final Flate filter can change the number of row bytes.
    // Ignore similarly named entries in nested dictionaries and other filters.
    const parameters: string = fields.get('/DP') ?? fields.get('/DecodeParms') ?? ''
    let columns: number = 0
    let predictor: number = 1
    if (filter.endsWith('/FlateDecode')) {
      try {
        const options: Map<string, string>[] = this.objects.decodeOptions(parameters, filter, -1, names.startsWith('['))
        const flate: Map<string, string> = options[options.length - 1]
        predictor = Number(flate.get('/Predictor') ?? '1')
        if (predictor !== 1) {
          columns = Math.ceil(Number(flate.get('/Columns') ?? '1') * Number(flate.get('/Colors') ?? '1') *
            Number(flate.get('/BitsPerComponent') ?? '8') / 8)
          if (!Number.isSafeInteger(columns) || columns <= 0 ||
            (predictor !== 2 && (predictor < 10 || predictor > 15))) return 0
        }
      } catch (_invalid) {
        return 0
      }
    }
    const raw: number = rows * stride
    if (columns && raw % columns !== 0) return 0
    const expected: number = predictor >= 10 ? raw + raw / columns : raw
    if (!Number.isSafeInteger(expected) || expected > 32 * 1024 * 1024 || bytes > 16 * 1024 * 1024) return 0
    this.capturing = new PdfIndexPayload(bytes, expected, filter, columns, stride, Number(widths[1]))
    this.capturing.ranges = ranges
    this.capturing.offsetWidth = Number(widths[2])
    this.capturing.limit = this.linearized ? Number.MAX_SAFE_INTEGER : this.objectStart
    this.capturing.indexBytes = raw
    this.capturing.arrayFilter = names.startsWith('[')
    this.capturing.parameters = parameters
    this.capturing.size = total
    this.revisionStream = this.objectStart
    if (this.ends.length && !this.linearized && !/\/Prev\b/.test(dict)) {
      this.capturing.standalone = true
      this.standaloneStream = this.capturing
    }
    return bytes
  }

  private validTrailer(text: string, stream: boolean): boolean {
    const size: number = Number(text.match(/\/Size +\+?(\d+)(?= |\/|>)/)?.[1] ?? '0')
    if (!Number.isSafeInteger(size) || !size || (text.match(/\/Size\b/g) ?? []).length !== 1 ||
      (text.match(/\/Root\b/g) ?? []).length > 1) return false
    const previous: RegExpMatchArray | null = text.match(/\/Prev +\+?(\d+)(?= |\/|>)/)
    if (/\/XRefStm\b/.test(text)) {
      const pointer: number = Number(text.match(/\/XRefStm +\+?(\d+)(?= |\/|>)/)?.[1] ?? '0')
      if (stream || !pointer || this.revisionStream < 0 ||
        (pointer !== this.revisionStream && pointer + this.headerOffset !== this.revisionStream)) return false
    }
    if (/\/Prev\b/.test(text)) {
      if (!previous) return false
      const offset: number = Number(previous[1])
      if (this.linearized && this.firstPageXref < 0) this.firstPageNext = offset
      if (stream && !this.linearized && !this.ends.length && offset > 0) {
        // An unbound /Prev can only belong to a discarded stream. It may
        // never establish a revision or provide entries to a hybrid table.
        this.needsFullTable = true
      } else if (!offset || (!this.linearized && (!this.ends.length ||
        (this.previousXref !== offset && this.previousXref !== offset + this.headerOffset)))) {
        if (!this.legacyCopyOnly || this.ends.length !== 1 || offset <= 0 || offset !== this.firstPageXref) return false
        this.followedFirstPage = true
      }
    }
    const root: RegExpMatchArray | null = text.match(/\/Root +\+?(\d+) +\+?(\d+) +R(?= |\/|>)/)
    if (!root && (/\/Root\b/.test(text) || (!previous && !stream && !this.linearized))) return false
    if (root && (!Number(root[1]) || Number(root[1]) >= size)) return false
    if (root) this.root = Number(root[1]) + ':' + Number(root[2])
    this.size = this.linearized ? Math.max(this.size, size) : size
    return true
  }

  // Both classic tables and xref streams can describe an incremental save.
  // Remember their actual byte offsets instead of trusting a trailer number.
  private observeXref(text: string): void {
    if (this.tailOnly || text.startsWith('%')) return
    // Delimiters in strings or comments do not belong to the dictionary.
    text = pdfNames(text.split('%')[0].trim())
    if (!text) return
    if (/^xref(?: |%|$)/.test(text)) {
      this.tableStart = this.start
      this.table = []
      this.tableRows = 0
      this.sectionStart = ''
      this.tableInvalid = false
      this.tableInUse = false
      this.trailerText = ''
      this.tableComplete = false
      this.trailer = false
      this.trailerDepth = 0
      this.objectPrefix = ''
      this.hasSize = false
      this.sizePending = false
      text = text.substring(4).trim()
      if (!text || text.startsWith('%')) return
    }
    if (this.tableStart >= 0) {
      if (!this.trailer && !this.tableRows) {
        if (this.sectionStart) {
          text = this.sectionStart + ' ' + text
          this.sectionStart = ''
        } else if (/^\d+$/.test(text)) {
          this.sectionStart = text
          return
        }
        const section: RegExpMatchArray | null = text.match(/^(\d+) +(\d+)(?: |$)/)
        if (section) {
          this.tableObject = Number(section[1])
          this.tableRows = Number(section[2])
          text = text.substring(section[0].length).trim()
          if (!text || text.startsWith('%')) return
        }
      }
      if (this.tableRows > 0 && /^\d{10} \d{5} [nf](?: |%|$)/.test(text)) {
        const active: boolean = text.charAt(17) === 'n'
        if (active) this.tableInUse = true
        if (this.table.length >= 524288 * 4) this.tableInvalid = true
        else this.table.push(this.tableObject, active ? 1 : 0, Number(text.substring(0, 10)), Number(text.substring(11, 16)))
        this.tableObject++
        this.tableRows--
        if (!this.tableRows) this.tableComplete = true
        return
      }
      if (!this.tableRows && this.tableComplete && /^trailer(?: |<|%|$)/.test(text)) this.trailer = true
      if (this.trailer && !text.startsWith('startxref')) {
        // Only direct trailer keys establish /Root and /Prev. A nested
        // dictionary can close on an earlier line than its parent.
        const parts: string[] = text.split(/(<<|>>)/)
        let closed: boolean = false
        for (let i: number = 0; i < parts.length; i++) {
          if (parts[i] === '<<') this.trailerDepth++
          else if (parts[i] === '>>') {
            if (--this.trailerDepth === 0) {
              closed = true
              break
            }
          }
          if (this.trailerDepth && this.trailerText.length < 32768) this.trailerText += ' ' + parts[i]
        }
        if (!closed) return
        this.trailerText = directPdfKeys(this.trailerText.replace(/ +/g, ' ') + ' >>')
        this.observeSize(this.trailerText)
        if (this.hasSize && !this.tableInvalid && (this.tableInUse || /\/Prev\b/.test(this.trailerText)) &&
          this.validTrailer(this.trailerText, false)) {
          const index: PdfIndexPayload = new PdfIndexPayload()
          if (this.initialStream) {
            if (!/\/(?:Prev|XRefStm)\b/.test(this.trailerText)) {
              // Only an independent table that accounts for every object
              // can supersede an unreferenced stream, including free rows.
              const complete: boolean = this.table.length === this.size * 4 &&
                this.table.every((value: number, i: number): boolean => i % 4 !== 0 || value === i / 4)
              if (!complete) this.invalidIndex = true
              this.initialStream.detached = true
              this.needsFullTable = !complete
              this.revisionStream = -1
            }
            this.indexes.push(this.initialStream)
            this.initialStream = null
          }
          if (this.standaloneStream && /\/XRefStm\b/.test(this.trailerText) && /\/Prev\b/.test(this.trailerText)) {
            this.standaloneStream.standalone = false
          }
          index.size = this.size
          index.standalone = this.ends.length > 0 && !this.linearized &&
            !/\/(?:Prev|XRefStm)\b/.test(this.trailerText)
          index.table = this.table
          index.limit = this.linearized ? Number.MAX_SAFE_INTEGER : this.tableStart - 1
          this.indexes.push(index)
          this.indexAt(this.tableStart)
        }
        this.table = []
      }
      this.tableStart = -1
      this.trailer = false
    }
    // Whitespace between object number, generation and obj may include
    // line breaks. Preserve the byte offset of the first token.
    let position: number = this.start
    if (this.objectPrefix) {
      const combined: string = this.objectPrefix + ' ' + text
      if (/^\d+ \d+(?: obj(?= |[<\[(/]|$)|$)/.test(combined)) {
        text = combined
        position = this.prefixOffset
      }
      this.objectPrefix = ''
    }
    if (!this.awaitingOffset && this.objectStart < 0 && /^\d+(?: \d+)?$/.test(text)) {
      this.objectPrefix = text
      this.prefixOffset = position
      return
    }
    const object: RegExpMatchArray | null = text.match(/^(\d+) (\d+) obj(?= |[<\[(/]|$)/)
    if (object) {
      this.objectStart = position
      if (this.objects.positions.size < 524288) {
        this.objects.positions.set(position, Number(object[1]) + ':' + Number(object[2]))
      } else this.invalidIndex = true
      this.xrefObject = false
      this.hasSize = false
      this.sizePending = false
      this.objectDictionary = ''
    }
    if (this.objectStart < 0) return
    if (this.objectStart < 1024 && text.includes('/Linearized')) this.linearized = true
    this.observeSize(text)
    // Long name trees and page arrays often precede /Pages or /Type.
    // A truncated dictionary cannot establish an object's identity.
    if (this.objectDictionary.length < 4 * 1024 * 1024) this.objectDictionary += ' ' + text
    else this.invalidIndex = true
    if (this.objectStart >= 0 && (/\/Type *\/XRef(?: |\/|>|$)/.test(text) ||
      (this.typePending && /^\/XRef(?: |\/|>|$)/.test(text)))) this.xrefObject = true
    this.typePending = /\/Type *$/.test(text)
    if (/(?:^|[ >])endobj *$/.test(text)) {
      if (!this.invalidIndex) this.objects.record(this.objectStart, this.objectDictionary)
      if (this.pendingIndex === this.objectStart) this.indexAt(this.objectStart)
      this.pendingIndex = -1
      this.objectStart = -1
    }
  }

  // An indirect /Length can follow its stream. Look for the full closing
  // sequence, excluding strings and comments in an unfiltered ObjStm.
  private scanIndirectEnd(capture: PdfIndexPayload, c: number): void {
    // Uncompressed DEFLATE blocks can contain literal PDF delimiters.
    // Their LEN and one's-complement NLEN bound the raw bytes even when
    // the PDF length object follows the stream. Include the Adler trailer.
    if (capture.used === 2 && (capture.filter.startsWith('/FlateDecode') || capture.filterRef) &&
      (capture.data[0] & 15) === 8 && ((capture.data[0] << 8) + c) % 31 === 0) capture.storedUntil = 2
    if (capture.storedUntil > 0) {
      const start: number = capture.storedUntil
      if (capture.used <= start) return
      if (capture.used === start + 5) {
        const length: number = capture.data[start + 1] + (capture.data[start + 2] << 8)
        const inverse: number = capture.data[start + 3] + (c << 8)
        if ((capture.data[start] & 6) === 0 && length + inverse === 65535) {
          capture.storedUntil = capture.used + length + ((capture.data[start] & 1) ? 4 : 0)
          this.endToken = 0
          return
        }
        capture.storedUntil = 0
      }
    }
    if (this.indirectComment) {
      if (c === 10 || c === 13) this.indirectComment = false
      return
    }
    if (this.indirectEnd >= 0) {
      if (!this.indirectObjectEnd && c <= 32) return
      if (!this.indirectObjectEnd && c === 37) {
        this.indirectComment = true
        return
      }
      if (c === 'endobj'.charCodeAt(this.indirectObjectEnd)) {
        this.indirectObjectEnd++
        return
      }
      this.indirectEnd = -1
      this.indirectObjectEnd = 0
    }
    if (this.endToken === 9 && (c <= 32 || c === 37)) {
      this.indirectEnd = capture.used - 10
      this.indirectComment = c === 37
      this.endToken = 0
      return
    }
    if (capture.container >= 0 && !capture.filter) {
      if (this.literalDepth) {
        if (this.escaped) this.escaped = false
        else if (c === 92) this.escaped = true
        else if (c === 40) this.literalDepth++
        else if (c === 41) this.literalDepth--
        return
      }
      if (c === 40) this.literalDepth = 1
      if (c === 37) this.indirectComment = true
    }
    this.endToken = c === 'endstream'.charCodeAt(this.endToken) ? this.endToken + 1 : (c === 101 ? 1 : 0)
  }

  private finishIndirect(capture: PdfIndexPayload): void {
    capture.used = this.indirectEnd
    capture.data = capture.data.slice(0, capture.used)
    this.indirectEnd = -1
    this.indirectObjectEnd = 0
    this.indexes.push(capture)
  }

  private captureStream(dict: string, filter: string, length: number): PdfIndexPayload | null {
    if (length > 16 * 1024 * 1024) return null
    if (length) return new PdfIndexPayload(length, 0, filter)
    const ref: RegExpMatchArray | null = dict.match(/\/Length +\+?(\d+) +\+?(\d+) +R\b/)
    if (!ref) return null
    const capture: PdfIndexPayload = new PdfIndexPayload(4096, 0, filter)
    const indirect: PdfStreamLength = new PdfStreamLength()
    indirect.ref = Number(ref[1]) + ':' + Number(ref[2])
    this.objects.streamLengths.set(this.objectStart, indirect)
    capture.indirect = indirect
    return capture
  }

  private objectStreamLength(dict: string): number {
    const length: number = Number(dict.match(/\/Length +\+?(\d+)(?= *(?:\/|>>))/)?.[1] ?? '0')
    const first: number = Number(dict.match(/\/First +\+?(\d+)\b/)?.[1] ?? '0')
    const count: number = Number(dict.match(/\/N +\+?(\d+)\b/)?.[1] ?? '0')
    if (!first || !count) return 0
    const fields: Map<string, string> = pdfDictionary(this.objectDictionary)
    const names: string = fields.get('/F') ?? fields.get('/Filter') ?? ''
    const filter: string = pdfContentFilters(names)
    if (!/^(?:\/ASCII(?:85|Hex)Decode)?(?:\/FlateDecode)?$/.test(filter)) return 0
    this.capturing = this.captureStream(dict, filter, length)
    if (!this.capturing) return 0
    this.capturing.container = this.objectStart
    this.capturing.arrayFilter = names.startsWith('[')
    this.capturing.parameters = fields.get('/DP') ?? fields.get('/DecodeParms') ?? ''
    this.capturing.first = first
    this.capturing.members = count
    return length
  }

  // Only a page referencing a damaged stream should fail verification.
  // Images, embedded files and structural streams have separate semantics.
  private contentStreamLength(dict: string, declared: number): number {
    const fields: Map<string, string> = pdfDictionary(this.objectDictionary)
    // Match the bundled reader's key order even when both names exist.
    const raw: string = fields.get('/F') ?? fields.get('/Filter') ?? ''
    this.plainLength = null
    if (!raw || raw === 'null') {
      // Check the physical end marker even for a direct length. An invalid
      // length must not turn a nonempty page into a verified blank one.
      const rawLength: string = fields.get('/Length') ?? ''
      const ref: RegExpMatchArray | null = rawLength.match(/^\+?(\d+) +\+?(\d+) +R$/)
      this.plainLength = new PdfStreamLength()
      if (ref) {
        this.plainLength.ref = Number(ref[1]) + ':' + Number(ref[2])
      } else if (/^(?:\+?\d+|-0+)$/.test(rawLength) && Number.isSafeInteger(Number(rawLength))) {
        this.plainLength.direct = Number(rawLength)
      }
      this.objects.streamLengths.set(this.objectStart, this.plainLength)
      this.plainStart = -1
      this.plainCR = false
      this.plainEol = 0
      return Math.max(0, this.plainLength.direct)
    }
    const indirect: boolean = /\d+ +\+?\d+ +R\b/.test(raw)
    const filter: string = indirect ? '' : pdfContentFilters(raw)
    const length: number = Number(dict.match(/\/Length +\+?(\d+)(?= *(?:\/|>>))/)?.[1] ?? '0')
    this.capturing = this.captureStream(dict, filter, length)
    if (!this.capturing) {
      this.objects.invalidContents.add(this.objectStart)
      return declared
    }
    this.capturing.content = this.objectStart
    this.capturing.arrayFilter = raw.startsWith('[')
    this.capturing.parameters = fields.get('/DP') ?? fields.get('/DecodeParms') ?? ''
    if (indirect) this.capturing.filterRef = raw
    return length
  }

  endLine(): void {
    this.skip = false
    const streamEnd: boolean = this.endToken === 9 &&
      (!this.line.startsWith('%') || /^%%EOF *endstream *$/.test(this.line))
    this.endToken = 0
    if (streamEnd && this.streamDepth > 0) {
      this.streamDepth--
      this.line = ''
      return
    }
    if (!this.line.length) return
    const text: string = this.line
    this.line = ''
    // Embedded PDFs have their own startxref, streams and trailer. A trailer
    // cannot close the containing stream. Skip known payloads by byte length
    // and track nested delimiters for indirect or unavailable lengths.
    if (text.startsWith('%') && this.streamDepth > 0) return
    if (!text.startsWith('%')) {
      if (!this.streamDepth) {
        if (this.tailOnly) {
          if (/^\d+ \d+ obj\b/.test(text) || text.startsWith('endobj')) this.objectDictionary = ''
          if (this.objectDictionary.length < 32768) this.objectDictionary += ' ' + text
        } else this.observeXref(text)
      }
      const length: RegExpMatchArray | null = text.match(/\/Length *(\d+)(?= *(?:\/|>>))/)
      const declared: number = length ? Number(length[1]) : this.declaredLength
      const afterDictionary: boolean = this.dictionaryClosed
      if (this.streamDepth && /^\d+ \d+ obj(?: |<|$)/.test(text)) this.nestedObject = true
      if (this.streamDepth && text.startsWith('endobj')) this.nestedObject = false
      const dictionary: boolean = !this.streamDepth ||
        (this.nestedObject && (this.nestedDictionary || text.includes('<<')))
      this.dictionaryClosed = dictionary && />> *(?:%.*)?$/.test(text)
      this.declaredLength = length && this.dictionaryClosed ? declared : 0
      // Plain text in a stream of indirect length can contain a literal
      // line "stream". Nested objects must have their own dictionary.
      if ((dictionary && />> *stream *(?:%.*)?$/.test(text)) ||
        ((!this.streamDepth || afterDictionary) && /^stream *(?:%.*)?$/.test(text))) {
        let payload: number = declared
        if (!this.streamDepth && this.objectStart >= 0) {
          this.plainLength = null
          this.objects.streams.add(this.objectStart)
          this.objects.record(this.objectStart, this.objectDictionary)
          const dict: string = directPdfKeys(this.objectDictionary)
          if (/\/Type *\/(?:ObjStm|XRef|EmbeddedFile)\b|\/Subtype *\/Image\b/.test(dict)) {
            this.objects.structuralStreams.add(this.objectStart)
          }
          if (/\/Type *\/ObjStm\b/.test(dict)) {
            payload = this.objectStreamLength(dict)
            if (!payload && !this.capturing) this.invalidIndex = true
          } else if (!this.objects.structuralStreams.has(this.objectStart)) {
            payload = this.contentStreamLength(dict, declared)
          }
        }
        this.textStream = !payload && !/\/Filter\b|\/Subtype *\/Image\b|\/Type *\/EmbeddedFile\b|\/Length1\b/.test(this.objectDictionary)
        this.literalDepth = 0
        this.escaped = false
        if (!this.streamDepth && this.xrefObject && this.objectStart >= 0) {
          payload = this.indexLength()
          if (payload > 0) this.pendingIndex = this.objectStart
          else this.invalidIndex = true
          this.xrefObject = false
        }
        this.nestedObject = false
        this.nestedDictionary = false
        this.streamDepth++
        this.streamBytes = Number.isSafeInteger(payload) ? payload : 0
        this.declaredLength = 0
        this.trailingData = true
        this.awaitingOffset = false
        this.offsetReady = false
        return
      }
      if (this.streamDepth > 0) {
        if (/^endstream(?: |$)/.test(text)) {
          this.streamDepth--
          if (!this.streamDepth && /^endstream endobj(?: |$)/.test(text)) this.observeXref('endobj')
        }
        return
      }
    }
    const marker: number = text.indexOf('%%EOF')
    const prefix: string = marker > 0 ? text.substring(0, marker) : ''
    const inlineCandidate: boolean = marker > 0 && ((this.awaitingOffset && /^\d+[\x00\t\f ]+$/.test(prefix)) ||
      /^startxref[\x00\t\f ]+\d+[\x00\t\f ]+$/.test(prefix))
    if (inlineCandidate) this.indexed = true
    const inline: boolean = inlineCandidate && this.validOffset(prefix)
    if ((marker === 0 || inline) && ((this.tailOnly && !this.indexed) || this.offsetReady || inline) &&
      /^[\x00\t\f ]*(?:%.*)?$/.test(text.substring(marker + 5))) {
      if (!this.ends.length || this.trailingData) this.ends.push(this.start + marker + this.compressedSpaces + 5)
      if (!this.tailOnly) {
        if (this.needsFullTable) this.invalidIndex = true
        if (this.initialStream) {
          this.indexes.push(this.initialStream)
          this.initialStream = null
        }
        this.previousXref = this.selectedXref
        this.revisionStream = -1
        this.standaloneStream = null
        const check: PdfIndexPayload = new PdfIndexPayload()
        check.checkRoot = true
        check.size = this.size
        check.root = this.root
        this.indexes.push(check)
        this.linearized = false
      }
      this.trailingData = false
      this.objectPrefix = ''
      this.offsetReady = false
      this.awaitingOffset = false
      return
    }
    if (text.startsWith('%')) return
    this.trailingData = true
    const sameLine: boolean = /^startxref[\x00\t\f ]+\d+[\x00\t\f ]*(?:%.*)?$/.test(text)
    this.offsetReady = (sameLine || (this.awaitingOffset && /^\d+[\x00\t\f ]*(?:%.*)?$/.test(text))) &&
      this.validOffset(text)
    this.awaitingOffset = /^startxref[\x00\t\f ]*(?:%.*)?$/.test(text)
    if (this.awaitingOffset || sameLine) this.indexed = true
  }
}

// FileIO provides a native streaming digest even on devices without the
// CryptoFramework MessageDigest capability. Keep progress tied to actual reads.
class ArchiveFileHasher implements AsyncHasher {
  private stream: fileHash.HashStream = fileHash.createHash('sha256')

  async update(bytes: Uint8Array): Promise<void> {
    // A short read must not include bytes left over from the preceding block.
    try {
      this.stream.update(bytes.byteLength === bytes.buffer.byteLength ? bytes.buffer :
        bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength))
    } catch (e) {
      // Never fall back halfway through a file and hash just its suffix.
      throw new Error('FileIO SHA-256 update: ' + ((e as Error)?.message || 'hash failed'))
    }
  }

  async digestHex(): Promise<string> {
    try {
      return this.stream.digest().toLowerCase()
    } catch (e) {
      throw new Error('FileIO SHA-256 digest: ' + ((e as Error)?.message || 'hash failed'))
    }
  }
}

class FileHashCacheEntry {
  unfinishedRevision: boolean = false
  revisionEnds: number[] = []
  size: number = 0
  modifiedTime: string = ''
  changedTime: string = ''
  sha256: string = ''
}

/** Thrown when the picked folder is not readable/writable at all (user should pick another one). */
export class StoragePermissionError extends Error {
  constructor(message: string) {
    super(message)
  }
}

export class StorageService {
  private static librarySyncPromise: Promise<boolean> | null = null
  private static librarySyncRequested: boolean = false
  private static publishingImport: boolean = false
  private static locationSwitch: Promise<StorageMigrationResult> | null = null
  private static locationRevision: number = 0
  private static switchingToSandbox: boolean = false
  private static fileHashCache: Map<string, FileHashCacheEntry> = new Map<string, FileHashCacheEntry>()
  private static pendingPurgeSelections: Map<string, string> = new Map<string, string>()
  // Only a move witnessed by this process can authorize rollback of a
  // preflight-only record. A restarted sync may resume, never infer a delete.
  private static unpublishedCopies: Map<string, string> = new Map<string, string>()
  private static activeHolds: Set<string> = new Set<string>()
  private static busyDirectories: Map<string, number> = new Map<string, number>()

  // The write queue cannot see a copy which is still being validated and
  // has no database row yet. Keep the reservation through registration.
  static reserveImportDirectory(id: string): () => void {
    const key: string = id.toLowerCase()
    const busy: Map<string, number> = StorageService.busyDirectories
    busy.set(key, (busy.get(key) ?? 0) + 1)
    let active: boolean = true
    return (): void => {
      if (!active) return
      active = false
      const count: number = (busy.get(key) ?? 1) - 1
      if (count > 0) busy.set(key, count)
      else busy.delete(key)
    }
  }
  // External mode is deliberately fail-closed. This flag becomes true only
  // after the persisted grant has been activated and the configured root has
  // passed a read/write probe. The URI itself remains in preferences so the UI
  // can ask the user to authorize that same location again.
  private static externalPermissionHealthy: boolean = false

  /** Let long-running library jobs yield so rendering and input stay responsive. */
  private static async yieldToUi(): Promise<void> {
    await new Promise<void>((resolve: () => void): void => {
      setTimeout(resolve, 0)
    })
  }

  /** Convert picker/file URIs to paths before passing them to fs APIs. */
  static uriToPath(uri: string): string {
    if (uri.startsWith('file://')) {
      try {
        return new fileUri.FileUri(uri).path
      } catch (e) {
        hilog.warn(DOMAIN, TAG, `uriToPath failed: ${(e as Error).message}`)
        return uri
      }
    }
    return uri
  }

  /**
   * Check if external storage mode is enabled
   */
  static isExternalStorage(): boolean {
    return PreferencesUtil.getStorageMode() === 'external'
  }

  /**
   * Get the stored external folder URI
   */
  static getStorageUri(): string {
    return PreferencesUtil.getStorageUri()
  }

  /** Whether the configured external root is currently authorized and usable. */
  static isExternalStorageAvailable(): boolean {
    return !StorageService.isExternalStorage() || StorageService.externalPermissionHealthy
  }

  /** Whether the current device is in no-persist mode (FolderAuthorization unavailable). */
  static isNoPersistMode(): boolean {
    return PreferencesUtil.getStorageNoPersist()
  }

  /**
   * Re-check the configured external root without changing storage mode or URI.
   * EntryAbility may call this after activation to expose a re-authorization UI.
   */
  static checkExternalStorageHealth(): boolean {
    if (!StorageService.isExternalStorage()) {
      StorageService.externalPermissionHealthy = false
      return true
    }
    const folderUri: string = StorageService.normalizeFolderUri(PreferencesUtil.getStorageUri())
    StorageService.externalPermissionHealthy = StorageService.probeExternalRoot(folderUri)
    return StorageService.externalPermissionHealthy
  }

  private static probeExternalRoot(folderUri: string): boolean {
    if (folderUri.length === 0) return false
    try {
      const rootPath: string = StorageService.uriToPath(folderUri)
      hilog.info(DOMAIN, TAG, `[PERM-DEBUG] probeExternalRoot: uri='${folderUri.substring(0, 50)}...', path='${rootPath.substring(0, 50)}...'`)
      if (!fs.accessSync(rootPath, fs.AccessModeType.READ_WRITE)) {
        hilog.error(DOMAIN, TAG, `[PERM-DEBUG] probeExternalRoot: accessSync READ_WRITE FAILED for '${rootPath.substring(0, 50)}...'`)
        return false
      }
      const stat: fs.Stat = fs.statSync(rootPath)
      if (!stat.isDirectory()) {
        hilog.error(DOMAIN, TAG, `[PERM-DEBUG] probeExternalRoot: not a directory '${rootPath.substring(0, 50)}...'`)
        return false
      }
      // A directory listing verifies that the activated grant can actually be
      // used by FileIO; accessSync alone is insufficient on some providers.
      const listing: string[] = fs.listFileSync(rootPath)
      hilog.info(DOMAIN, TAG, `[PERM-DEBUG] probeExternalRoot: SUCCESS, ${listing.length} entries in root`)
      // Also verify that we can CREATE files, not just read/write existing ones.
      // This catches the case where WRITE_MODE was granted without CREATE_MODE.
      const probePath: string = rootPath + '/.citeora-probe-' + Date.now().toString()
      try {
        const probeFile: fs.File = fs.openSync(probePath, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE)
        fs.closeSync(probeFile.fd)
        fs.unlinkSync(probePath)
        hilog.info(DOMAIN, TAG, `[PERM-DEBUG] probeExternalRoot: write-create probe PASSED`)
      } catch (probeErr) {
        hilog.error(DOMAIN, TAG, `[PERM-DEBUG] probeExternalRoot: write-create probe FAILED: ${(probeErr as Error).message}`)
        // access+list work but file creation fails — permission is incomplete
        return false
      }
      return true
    } catch (e) {
      hilog.warn(DOMAIN, TAG, `[PERM-DEBUG] probeExternalRoot FAILED: ${(e as Error).message}`)
      return false
    }
  }

  /**
   * Open FolderPicker to let user select a local folder as literature storage root.
   * Persists the URI permission. The caller commits the selected location only
   * after existing attachments have been copied and verified.
   * Returns the selected URI, or '' on failure.
   */
  static async pickStorageFolder(context: common.UIAbilityContext): Promise<string> {
    try {
      const documentSelectOptions: picker.DocumentSelectOptions = new picker.DocumentSelectOptions()
      const folderSelSupported: boolean = canIUse('SystemCapability.FileManagement.UserFileService.FolderSelection')
      hilog.info(DOMAIN, TAG, `[PICKER-DEBUG] pickStorageFolder: FolderSelection supported=${folderSelSupported}`)
      if (folderSelSupported) {
        FolderPickerHelper.applyFolderSelectMode(documentSelectOptions)
      }
      documentSelectOptions.maxSelectNumber = 1

      const documentViewPicker: picker.DocumentViewPicker = new picker.DocumentViewPicker(context)
      const uris: string[] = await documentViewPicker.select(documentSelectOptions)

      if (uris.length === 0) {
        hilog.info(DOMAIN, TAG, 'pickStorageFolder: user cancelled')
        return ''
      }

      let folderUri: string = uris[0]
      hilog.info(DOMAIN, TAG, `[PICKER-DEBUG] Selected URI=${folderUri}`)

      if (!folderSelSupported) {
        // Check if MIXED mode returned a folder URI directly (2in1 devices)
        if (FolderPickerHelper.isFolderUri(folderUri)) {
          hilog.info(DOMAIN, TAG, `[PICKER-DEBUG] MIXED mode returned folder URI directly`)
        } else {
          const parentUri: string = StorageService.parentFolderUri(folderUri)
          if (parentUri.length === 0) {
            throw new Error(ServiceMsg.format('ss_parent_dir_undetermined'))
          }
          hilog.info(DOMAIN, TAG, `[PICKER-DEBUG] FolderSelection not supported, derived parent URI=${parentUri}`)
          folderUri = parentUri
        }
      }

      await StorageService.persistFolderPermission(folderUri)

      // The source folder picked by the user may differ from the configured
      // storage root.  If the configured root's permission was not healthy,
      // try re-activating it now — the picker interaction may have refreshed
      // the sandbox token on some platforms.
      if (StorageService.isExternalStorage() && !StorageService.externalPermissionHealthy) {
        hilog.info(DOMAIN, TAG, `[PICKER-DEBUG] Configured storage permission not healthy, trying re-activation`)
        const configuredUri: string = PreferencesUtil.getStorageUri()
        if (configuredUri.length > 0 && StorageService.normalizeFolderUri(configuredUri) !== StorageService.normalizeFolderUri(folderUri)) {
          try {
            if (canIUse('SystemCapability.FileManagement.AppFileService.FolderAuthorization')) {
              const basicPolicy: fileShare.PolicyInfo = {
                uri: configuredUri,
                operationMode: fileShare.OperationMode.READ_MODE | fileShare.OperationMode.WRITE_MODE
              }
              await fileShare.activatePermission([basicPolicy])
            }
            if (StorageService.probeExternalRoot(configuredUri)) {
              StorageService.externalPermissionHealthy = true
              hilog.info(DOMAIN, TAG, `[PICKER-DEBUG] Re-activated configured storage root permission`)
            }
          } catch (e) {
            hilog.warn(DOMAIN, TAG, `[PICKER-DEBUG] Failed to re-activate configured root: ${(e as Error).message}`)
          }
        }
      }

      return folderUri
    } catch (e) {
      const errMsg: string = (e as BusinessError).message
      hilog.error(DOMAIN, TAG, `pickStorageFolder failed: ${errMsg}`)
      throw new Error(ServiceMsg.format('ss_cannot_use_folder', [errMsg]))
    }
  }

  /**
   * Persist folder permission for long-term access
   */
  static async persistFolderPermission(folderUri: string): Promise<void> {
    try {
      if (!canIUse('SystemCapability.FileManagement.AppFileService.FolderAuthorization')) {
        hilog.warn(DOMAIN, TAG, 'persistFolderPermission: FolderAuthorization not supported')
        if (!StorageService.probeExternalRoot(folderUri)) {
          throw new StoragePermissionError(ServiceMsg.format('ss_parent_permission_denied'))
        }
        // FolderAuthorization unavailable is a device limitation, not an error.
        // Record no-persist mode and return normally.
        PreferencesUtil.setStorageNoPersist(true)
        hilog.info(DOMAIN, TAG, '[NO-PERSIST] persistFolderPermission: device does not support FolderAuthorization, recorded storageNoPersist=true')
        if (StorageService.normalizeFolderUri(PreferencesUtil.getStorageUri()) ===
          StorageService.normalizeFolderUri(folderUri)) StorageService.externalPermissionHealthy = true
        return
      }
      // Step 1: Persist only the modes that the Picker temporary grant covers.
      // The Picker grants READ_MODE + WRITE_MODE for folders.  persistPermission
      // requires that the requested modes be a subset of the temporary grant,
      // otherwise INVALID_MODE (2) is returned.  CREATE_MODE and DELETE_MODE
      // are not needed here — when the parent directory has WRITE_MODE, create
      // and delete are implicitly allowed per the OperationMode documentation.
      const basicPolicy: fileShare.PolicyInfo = {
        uri: folderUri,
        operationMode: fileShare.OperationMode.READ_MODE | fileShare.OperationMode.WRITE_MODE
      }
      let persistErrorMessage: string = ''
      try {
        await fileShare.persistPermission([basicPolicy])
        PreferencesUtil.setStorageNoPersist(false)
        hilog.info(DOMAIN, TAG, 'persistFolderPermission: basic READ+WRITE persisted')
      } catch (persistErr) {
        const err: BusinessError = persistErr as BusinessError
        persistErrorMessage = err.message
        hilog.warn(DOMAIN, TAG,
          `persistFolderPermission: basic persist failed (code=${err.code}): ${err.message}`)
      }
      if (persistErrorMessage.length > 0) {
        // Phone/tablet fallback: the URI may have been derived from a picked
        // FILE (the picker grant covers the file, not the parent folder), and
        // FILE_ACCESS_PERSIST is a restricted permission that may be absent
        // from the signing profile. Degrade to no-persist mode instead of
        // failing setup when the folder is usable in this session.
        if (!StorageService.probeExternalRoot(folderUri)) {
          throw new Error(ServiceMsg.format('ss_persist_permission_failed', [persistErrorMessage]))
        }
        PreferencesUtil.setStorageNoPersist(true)
        if (StorageService.normalizeFolderUri(PreferencesUtil.getStorageUri()) ===
          StorageService.normalizeFolderUri(folderUri)) StorageService.externalPermissionHealthy = true
        hilog.warn(DOMAIN, TAG,
          '[NO-PERSIST] persistFolderPermission: folder usable this session only; re-authorization needed after restart')
        return
      }

      // Step 2: Try to upgrade with CREATE+DELETE modes.  After the basic
      // persistence succeeds, the URI now has a persisted grant, which
      // satisfies persistPermission's prerequisite.  This is best-effort —
      // some devices/providers may reject the expanded modes.
      const fullPolicy: fileShare.PolicyInfo = {
        uri: folderUri,
        operationMode: fileShare.OperationMode.READ_MODE | fileShare.OperationMode.WRITE_MODE |
          fileShare.OperationMode.CREATE_MODE | fileShare.OperationMode.DELETE_MODE
      }
      try {
        await fileShare.persistPermission([fullPolicy])
        hilog.info(DOMAIN, TAG, 'persistFolderPermission: CREATE+DELETE upgrade succeeded')
      } catch (upgradeErr) {
        hilog.warn(DOMAIN, TAG,
          `persistFolderPermission: CREATE+DELETE upgrade failed (non-fatal): ${(upgradeErr as BusinessError).message}`)
      }

      if (!StorageService.probeExternalRoot(folderUri)) {
        throw new Error(ServiceMsg.format('ss_permission_saved_verify_failed'))
      }
      if (StorageService.normalizeFolderUri(PreferencesUtil.getStorageUri()) ===
        StorageService.normalizeFolderUri(folderUri)) StorageService.externalPermissionHealthy = true
      hilog.info(DOMAIN, TAG, 'persistFolderPermission: success')
    } catch (e) {
      StorageService.externalPermissionHealthy = false
      const message: string = (e as BusinessError).message
      hilog.error(DOMAIN, TAG, `persistFolderPermission failed: ${message}`)
      // Keep the specific "parent folder not accessible" error intact so callers
      // can distinguish it; wrap everything else with the generic persistence error.
      if (e instanceof StoragePermissionError) {
        throw e
      }
      throw new Error(ServiceMsg.format('ss_persist_permission_failed', [message]))
    }
  }

  /**
   * Activate persisted permission on app start
   */
  static async activatePersistedPermission(current: () => boolean = (): boolean => true): Promise<boolean> {
    if (!StorageService.isExternalStorage()) {
      StorageService.externalPermissionHealthy = false
      return true
    }
      const folderUri: string = PreferencesUtil.getStorageUri()
      // An old window's grant must not change the health of its replacement.
      const applies = (): boolean => current() && StorageService.isExternalStorage() &&
        PreferencesUtil.getStorageUri() === folderUri
      hilog.info(DOMAIN, TAG, `[PERM-DEBUG] activatePersistedPermission: folderUri='${folderUri.substring(0, 50)}...'`)
      if (folderUri.length === 0) {
        StorageService.externalPermissionHealthy = false
        hilog.error(DOMAIN, TAG, `[PERM-DEBUG] No storage URI configured`)
        throw new Error(ServiceMsg.format('ss_no_folder_configured'))
      }
      try {
        if (!canIUse('SystemCapability.FileManagement.AppFileService.FolderAuthorization')) {
          hilog.warn(DOMAIN, TAG, `[PERM-DEBUG] FolderAuthorization NOT supported, falling back to probeExternalRoot`)
          if (!StorageService.checkExternalStorageHealth()) {
            // In no-persist mode, permission loss after restart is expected.
            // Notify UI instead of throwing.
            if (PreferencesUtil.getStorageNoPersist()) {
              hilog.info(DOMAIN, TAG, '[NO-PERSIST] activatePersistedPermission: permission lost in no-persist mode, notifying UI')
              StorageService.externalPermissionHealthy = false
              AppStorage.setOrCreate('externalPermissionLost', true)
              return false
            }
            hilog.error(DOMAIN, TAG, `[PERM-DEBUG] probeExternalRoot FAILED for '${folderUri.substring(0, 40)}...'`)
            throw new Error(ServiceMsg.format('ss_permission_expired'))
          }
          hilog.info(DOMAIN, TAG, `[PERM-DEBUG] probeExternalRoot succeeded, permissionHealthy=${StorageService.externalPermissionHealthy}`)
          return true
        }
        // FolderAuthorization is supported but the grant could not be
        // persisted (no-persist mode, e.g. derived parent URI on phone/tablet):
        // permission loss after restart is expected. Notify the UI banner
        // instead of throwing at startup.
        if (PreferencesUtil.getStorageNoPersist()) {
          if (!StorageService.checkExternalStorageHealth()) {
            hilog.info(DOMAIN, TAG, '[NO-PERSIST] activatePersistedPermission: no-persist mode, notifying UI')
            StorageService.externalPermissionHealthy = false
            AppStorage.setOrCreate('externalPermissionLost', true)
            return false
          }
          return true
        }
        // Activate with READ+WRITE first — these are the modes that were
        // persisted.  activatePermission can only activate already-persisted
        // modes; requesting CREATE+DELETE here would fail if they were never
        // persisted.
        const basicPolicy: fileShare.PolicyInfo = {
          uri: folderUri,
          operationMode: fileShare.OperationMode.READ_MODE | fileShare.OperationMode.WRITE_MODE
        }
        await fileShare.activatePermission([basicPolicy])
        if (!applies()) return false
        hilog.info(DOMAIN, TAG, `[PERM-DEBUG] activatePermission READ+WRITE succeeded`)
        // After activation the URI is temporarily accessible, which satisfies
        // persistPermission's prerequisite.  Try upgrading to include
        // CREATE+DELETE modes — this is best-effort.
        const fullPolicy: fileShare.PolicyInfo = {
          uri: folderUri,
          operationMode: fileShare.OperationMode.READ_MODE | fileShare.OperationMode.WRITE_MODE |
            fileShare.OperationMode.CREATE_MODE | fileShare.OperationMode.DELETE_MODE
        }
        try {
          await fileShare.persistPermission([fullPolicy])
          hilog.info(DOMAIN, TAG, `[PERM-DEBUG] persistPermission upgrade succeeded (added CREATE+DELETE modes)`)
        } catch (upgradeErr) {
          // Non-fatal: the old READ+WRITE persisted grant still works for
          // existing files; only new file creation may fail.  The health
          // probe below will catch this.
          hilog.warn(DOMAIN, TAG,
            `[PERM-DEBUG] persistPermission upgrade failed (non-fatal): ${(upgradeErr as BusinessError).message}`)
        }
        if (!applies()) return false
        // Activate the upgraded modes if the persist succeeded
        try {
          await fileShare.activatePermission([fullPolicy])
          hilog.info(DOMAIN, TAG, `[PERM-DEBUG] activatePermission full modes succeeded`)
        } catch (activateErr) {
          hilog.warn(DOMAIN, TAG,
            `[PERM-DEBUG] activatePermission full modes failed (non-fatal): ${(activateErr as BusinessError).message}`)
        }
      if (!applies()) return false
      if (!StorageService.checkExternalStorageHealth()) {
        hilog.error(DOMAIN, TAG, `[PERM-DEBUG] Health check FAILED after activatePermission`)
        throw new Error(ServiceMsg.format('ss_permission_active_verify_failed'))
      }
      hilog.info(DOMAIN, TAG, `[PERM-DEBUG] activatePersistedPermission SUCCESS, permissionHealthy=${StorageService.externalPermissionHealthy}`)
      return true
    } catch (e) {
      if (!applies()) return false
      StorageService.externalPermissionHealthy = false
      const message: string = (e as BusinessError).message
      hilog.error(DOMAIN, TAG, `[PERM-DEBUG] activatePersistedPermission FAILED: ${message}`)
      throw new Error(message.length > 0 ? message : ServiceMsg.format('ss_permission_expired'))
    }
  }

  /**
   * Revoke persisted folder permission
   */
  static async revokePersistedPermission(): Promise<void> {
    StorageService.externalPermissionHealthy = false
    const folderUri: string = PreferencesUtil.getStorageUri()
    if (folderUri.length === 0) {
      return
    }
    try {
      if (!canIUse('SystemCapability.FileManagement.AppFileService.FolderAuthorization')) {
        return
      }
      const policyInfo: fileShare.PolicyInfo = {
        uri: folderUri,
        operationMode: fileShare.OperationMode.READ_MODE | fileShare.OperationMode.WRITE_MODE |
          fileShare.OperationMode.CREATE_MODE | fileShare.OperationMode.DELETE_MODE
      }
      const policies: fileShare.PolicyInfo[] = [policyInfo]
      await fileShare.revokePermission(policies)
      hilog.info(DOMAIN, TAG, 'revokePersistedPermission: success')
    } catch (e) {
      hilog.error(DOMAIN, TAG, `revokePersistedPermission failed: ${(e as BusinessError).message}`)
    }
  }

  // ---------- HEXID-based storage methods ----------

  /**
   * Generate an 8-character hex ID for a new attachment.
   * Checks DB for uniqueness.
   */
  static async generateHexId(): Promise<string> {
    let hexId: string = ''
    let attempts: number = 0
    while (attempts < 100) {
      attempts++
      // Generate 4 random bytes as 8 hex chars
      const bytes: number[] = []
      for (let i: number = 0; i < 4; i++) {
        bytes.push(Math.floor(Math.random() * 256))
      }
      hexId = ''
      for (let i: number = 0; i < bytes.length; i++) {
        const b: number = bytes[i]
        const hi: string = ((b >> 4) & 0x0F).toString(16)
        const lo: string = (b & 0x0F).toString(16)
        hexId += hi + lo
      }
      // Check uniqueness against DB
      const existing: Attachment | null = await DBHelper.queryAttachmentById(hexId)
      if (existing === null && !await DBHelper.migrationIdReserved(hexId)) {
        return hexId
      }
    }
    throw new Error('Unable to generate a unique attachment ID')
  }

  /**
   * Get the sandbox directory for storing files: context.filesDir/Storage
   */
  static getSandboxStorageDir(context: common.UIAbilityContext): string {
    return context.filesDir + '/' + STORAGE_DIR
  }

  /**
   * Ensure the Storage/HEXID directory exists in sandbox.
   * Returns the full sandbox path, or '' on failure.
   */
  static ensureHexDirSandbox(hexId: string, context: common.UIAbilityContext): string {
    const storageDir: string = StorageService.getSandboxStorageDir(context)
    try {
      if (!fs.accessSync(storageDir)) {
        fs.mkdirSync(storageDir)
      }
      const hexDir: string = storageDir + '/' + hexId
      if (!fs.accessSync(hexDir)) {
        fs.mkdirSync(hexDir)
      }
      return hexDir
    } catch (e) {
      hilog.error(DOMAIN, TAG, `ensureHexDirSandbox failed: ${(e as Error).message}`)
      return ''
    }
  }

  private static isValidHexId(hexId: string): boolean {
    return new RegExp('^[0-9a-fA-F]{8}$').test(hexId)
  }

  /**
   * Create an incoming attachment directory. External mode stages PDFs under
   * the selected local library instead of application-private storage.
   */
  static ensureHexDirForImport(hexId: string, context: common.UIAbilityContext): string {
    if (!StorageService.isValidHexId(hexId)) {
      hilog.error(DOMAIN, TAG, `[IMPORT-DEBUG] ensureHexDirForImport: invalid hexId ${hexId}`)
      return ''
    }
    if (!StorageService.isExternalStorage()) {
      return StorageService.ensureHexDirSandbox(hexId, context)
    }
    if (!StorageService.externalPermissionHealthy) {
      hilog.error(DOMAIN, TAG, `[IMPORT-DEBUG] ensureHexDirForImport: externalPermissionHealthy=false, cannot create dir for ${hexId}`)
      return ''
    }
    const rootUri: string = StorageService.normalizeFolderUri(PreferencesUtil.getStorageUri())
    if (rootUri.length === 0) return ''
    const hexDir: string = StorageService.uriToPath(rootUri) + '/' + INCOMING_DIR + '/' + hexId
    return StorageService.ensureDirectory(hexDir) && StorageService.wrapperAvailable(hexDir) ? hexDir : ''
  }

  /**
   * Transient network downloads must follow the configured storage policy.
   * External mode never places PDF bytes in the application sandbox.
   */
  static getTransientImportDirectory(context: common.UIAbilityContext): string {
    if (StorageService.isExternalStorage()) {
      if (!StorageService.externalPermissionHealthy) return ''
      const rootUri: string = StorageService.normalizeFolderUri(PreferencesUtil.getStorageUri())
      if (rootUri.length === 0) return ''
      const externalDir: string = StorageService.uriToPath(rootUri) + '/' + INCOMING_DIR + '/downloads'
      return StorageService.ensureDirectory(externalDir) ? externalDir : ''
    }
    const cacheDir: string = context.cacheDir + '/citeora-import'
    return StorageService.ensureDirectory(cacheDir) ? cacheDir : ''
  }

  /** Resolve a safe Storage/HEXID/file incoming path in either storage mode. */
  static resolveIncomingFilePath(relativePath: string, context: common.UIAbilityContext,
    strict: boolean = false, requireStaging: boolean = false): string {
    const normalized: string = relativePath.replace(new RegExp('\\\\', 'g'), '/')
    const segments: Array<string> = normalized.split('/')
    if (segments.length !== 3 || segments[0] !== STORAGE_DIR ||
      !StorageService.isValidHexId(segments[1]) || segments[2].length === 0 ||
      segments[2] === '.' || segments[2] === '..') {
      return ''
    }
    let path: string = context.filesDir + '/' + normalized
    if (StorageService.isExternalStorage()) {
      const rootUri: string = StorageService.normalizeFolderUri(PreferencesUtil.getStorageUri())
      if (!StorageService.externalPermissionHealthy || !rootUri) {
        if (strict) throw new Error('Incoming PDF storage unavailable')
        return ''
      }
      path = StorageService.uriToPath(rootUri) + '/' + INCOMING_DIR + '/' + segments[1] + '/' + segments[2]
      if (requireStaging) {
        const directory: string = path.substring(0, path.lastIndexOf('/'))
        // A transient denial must leave the journal retryable. Only a
        // confirmed marker or link disqualifies this staging directory.
        if (!StorageService.wrapperAvailable(directory, strict)) return ''
      }
    }
    return StorageService.attachmentPathExists(path, strict) ? path : ''
  }

  private static legacyCandidates(storedPath: string, context: common.UIAbilityContext,
    skipIncoming: boolean, strict: boolean): string[] {
    const candidates: Array<string> = []
    const externalMode: boolean = StorageService.isExternalStorage()
    if (storedPath.indexOf('://') >= 0) {
      const uriPath: string = StorageService.uriToPath(storedPath)
      if (!externalMode || StorageService.isPathInsideConfiguredExternalRoot(uriPath)) {
        candidates.push(uriPath)
      }
    }
    const isAbsolute: boolean = storedPath.startsWith('/') ||
      (storedPath.length > 2 && storedPath.substring(1, 2) === ':')
    if (isAbsolute) {
      if (!externalMode || StorageService.isPathInsideConfiguredExternalRoot(storedPath)) {
        candidates.push(storedPath)
      }
    } else {
      if (!externalMode) candidates.push(context.filesDir + '/' + storedPath)
      if (externalMode && StorageService.externalPermissionHealthy) {
        const incoming: string = StorageService.resolveIncomingFilePath(storedPath, context, strict)
        if (!skipIncoming && incoming.length > 0) candidates.push(incoming)
        const externalRoot: string = StorageService.uriToPath(
          StorageService.normalizeFolderUri(PreferencesUtil.getStorageUri()))
        if (externalRoot.length > 0) candidates.push(externalRoot + '/' + storedPath)
      }
    }
    return candidates
  }

  // A path may be unresolved because the provider is offline or the folder
  // owner changed. Neither condition proves that the original disappeared.
  static legacySourceMissing(storedPath: string, context: common.UIAbilityContext): boolean {
    try {
      const candidates: string[] = StorageService.legacyCandidates(storedPath, context, false, true)
      return candidates.length > 0 && candidates.every((path: string): boolean =>
        !StorageService.attachmentPathExists(path, true))
    } catch (_unavailable) {
      return false
    }
  }

  /** Resolve old URI, absolute, sandbox-relative, and external-relative item paths. */
  static resolveLegacyFilePath(storedPath: string, context: common.UIAbilityContext,
    primaryId: string = '', skipIncoming: boolean = false, itemId: number = 0): string {
    if (storedPath.length === 0) return ''
    // Older migrations could leave the last supplement in filePath. It
    // must not suppress recovery of a missing or truncated primary.
    if (primaryId) {
      const managed: RegExpMatchArray | null = storedPath.replace(/\\/g, '/')
        .match(/(?:^|\/)Storage\/([0-9a-f]{8})\/[^/]+$/i)
      if (managed && managed[1].toLowerCase() !== primaryId.toLowerCase()) return ''
    }
    const externalMode: boolean = StorageService.isExternalStorage()
    const candidates: string[] = StorageService.legacyCandidates(storedPath, context, skipIncoming, false)
    for (let i: number = 0; i < candidates.length; i++) {
      try {
        const path: string = candidates[i]
        if (!fs.accessSync(path)) continue
        if (externalMode) {
          const dir: string = path.substring(0, path.lastIndexOf('/'))
          const marker: string = dir + '/' + METADATA_FILE
          if (StorageService.attachmentPathExists(marker, true)) {
            const meta: ItemMetadataFile = JSON.parse(fs.readTextSync(marker)) as ItemMetadataFile
            if (itemId <= 0 || meta.item?.id !== itemId) continue
            const files: Attachment[] = meta.attachments ?? []
            if (meta.attachment) files.push(meta.attachment)
            if ((meta.attachments || files.length) && !files.some((file: Attachment): boolean =>
              file.itemId === itemId && (primaryId ? file.id === primaryId : file.isPrimary) &&
              file.fileName === path.substring(path.lastIndexOf('/') + 1))) continue
          }
        }
        return path
      } catch (_e) {
        // Try the next legacy representation.
      }
    }
    return ''
  }

  private static isPathInsideConfiguredExternalRoot(candidatePath: string): boolean {
    if (!StorageService.externalPermissionHealthy) return false
    const rootUri: string = StorageService.normalizeFolderUri(PreferencesUtil.getStorageUri())
    if (rootUri.length === 0) return false
    const rootPath: string = StorageService.uriToPath(rootUri).replace(new RegExp('\\\\', 'g'), '/')
    const normalizedCandidate: string = candidatePath.replace(new RegExp('\\\\', 'g'), '/')
    return normalizedCandidate === rootPath || normalizedCandidate.startsWith(rootPath + '/')
  }

  /** Discard a completed but unused incoming PDF without touching other files. */
  static discardIncomingFile(relativePath: string, context: common.UIAbilityContext): boolean {
    try {
      const fullPath: string = StorageService.resolveIncomingFilePath(relativePath, context, true)
      if (fullPath.length === 0) return true
      fs.unlinkSync(fullPath)
      const parentEnd: number = fullPath.lastIndexOf('/')
      if (parentEnd > 0) {
        const parent: string = fullPath.substring(0, parentEnd)
        StorageService.removeDirectoryIfEmpty(parent)
      }
      return true
    } catch (e) {
      hilog.warn(DOMAIN, TAG, `discardIncomingFile failed: ${(e as Error).message}`)
      return false
    }
  }

  private static normalizeFolderUri(folderUri: string): string {
    let normalized: string = folderUri
    while (normalized.endsWith('/')) {
      normalized = normalized.substring(0, normalized.length - 1)
    }
    return normalized
  }

  static parentFolderUri(uri: string): string {
    if (uri.startsWith('file://')) {
      try {
        return new fileUri.FileUri(uri).getFullDirectoryUri()
      } catch (e) {
        hilog.warn(DOMAIN, TAG, `parentFolderUri: getFullDirectoryUri failed: ${(e as Error).message}`)
      }
    }
    let path: string = uri
    try {
      if (path.startsWith('file://')) {
        path = new fileUri.FileUri(path).path
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, `parentFolderUri: FileUri parse failed: ${(e as Error).message}`)
    }
    const lastSlash: number = path.lastIndexOf('/')
    if (lastSlash <= 0) return ''
    const parentPath: string = path.substring(0, lastSlash)
    if (uri.startsWith('file://')) {
      const schemeEnd: number = uri.indexOf('/', 7)
      if (schemeEnd > 0) {
        const authority: string = uri.substring(7, schemeEnd)
        return 'file://' + authority + parentPath
      }
    }
    return parentPath
  }

  private static getActiveRootPath(context: common.UIAbilityContext): string {
    if (StorageService.isExternalStorage()) {
      if (!StorageService.externalPermissionHealthy) return ''
      const folderUri: string = StorageService.normalizeFolderUri(PreferencesUtil.getStorageUri())
      if (folderUri.length > 0) {
        return StorageService.uriToPath(folderUri)
      }
      return ''
    }
    return context.filesDir
  }

  private static ensureDirectory(directoryPath: string): boolean {
    try {
      if (!fs.accessSync(directoryPath)) {
        fs.mkdirSync(directoryPath, true)
      }
      return fs.accessSync(directoryPath)
    } catch (e) {
      hilog.error(DOMAIN, TAG, `ensureDirectory failed for ${directoryPath}: ${(e as Error).message}`)
      return false
    }
  }

  private static sanitizeDirectoryName(name: string): string {
    let safeName: string = name.trim().replace(/[\\\/:*?"<>|]/g, '_')
    while (safeName.endsWith('.') || safeName.endsWith(' ')) {
      safeName = safeName.substring(0, safeName.length - 1)
    }
    return safeName.length > 0 ? safeName : '未命名分类'
  }

  /** Build a readable, filesystem-safe PDF name from the literature title. */
  static buildPdfFileName(title: string): string {
    let safeName: string = StorageService.sanitizeDirectoryName(title).replace(/\s+/g, ' ').trim()
    if (safeName === '未命名分类') {
      safeName = '未命名文献'
    }
    if (safeName.toLowerCase().endsWith('.pdf')) {
      safeName = safeName.substring(0, safeName.length - 4).trim()
    }
    if (safeName.length > 120) {
      safeName = safeName.substring(0, 120).trim()
    }
    return safeName + '.pdf'
  }

  private static collectionSegmentBase(collection: Collection): string {
    let safeName: string = StorageService.sanitizeDirectoryName(collection.name)
    if (collection.parentId === 0 && (safeName === STORAGE_DIR || safeName === COLLECTIONS_DIR ||
      safeName === INCOMING_DIR || safeName === TRASH_DIR || safeName === '未分类')) {
      safeName += ' [' + collection.id.toString() + ']'
    }
    return safeName
  }

  /** Build all collection paths in O(collections + total hierarchy depth). */
  private static buildCollectionPathIndex(collections: Array<Collection>): Map<number, string> {
    const collectionById: Map<number, Collection> = new Map<number, Collection>()
    const siblingNameCounts: Map<string, number> = new Map<string, number>()
    for (let i: number = 0; i < collections.length; i++) {
      const collection: Collection = collections[i]
      collectionById.set(collection.id, collection)
      const segment: string = StorageService.collectionSegmentBase(collection)
      const siblingKey: string = collection.parentId.toString() + ':' + segment.length.toString() + ':' + segment
      const count: number | undefined = siblingNameCounts.get(siblingKey)
      siblingNameCounts.set(siblingKey, count === undefined ? 1 : count + 1)
    }

    const paths: Map<number, string> = new Map<number, string>()
    for (let i: number = 0; i < collections.length; i++) {
      const startingCollection: Collection = collections[i]
      if (paths.has(startingCollection.id)) continue
      const chain: Array<Collection> = []
      const visited: Set<number> = new Set<number>()
      let current: Collection | undefined = startingCollection
      let parentPath: string = ''
      while (current !== undefined && current.id > 0 && !visited.has(current.id)) {
        const cachedPath: string | undefined = paths.get(current.id)
        if (cachedPath !== undefined) {
          parentPath = cachedPath
          break
        }
        visited.add(current.id)
        chain.push(current)
        current = current.parentId > 0 ? collectionById.get(current.parentId) : undefined
      }
      for (let chainIndex: number = chain.length - 1; chainIndex >= 0; chainIndex--) {
        const collection: Collection = chain[chainIndex]
        let segment: string = StorageService.collectionSegmentBase(collection)
        const siblingKey: string = collection.parentId.toString() + ':' + segment.length.toString() + ':' + segment
        const duplicateCount: number | undefined = siblingNameCounts.get(siblingKey)
        if (duplicateCount !== undefined && duplicateCount > 1) {
          segment += ' [' + collection.id.toString() + ']'
        }
        parentPath = parentPath.length > 0 ? parentPath + '/' + segment : segment
        paths.set(collection.id, parentPath)
      }
    }
    return paths
  }

  private static getCollectionRelativePath(collectionId: number, collections: Array<Collection>): string {
    const relativePath: string | undefined =
      StorageService.buildCollectionPathIndex(collections).get(collectionId)
    return relativePath === undefined ? '' : relativePath
  }

  /** Relative primary category path shared by the local projection and cloud
   * projection. Keeping one implementation prevents name/collision drift. */
  static getPrimaryCollectionRelativePath(
    collectionIds: Array<number>,
    collections: Array<Collection>,
    unsortedName: string
  ): string {
    if (collectionIds.length === 0) return unsortedName
    const relativePath: string = StorageService.getCollectionRelativePath(
      collectionIds[0], collections)
    return relativePath.length > 0 ? relativePath : unsortedName
  }

  private static getCollectionRelativeDir(collectionId: number, collections: Array<Collection>): string {
    const relativePath: string = StorageService.getCollectionRelativePath(collectionId, collections)
    return COLLECTIONS_DIR + (relativePath.length > 0 ? '/' + relativePath : '')
  }

  private static getItemFolderName(item: LiteratureItem, attachment: Attachment | null): string {
    if (attachment !== null && attachment.id.length > 0) {
      return attachment.id
    }
    return 'item-' + item.id.toString().padStart(8, '0')
  }

  private static isSafeManagedRelativePath(relativePath: string): boolean {
    if (relativePath.length === 0 || relativePath.startsWith('/') || relativePath.startsWith('\\')) {
      return false
    }
    const segments: Array<string> = relativePath.replace(/\\/g, '/').split('/')
    for (let i: number = 0; i < segments.length; i++) {
      if (segments[i].length === 0 || segments[i] === '.' || segments[i] === '..') {
        return false
      }
    }
    return true
  }

  // An external folder can contain unrelated user files. Its marker owns
  // only the listed attachments. Never traverse the folder to remove it.
  private static async removeManagedMirror(root: string, relative: string, context: common.UIAbilityContext,
    expectedId: number = 0, indexedOwner: number = 0, trashRows?: Attachment[]): Promise<boolean> {
    if (!StorageService.isSafeManagedRelativePath(relative)) return false
    const dir: string = root + '/' + relative
    const marker: string = dir + '/' + METADATA_FILE
    try {
      if (!StorageService.attachmentPathExists(dir, true)) return true
      if (fs.lstatSync(dir).isSymbolicLink()) return false
      if (!StorageService.attachmentPathExists(marker, true)) {
        // A prior successful cleanup can leave unrelated files in the folder.
        // A missing marker never authorizes removing any of them.
        return trashRows !== undefined && !trashRows.some((row: Attachment): boolean =>
          StorageService.attachmentPathExists(dir + '/' + row.fileName, true))
      }
      if (fs.lstatSync(marker).isSymbolicLink()) return false
      const original: string = fs.readTextSync(marker)
      const meta: ItemMetadataFile = JSON.parse(original) as ItemMetadataFile
      if (!(meta.item?.id > 0) || (expectedId > 0 && meta.item.id !== expectedId)) return false
      if (indexedOwner > 0 && meta.item.id !== indexedOwner) return false
      // On explicit item deletion the caller already removed the verified
      // database attachments. An old marker must not expand that list.
      const files: Attachment[] = expectedId > 0 ? [] : (meta.attachments ?? [])
      const primary: Attachment | null = meta.attachment
      if (expectedId === 0 && primary && !files.some((row: Attachment): boolean =>
        row.id === primary.id && row.fileName === primary.fileName)) files.push(primary)
      for (let i: number = 0; i < files.length; i++) {
        const row: Attachment = files[i]
        if (row.itemId !== meta.item.id || !StorageService.isValidHexId(row.id) ||
          !row.fileName || /[\\/]/.test(row.fileName) || row.fileName === '.' || row.fileName === '..' ||
          row.fileName === METADATA_FILE) return false
        const path: string = dir + '/' + row.fileName
        if (!StorageService.attachmentPathExists(path, true)) continue
        if (trashRows && !trashRows.some((saved: Attachment): boolean =>
          saved.itemId === row.itemId && saved.id === row.id && saved.fileName === row.fileName)) return false
        const stat: fs.Stat = fs.lstatSync(path)
        if (!stat.isFile() ||
          (stat.size < row.fileSize && !StorageService.hasPdfEnvelope(path))) return false
        // A locked mirror can outlive an app restart. Its old manifest and
        // byte count cannot prove that the user has not edited it since.
        const live: string = trashRows ? root + '/' + TRASH_DIR + '/' + row.id + '/' + row.fileName :
          StorageService.resolveAttachmentPath(row, context, true)
        if (!live || live === path) return false
        const revision: number = StorageService.locationRevision
        const liveStat: fs.Stat = fs.statSync(live)
        StorageService.fileHashCache.delete(live)
        StorageService.fileHashCache.delete(path)
        if (!await StorageService.filesMatchBySha256(live, path) ||
          !await StorageService.sameCleanupBytes(live, path, stat.size)) return false
        // The surviving copy must still be readable at its selected location.
        if (revision !== StorageService.locationRevision ||
          (!trashRows && StorageService.resolveAttachmentPath(row, context, true) !== live) ||
          !StorageService.sameCleanupFile(live, liveStat)) return false
        const now: fs.Stat = fs.lstatSync(path)
        if (!now.isFile() || now.size !== stat.size || now.mtime !== stat.mtime ||
          now.ctime !== stat.ctime || now.ino !== stat.ino || fs.readTextSync(marker) !== original) return false
        if (stat.size > StorageService.cleanupBlockBytes) {
          if (!await StorageService.retireLargeDuplicate(path, live, liveStat, (): boolean =>
            revision === StorageService.locationRevision && fs.readTextSync(marker) === original &&
            (!!trashRows || StorageService.resolveAttachmentPath(row, context, true) === live))) return false
        } else fs.unlinkSync(path)
      }
      if (fs.readTextSync(marker) !== original || !StorageService.removeFileIfExists(marker)) return false
      StorageService.removeDirectoryIfEmpty(dir)
      return true
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'Managed mirror cleanup deferred: ' + (e as Error).message)
      return false
    }
  }

  /** Remove only item files recorded as app-managed, then prune empty category directories. */
  private static async cleanupManagedExternalView(
    rootUri: string,
    itemDirs: Array<string>,
    collectionDirs: Array<string>,
    context: common.UIAbilityContext,
    owners?: Map<string, number>
  ): Promise<boolean> {
    if (rootUri.length === 0) {
      return true
    }
    const rootPath: string = StorageService.uriToPath(StorageService.normalizeFolderUri(rootUri))
    let success: boolean = true
    for (let i: number = 0; i < itemDirs.length; i++) {
      if (!StorageService.isSafeManagedRelativePath(itemDirs[i])) {
        continue
      }
      if (!await StorageService.removeManagedMirror(rootPath, itemDirs[i], context, 0, owners?.get(itemDirs[i]) ?? 0)) {
        success = false
      }
    }

    const orderedCollectionDirs: Array<string> = collectionDirs.slice()
    orderedCollectionDirs.sort((a: string, b: string): number => b.length - a.length)
    for (let i: number = 0; i < orderedCollectionDirs.length; i++) {
      const relativePath: string = orderedCollectionDirs[i]
      if (!StorageService.isSafeManagedRelativePath(relativePath)) {
        continue
      }
      const directoryPath: string = rootPath + '/' + relativePath
      try {
        if (fs.accessSync(directoryPath)) {
          // Never recursively delete a category directory: user-owned files may
          // coexist there. Remove it only when all managed item folders are gone.
          StorageService.removeDirectoryIfEmpty(directoryPath)
        }
      } catch (_e) {
        // Keep non-empty directories and any user content intact.
      }
    }
    return success
  }

  // An editor can compact a PDF. Only probe shorter files, and propagate
  // read errors so a denied or partial read cannot authorize replacement.
  static hasPdfEnvelope(path: string): boolean {
    return StorageService.inspectPdfEnd(path, false)
  }

  // Never authorize replacement on the strength of an inconclusive probe.
  static mayContainEditedPdf(path: string): boolean {
    return StorageService.inspectPdfEnd(path, true)
  }

  private static inspectPdfEnd(path: string, preserveUncertain: boolean): boolean {
    let file: fs.File | null = null
    try {
      const stat: fs.Stat = fs.statSync(path)
      if (stat.size <= 100) return false
      file = fs.openSync(path, fs.OpenMode.READ_ONLY)
      const head: string = StorageService.pdfWindow(file.fd, Math.min(1024, stat.size))
      if (head.indexOf('%PDF-') < 0) return false
      // Earlier revisions of incrementally saved PDFs have their own EOF.
      // Scan past trailing PDF whitespace, then require a terminal marker.
      let end: number = stat.size
      let tail: string = ''
      let found: boolean = false
      while (end > 0 && stat.size - end < 65536) {
        const length: number = Math.min(4096, end)
        end -= length
        fs.lseek(file.fd, end, fs.WhenceType.SEEK_SET)
        tail = (StorageService.pdfWindow(file.fd, length) + tail).replace(/[\x00\t\n\f\r ]+$/, '')
        if (tail.length >= 5) {
          // A number of editors append comment lines after the terminal
          // marker. Keep looking across read boundaries for their start.
          const lines: string[] = tail.split(/[\r\n]+/)
          let i: number = lines.length - 1
          while (i >= 0) {
            const line: string = lines[i].replace(/^[\x00\t\f ]+/, '')
            if (/%%EOF[\x00\t\f ]*(?:%.*)?$/.test(line)) {
              found = true
              break
            }
            if (line && !line.startsWith('%')) break
            i--
          }
          if (found) break
          if (i > 0 || !end) break
        }
      }
      // If the marker straddles the leading edge of a read, include the
      // preceding startxref and offset even at the 64 KiB padding limit.
      while (found && !preserveUncertain && end > 0 && tail.length < 65536 &&
        tail.substring(0, tail.lastIndexOf('%%EOF')).split(/[\r\n]+/)
          .filter((line: string): boolean => !/^[\x00\t\f ]*(?:%|$)/.test(line)).length < 3) {
        const contextSize: number = Math.min(end, 4096)
        end -= contextSize
        fs.lseek(file.fd, end, fs.WhenceType.SEEK_SET)
        tail = StorageService.pdfWindow(file.fd, contextSize) + tail
      }
      const after: fs.Stat = fs.statSync(path)
      if (after.size !== stat.size || after.mtime !== stat.mtime || after.ctime !== stat.ctime ||
        after.ino !== stat.ino) {
        throw new Error('PDF changed during inspection')
      }
      if (end > 0 && !found &&
        (tail.length < 5 || stat.size - end >= 65536)) return preserveUncertain
      if (!found || preserveUncertain) return found
      // The quick probe must not treat a marker inside an unfinished
      // stream as proof of a complete file. Use the same trailer grammar
      // as the full backup check, without authorizing destructive repair.
      const scan: PdfRevisionScanner = new PdfRevisionScanner()
      scan.tailOnly = true
      const data: Uint8Array = new Uint8Array(tail.length)
      for (let i: number = 0; i < tail.length; i++) data[i] = tail.charCodeAt(i)
      scan.consume(data, end)
      scan.endLine()
      return scan.ends.length > 0 && !scan.incomplete()
    } catch (e) {
      throw new Error('Cannot inspect PDF: ' + (e as Error).message)
    } finally {
      try {
        if (file) fs.closeSync(file)
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'PDF close failed: ' + (e as Error).message)
      }
    }
  }

  private static pdfWindow(fd: number, length: number): string {
    const buffer: ArrayBuffer = new ArrayBuffer(length)
    try {
      if (fs.readSync(fd, buffer) !== length) throw new Error('Incomplete PDF inspection')
    } catch (e) {
      throw new Error('Cannot read PDF window: ' + (e as Error).message)
    }
    const bytes: Uint8Array = new Uint8Array(buffer)
    let text: string = ''
    for (let i: number = 0; i < bytes.length; i++) text += String.fromCharCode(bytes[i])
    return text
  }

  // Staging and trash are private wrappers. A category marker at the same
  // location (even before its PDF exists) reserves it for the category.
  private static wrapperAvailable(directory: string, strict: boolean = false): boolean {
    try {
      return !StorageService.attachmentPathExists(directory + '/' + METADATA_FILE, true) &&
        (!StorageService.attachmentPathExists(directory, true) || !fs.lstatSync(directory).isSymbolicLink())
    } catch (_denied) {
      if (strict) throw _denied as Error
      return false
    }
  }

  private static async copyPdfIfChanged(sourcePath: string, targetPath: string,
    allowReplacement: boolean = true, onInstalled?: () => boolean, wrapper: string = '',
    recovery?: RetainedDuplicate, expectedDigest: string = ''): Promise<boolean> {
    let temporaryPath: string = ''
    let backupPath: string = ''
    // Ordinary mirrors need two byte-for-byte comparisons, not four PDF
    // revision indexes. Keep the recovery and pinned publication paths intact.
    const mirror: boolean = !wrapper && !recovery && !expectedDigest
    try {
      if (wrapper && !StorageService.wrapperAvailable(wrapper)) return false
      if (sourcePath === targetPath) {
        if (expectedDigest && await StorageService.sha256File(targetPath, true) !== expectedDigest) return false
        return !recovery || await StorageService.verifiedRecoveryCopy(recovery, targetPath)
      }
      if (StorageService.attachmentPathExists(targetPath, !allowReplacement)) {
        if (!allowReplacement) {
          // A pre-existing trash file can only be reused in place. Never
          // rotate it out as a backup of an unrelated incoming attachment.
          return !!wrapper && !recovery && !onInstalled && fs.lstatSync(targetPath).isFile() &&
            await StorageService.freshCleanupDigest(sourcePath, targetPath) &&
            (!expectedDigest || await StorageService.sha256File(targetPath, true) === expectedDigest)
        }
        if (await StorageService.filesMatchBySha256(sourcePath, targetPath, false, mirror, mirror)) {
          return !expectedDigest || await StorageService.sha256File(targetPath, true) === expectedDigest
        }
      }
      temporaryPath = StorageService.uniqueMigrationPath(targetPath, '.citeora-publish-')
      hilog.info(DOMAIN, TAG, `[SYNC-DEBUG] copyPdfIfChanged: copying ${sourcePath.substring(sourcePath.length - 40)} -> ${temporaryPath.substring(temporaryPath.length - 60)}`)
      await fs.copyFile(sourcePath, temporaryPath)
      if (!await StorageService.filesMatchBySha256(sourcePath, temporaryPath, false, mirror)) {
        throw new Error(ServiceMsg.format('ss_temp_pdf_sha_mismatch'))
      }
      // Check the actual installation copy against the original receipt.
      // A replacement can match its own copy even on coarse timestamps.
      if ((expectedDigest && await StorageService.sha256File(temporaryPath, true) !== expectedDigest) ||
        (recovery && !await StorageService.verifiedRecoveryCopy(recovery, temporaryPath))) {
        throw new Error('Retained PDF changed before publication')
      }
      if (wrapper && !StorageService.wrapperAvailable(wrapper)) throw new Error('Storage folder changed')
      if (StorageService.attachmentPathExists(targetPath, !allowReplacement)) {
        if (!allowReplacement) throw new Error('PDF destination is already occupied')
        backupPath = StorageService.uniqueMigrationPath(targetPath, '.citeora-replaced-')
        fs.moveFileSync(targetPath, backupPath)
      }
      try {
        if (recovery || (!allowReplacement && wrapper)) fs.moveFileSync(temporaryPath, targetPath, 1)
        else fs.moveFileSync(temporaryPath, targetPath)
        temporaryPath = ''
      } catch (moveErr) {
        if (recovery || (!allowReplacement && wrapper)) throw moveErr as Error
        // moveFileSync may fail with Permission denied on some external
        // storage providers even when copyFile succeeds.  Fall back to
        // copy + unlink.
        hilog.warn(DOMAIN, TAG,
          `copyPdfIfChanged: moveFileSync failed (${(moveErr as Error).message}), trying copyFile fallback`)
        try {
          if (!allowReplacement && StorageService.attachmentPathExists(targetPath, true)) throw moveErr as Error
          fs.copyFileSync(temporaryPath, targetPath)
          StorageService.removeFileIfExists(temporaryPath)
          temporaryPath = ''
        } catch (copyErr) {
          if (backupPath.length > 0 && fs.accessSync(backupPath)) {
            try {
              fs.copyFileSync(backupPath, targetPath)
            } catch (_restoreCopyErr) {
              // Best-effort restore; the backup may also be unmovable.
            }
            backupPath = ''
          }
          throw new Error(ServiceMsg.format('ss_publish_pdf_failed', [(moveErr as Error).message]))
        }
      }
      // No yield between installing our own file and recording ownership.
      // A failure before the move never grants rights to a competing file.
      if (onInstalled && !onInstalled()) {
        // The name can already refer to an external edit. Leave the file
        // for the next verified retry instead of unlinking it by name.
        return false
      }
      if (!await StorageService.filesMatchBySha256(sourcePath, targetPath, false, mirror)) {
        throw new Error(ServiceMsg.format('ss_target_pdf_sha_mismatch'))
      }
      if (backupPath.length > 0 && !StorageService.removeFileIfExists(backupPath)) {
        hilog.warn(DOMAIN, TAG, `Could not remove replaced PDF backup ${backupPath}`)
      }
      backupPath = ''
      return true
    } catch (e) {
      StorageService.removeFileIfExists(temporaryPath)
      if (backupPath.length > 0) {
        StorageService.removeFileIfExists(targetPath)
        try {
          if (fs.accessSync(backupPath)) fs.moveFileSync(backupPath, targetPath)
        } catch (restoreError) {
          hilog.error(DOMAIN, TAG,
            `copyPdfIfChanged restore failed: ${(restoreError as Error).message}`)
        }
      }
      hilog.error(DOMAIN, TAG, `copyPdfIfChanged failed: ${(e as Error).message}`)
      return false
    }
  }

  /** Compare large files without putting their contents on the ArkTS heap. */
  static async filesMatchBySha256(firstPath: string, secondPath: string,
    confirmBytes: boolean = false, freshMirror: boolean = false, failOnReadError: boolean = false): Promise<boolean> {
    try {
      const firstStat: fs.Stat = fs.statSync(firstPath)
      const secondStat: fs.Stat = fs.statSync(secondPath)
      if (firstStat.size <= 0 || firstStat.size !== secondStat.size) return false
      if (freshMirror) {
        const first: string = await StorageService.mirrorDigest(firstPath)
        const second: string = await StorageService.mirrorDigest(secondPath)
        // Reopen the source after the peer read. Some providers keep the
        // inode, size and timestamps unchanged across an in-place edit.
        // An unstable pair is not permission to overwrite a destination.
        if (await StorageService.mirrorDigest(firstPath) !== first ||
          !StorageService.sameCleanupFile(firstPath, firstStat) ||
          !StorageService.sameCleanupFile(secondPath, secondStat)) throw new Error('Mirror changed during verification')
        return first === second && (!confirmBytes ||
          StorageService.equalBoundedCopies(firstPath, secondPath, firstStat.size))
      }
      const firstHash: string = await StorageService.sha256File(firstPath)
      const secondHash: string = await StorageService.sha256File(secondPath)
      return firstHash === secondHash && (!confirmBytes ||
        StorageService.equalBoundedCopies(firstPath, secondPath, firstStat.size))
    } catch (e) {
      hilog.warn(DOMAIN, TAG, `SHA-256 comparison failed: ${(e as Error).message}`)
      if (failOnReadError) throw e as Error
      return false
    }
  }

  private static mirrorDigest(path: string): Promise<string> {
    return StorageService.sha256File(path, true, '', false, false, { digestOnly: true })
  }

  // Hash disjoint revision segments. Matching every segment up to an old
  // EOF proves the entire prefix, independent of padding or later size edits.
  // Single-revision documents need no second pass unless an old offset matches.
  private static async revisionProof(path: string, entry: FileHashCacheEntry): Promise<string[]> {
    let file: fs.File | null = null
    try {
      file = fs.openSync(path, fs.OpenMode.READ_ONLY)
      const buffer: ArrayBuffer = new ArrayBuffer(1024 * 1024)
      const whole: AsyncHasher = Sha256Compat.createHasher()
      let segment: AsyncHasher = Sha256Compat.createHasher()
      const proof: string[] = []
      let offset: number = 0
      while (offset < entry.size) {
        const count: number = fs.readSync(file.fd, buffer)
        if (count <= 0) throw new Error('Incomplete PDF revision')
        const bytes: Uint8Array = new Uint8Array(buffer, 0, count)
        await whole.update(bytes)
        let from: number = 0
        while (proof.length < entry.revisionEnds.length) {
          const end: number = entry.revisionEnds[proof.length]
          const to: number = Math.min(count, end - offset)
          if (to > from) await segment.update(bytes.subarray(from, to))
          if (offset + to < end) break
          proof.push(end.toString() + ':' + await segment.digestHex())
          segment = Sha256Compat.createHasher()
          from = to
        }
        offset += count
        await StorageService.yieldToUi()
      }
      if (offset !== entry.size || fs.statSync(path).size !== entry.size ||
        await whole.digestHex() !== entry.sha256) throw new Error('PDF changed during revision check')
      return proof
    } catch (e) {
      throw new Error('Cannot verify PDF revisions: ' + (e as Error).message)
    } finally {
      try {
        if (file) fs.closeSync(file.fd)
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'PDF close failed: ' + (e as Error).message)
      }
    }
  }

  private static legacyCopyRow(row: Attachment, size: number, digest: string): string {
    if (!row.isPrimary || row.promotionDigest || !StorageService.isValidHexId(row.id) ||
      !Number.isSafeInteger(row.itemId) || row.itemId <= 0 || !Number.isSafeInteger(row.createdTime) ||
      row.createdTime <= 0 || !Number.isSafeInteger(size) || size <= 100 || row.fileSize !== size ||
      !/^[a-f0-9]{64}$/.test(digest)) return ''
    return 'row:' + row.itemId + ':' + row.id + ':' + row.createdTime
  }

  // Called only before registering a fresh local copy from a complete backup.
  // Re-read the installed bytes. Never put the relaxed scan in fileHashCache,
  // the revision history or promotionDigest, which can authorize replacement.
  static async preserveLegacyPdfCopy(row: Attachment, path: string, size: number, digest: string): Promise<boolean> {
    const identity: string = StorageService.legacyCopyRow(row, size, digest)
    if (!identity || !path || !StorageService.hasPdfEnvelope(path)) return false
    let stat: fs.Stat
    let file: fs.File | null = null
    const scan: PdfRevisionScanner = new PdfRevisionScanner()
    scan.legacyCopyOnly = true
    const hasher: AsyncHasher = Sha256Compat.createHasher()
    const buffer: ArrayBuffer = new ArrayBuffer(1024 * 1024)
    try {
      stat = fs.statSync(path)
      if (stat.size !== size) return false
      file = fs.openSync(path, fs.OpenMode.READ_ONLY)
      let offset: number = 0
      while (offset < size) {
        const count: number = fs.readSync(file.fd, buffer)
        if (count <= 0 || offset + count > size) return false
        const bytes: Uint8Array = new Uint8Array(buffer, 0, count)
        await scan.consumeBlock(bytes, offset)
        await scan.checkIndexes()
        await hasher.update(bytes)
        offset += count
        await StorageService.yieldToUi()
      }
      scan.endLine()
      await scan.checkIndexes()
      if (!scan.canPreserveLegacyCopy() || await hasher.digestHex() !== digest) return false
    } catch (e) {
      throw new Error('Cannot verify legacy PDF copy: ' + (e as Error).message)
    } finally {
      try {
        if (file) fs.closeSync(file.fd)
      } catch (e) {
        throw new Error('Cannot close legacy PDF copy: ' + (e as Error).message)
      }
    }
    let receipt: string = size + ':' + digest
    if (scan.ends.length > 1) {
      // The first revision of a linearized file can still be a valid PDF
      // after the last update is cut off and padded to its original size.
      const first: FileHashCacheEntry = new FileHashCacheEntry()
      first.size = size
      first.sha256 = digest
      first.revisionEnds = [scan.ends[0]]
      receipt += '\n' + (await StorageService.revisionProof(path, first))[0]
    }
    const key: string = 'legacy-copy:' + identity
    if (await DBHelper.queryAttachmentById(row.id, true) || await DBHelper.pdfRevisionEnds(identity) ||
      await DBHelper.pdfRevisionEnds(key) || !StorageService.sameCleanupFile(path, stat)) return false
    await DBHelper.pdfRevisionEnds(key, receipt)
    return true
  }

  // Only manual, complete backups may carry an unchanged preservation copy.
  // Once a normal revision has been confirmed, its history takes precedence.
  static async isPreservedLegacyPdfCopy(row: Attachment, path: string, size: number, digest: string): Promise<boolean> {
    const identity: string = StorageService.legacyCopyRow(row, size, digest)
    if (!identity || !path) return false
    const receipt: string = await DBHelper.pdfRevisionEnds('legacy-copy:' + identity)
    if (receipt.split('\n')[0] !== size + ':' + digest || await DBHelper.pdfRevisionEnds(identity)) return false
    try {
      return await StorageService.sha256File(path, true) === digest && fs.statSync(path).size === size
    } catch (_unavailable) {
      // A provider may withdraw the file between verification and export.
      return false
    }
  }

  static async forgetLegacyPdfCopy(row: Attachment, digest: string): Promise<void> {
    const identity: string = StorageService.legacyCopyRow(row, row.fileSize, digest)
    if (!identity) return
    const key: string = 'legacy-copy:' + identity
    const receipt: string = await DBHelper.pdfRevisionEnds(key)
    if (receipt.split('\n')[0] === row.fileSize + ':' + digest) await DBHelper.pdfRevisionEnds(key, '')
  }

  static async verifyPdfRevision(row: Attachment, path: string, size: number, digest: string,
    pending?: Map<Attachment, string>, operation: string = ''): Promise<boolean> {
    if (!row.isPrimary) return true
    let entry: FileHashCacheEntry | undefined = StorageService.fileHashCache.get(path)
    const pinned: string = row.promotionDigest ?? ''
    const shrinking: boolean = !!pinned && digest !== pinned && size < row.fileSize
    if (!entry) {
      if (await StorageService.sha256File(path, true) !== digest) return false
      entry = StorageService.fileHashCache.get(path)
    }
    if (!entry) return false
    if (entry.sha256 !== digest || entry.size !== size) return false
    const ends: number[] = entry.revisionEnds
    const identity: string = 'row:' + row.itemId + ':' + row.id + ':' + (row.createdTime ?? 0)
    const key: string = pinned || identity
    // Read the confirmation counter first. If another backup commits
    // between these reads, the writer will reject this stale preparation.
    const generation: string = pending ? await DBHelper.pdfRevisionEnds('generation:' + identity) : ''
    const history: string = await DBHelper.pdfRevisionEnds(key)
    if (entry.unfinishedRevision || ends.length > MAX_PDF_REVISIONS) return false
    if (!ends.length) return false
    // A preservation receipt can only reject a truncated candidate. It must
    // never stand in for a verified history, pin or cleanup authorization.
    if (!pinned && !history && (size < row.fileSize || ends.length === 1)) {
      const receipt: string = await DBHelper.pdfRevisionEnds('legacy-copy:' + identity)
      if (receipt && size < row.fileSize) return false
      const first: string = receipt.split('\n')[1] ?? ''
      if (first.startsWith(ends[0] + ':') && (await StorageService.revisionProof(path, entry))[0] === first) return false
    }
    const previous: string[] = history.split(',')
    let proof: string[] = []
    if (operation === 'repair' && !pinned && await DBHelper.pdfReaderProtected(row.itemId)) {
      if (!history || previous.length !== ends.length || !previous[0].includes(':')) return false
      if (ends.length === 1) return previous[0] === ends[0].toString() + ':' + digest
      return (await StorageService.revisionProof(path, entry)).join(',') === history
    }
    if (digest !== pinned) {
      if (shrinking && (!history || history === '*')) return false
      if (ends.length < previous.length &&
        previous[ends.length - 1].split(':')[0] === ends[ends.length - 1].toString()) {
        // Pre-upgrade history only recorded positions. Retain its protection
        // until the original bytes can be read and upgraded.
        if (!previous[0].includes(':')) return false
        proof = await StorageService.revisionProof(path, entry)
        if (proof.every((part: string, index: number): boolean => part === previous[index])) return false
      }
    }
    // A re-confirmation of A must invalidate a pending A -> B even if the
    // digest and size in the attachment table have not changed.
    if (pinned && pending && operation === 'backup') {
      pending.set(row, pinned + '\n' + digest + '\n' + generation)
    }
    if (pinned === digest && history.includes(':') && previous.length === ends.length) return true
    if (!pinned && !operation && !pending) return true
    if (ends.length > 1 && !proof.length) proof = await StorageService.revisionProof(path, entry)
    // Unpinned originals share a row key across edits. Equal byte positions
    // alone cannot distinguish the baseline of a deferred confirmation.
    const single: string = ends[0].toString() + (pinned || operation === 'pin' ? '' : ':' + digest)
    const next: string = ends.length === 1 ? single : proof.join(',')
    if (pinned || operation === 'pin') {
      if (digest !== pinned || history !== next) await DBHelper.pdfRevisionEnds(digest, next)
    } else if (history !== next || operation === 'backup') {
      // Preparation can be abandoned. Only the successful backup transaction
      // may replace the reference for an existing unpinned attachment.
      if (operation === 'new') await DBHelper.pdfRevisionEnds(key, next)
      // Carry the observed baseline into the writer transaction. The
      // attachment fields alone cannot distinguish same-size revisions.
      else if (pending) pending.set(row, history + '\n' + next + '\n' + generation)
    }
    return true
  }

  static async sha256File(path: string, fresh: boolean = false, compareAfterRead: string = '',
    requirePdf: boolean = false, registering: boolean = false, verification?: ImportVerification,
    onProgress?: (bytes: number, size: number) => void): Promise<string> {
    let file: fs.File | null = null
    try {
      const stat: fs.Stat = fs.statSync(path)
      // Some providers expose coarse timestamps. Re-read the actual bytes
      // at a commit boundary, even for an apparently unchanged file.
      if (fresh || compareAfterRead || requirePdf) StorageService.fileHashCache.delete(path)
      const cached: FileHashCacheEntry | undefined = StorageService.fileHashCache.get(path)
      if (cached !== undefined && cached.size === stat.size &&
        cached.modifiedTime === stat.mtime.toString() && cached.changedTime === stat.ctime.toString()) {
        onProgress?.(stat.size, stat.size)
        return cached.sha256
      }
      // An unlocked asynchronous hash may miss an in-place edit even with
      // a stable inode. Keep a bounded snapshot for the commit callback.
      const needsConfirmation: boolean = !!verification && registering &&
        stat.size > StorageService.maxPathOnlyCleanupBytes
      file = fs.openSync(path, fs.OpenMode.READ_ONLY)
      // Registration already knows the archive digest. Use the first
      // descriptor for the worker so a second, independent read can check
      // the public file after even an advisory lock has been released.
      if (needsConfirmation && verification?.expected && stat.ino && !requirePdf && !compareAfterRead &&
        StorageService.lockImportReader(file)) {
        const expected: string = verification.expected
        const matches: boolean = await taskpool.execute(verifyLockedImport, file.fd, stat.size, expected) as boolean
        if (!matches) throw new Error('Imported PDF changed during verification')
        verification.confirm = (): boolean => StorageService.confirmImportPath(path, stat, expected)
        onProgress?.(stat.size, stat.size)
        return expected
      }
      const snapshot: Uint8Array | undefined = needsConfirmation && stat.size <= 8 * 1024 * 1024 ?
        new Uint8Array(stat.size) : undefined
      // A ZIP has no PDF revision history. Hash all bytes and check the
      // public name, but never publish a digest-only result in the PDF cache.
      const digestOnly: boolean = fresh && !compareAfterRead && !requirePdf && !registering &&
        verification?.digestOnly === true && !verification.expected && !verification.confirm
      const revisions: PdfRevisionScanner | undefined = digestOnly ? undefined : new PdfRevisionScanner()
      const hasher: AsyncHasher = digestOnly ? StorageService.archiveHasher() : Sha256Compat.createHasher()
      const buffer: ArrayBuffer = new ArrayBuffer(1024 * 1024)
      let offset: number = 0
      let nextYield: number = Date.now() + 10
      while (true) {
        const readCount: number = fs.readSync(file.fd, buffer)
        if (readCount === 0) break
        if (readCount < 0 || readCount > buffer.byteLength || readCount > stat.size - offset) {
          throw new Error('Incomplete file hash')
        }
        const bytes: Uint8Array = new Uint8Array(buffer, 0, readCount)
        snapshot?.set(bytes, offset)
        if (revisions) {
          await revisions.consumeBlock(bytes, offset)
          await revisions.checkIndexes()
        }
        offset += readCount
        await hasher.update(bytes)
        onProgress?.(offset, stat.size)
        if (!digestOnly || Date.now() >= nextYield) {
          await StorageService.yieldToUi()
          nextYield = Date.now() + 10
        }
      }
      if (offset !== stat.size) throw new Error('Incomplete file hash')
      const value: string = await hasher.digestHex()
      if (!revisions) {
        if (!/^[a-f0-9]{64}$/.test(value) || !StorageService.sameCleanupFile(path, stat)) {
          throw new Error('File changed during verification')
        }
        return value
      }
      // Bound the in-memory index. The cache is only an optimization: clearing
      // it simply causes the next comparison to hash the file again.
      if (StorageService.fileHashCache.size >= 8192) {
        StorageService.fileHashCache.clear()
      }
      const entry: FileHashCacheEntry = new FileHashCacheEntry()
      revisions.endLine()
      await revisions.checkIndexes()
      // Publication needs a complete cross-reference chain, resolvable
      // catalog and page tree. A header and an EOF marker are insufficient.
      if (requirePdf && (revisions.incomplete() || !revisions.ends.length ||
        revisions.ends.length > MAX_PDF_REVISIONS || !StorageService.sameCleanupFile(path, stat))) {
        throw new Error('Invalid or changed PDF publication source')
      }
      // The digest loop yields even after consuming its last block. A
      // concurrent writer can change either file during that yield without
      // changing any visible timestamps. Reopen both before trusting the
      // digest for removal, keeping the large reads off the UI thread.
      if (compareAfterRead) {
        if (!await StorageService.confirmCleanupAfterHash(path, compareAfterRead, stat, value)) {
          throw new Error('PDF changed during duplicate cleanup')
        }
      }
      // A provider can expose nanosecond fields but only update them once
      // per clock tick. Reopen the public name on every new registration.
      if (registering) {
        // Some providers permit only one reader per path, including the
        // handle used internally by the native file hash operation.
        const first: fs.File = file
        file = null
        fs.closeSync(first.fd)
        const matches: boolean = stat.size <= StorageService.maxPathOnlyCleanupBytes ?
          StorageService.heldBytesMatch(path, stat.size, value) :
          await StorageService.verifyLargeImport(path, stat, value, snapshot, verification)
        if (!matches) throw new Error('Imported PDF changed during verification')
      }
      // Verify the path after the last asynchronous operation. A descriptor
      // can still read the old PDF after a same-size replacement by rename.
      if (fresh && !StorageService.sameCleanupFile(path, stat)) {
        throw new Error('PDF changed during verification')
      }
      entry.revisionEnds = revisions.ends
      entry.unfinishedRevision = revisions.incomplete()
      entry.size = stat.size
      entry.modifiedTime = stat.mtime.toString()
      entry.changedTime = stat.ctime.toString()
      entry.sha256 = value
      StorageService.fileHashCache.set(path, entry)
      return value
    } catch (e) {
      throw new Error(ServiceMsg.format('ss_sha_compute_failed', [(e as Error).message]))
    } finally {
      if (file !== null) {
        try {
          fs.closeSync(file.fd)
        } catch (_e) {
        }
      }
    }
  }

  // Run the same revision scanner in the task pool. Only the small index
  // crosses threads. A replacement during handoff invalidates the result.
  static async scanCloudSource(path: string): Promise<string> {
    let before: fs.Stat
    try {
      before = fs.statSync(path)
    } catch (error) {
      throw error as Error
    }
    const digest = await StorageService.sha256File(path, true)
    const entry = StorageService.fileHashCache.get(path)
    if (!entry || entry.sha256 !== digest || !StorageService.sameCleanupFile(path, before)) {
      throw new Error('Cloud PDF changed during scan')
    }
    return JSON.stringify(entry)
  }

  static adoptCloudScan(path: string, before: fs.Stat, scan: string): string {
    const entry: FileHashCacheEntry = JSON.parse(scan) as FileHashCacheEntry
    if (!entry || !/^[a-f0-9]{64}$/.test(entry.sha256) || entry.size !== before.size ||
      entry.modifiedTime !== String(before.mtime) || entry.changedTime !== String(before.ctime) ||
      typeof entry.unfinishedRevision !== 'boolean' || !Array.isArray(entry.revisionEnds) ||
      !StorageService.sameCleanupFile(path, before)) throw new Error('Cloud PDF changed during scan')
    if (StorageService.fileHashCache.size >= 8192) StorageService.fileHashCache.clear()
    StorageService.fileHashCache.set(path, entry)
    return entry.sha256
  }

  private static archiveHasher(): AsyncHasher {
    try {
      return new ArchiveFileHasher()
    } catch (_unavailable) {
      // Providers without HashStream still have the normal digest fallback.
      return Sha256Compat.createHasher()
    }
  }

  // The file lock protects the descriptor, but cannot prevent a rename over
  // its path. Reopen that name after the last await in the database callback.
  private static confirmImportPath(path: string, before: fs.Stat, expected: string,
    snapshot?: Uint8Array): boolean {
    try {
      if (!fs.lstatSync(path).isFile() || !StorageService.sameCleanupFile(path, before)) return false
      let matches: boolean
      if (snapshot) {
        const reader: fs.File = fs.openSync(path, fs.OpenMode.READ_ONLY)
        try {
          matches = StorageService.compareImportBytes(reader, snapshot)
        } finally {
          fs.closeSync(reader.fd)
        }
      } else {
        matches = StorageService.heldBytesMatch(path, before.size, expected)
      }
      return matches && fs.lstatSync(path).isFile() && StorageService.sameCleanupFile(path, before)
    } catch (_offline) {
      return false
    }
  }

  private static compareImportBytes(reader: fs.File, snapshot: Uint8Array): boolean {
    const buffer: ArrayBuffer = new ArrayBuffer(StorageService.cleanupBlockBytes)
    const bytes: Uint8Array = new Uint8Array(buffer)
    const words: Uint32Array = new Uint32Array(buffer)
    const original: Uint32Array = new Uint32Array(snapshot.buffer, 0, Math.floor(snapshot.length / 4))
    let offset: number = 0
    while (offset < snapshot.length) {
      let n: number
      try {
        n = fs.readSync(reader.fd, buffer)
      } catch (_interrupted) {
        return false
      }
      if (n <= 0 || n > buffer.byteLength || n > snapshot.length - offset) return false
      // Short reads can leave both the next offset and the tail unaligned.
      const count: number = offset % 4 === 0 ? Math.floor(n / 4) : 0
      for (let i: number = 0; i < count; i++) if (words[i] !== original[offset / 4 + i]) return false
      for (let i: number = count * 4; i < n; i++) if (bytes[i] !== snapshot[offset + i]) return false
      offset += n
    }
    return true
  }

  private static lockImportReader(reader: fs.File): boolean {
    if (typeof reader.tryLock !== 'function') return false
    try {
      reader.tryLock(false)
      return true
    } catch (error) {
      const code: number = (error as BusinessError).code
      // Unsupported locks permit a synchronous comparison. Conflicting
      // writers must still veto the registration.
      if (code === 13900020 || code === 13900031 || code === 13900043) return false
      throw error as Error
    }
  }

  private static async verifyLargeImport(path: string, before: fs.Stat, expected: string,
    snapshot?: Uint8Array, verification?: ImportVerification): Promise<boolean> {
    let watcher: fs.Watcher | undefined = undefined
    let watching: boolean = false
    let changed: boolean = false
    let reader: fs.File | null = null
    try {
      try {
        watcher = fs.createWatcher(path, 0x002 | 0x008 | 0x400 | 0x800, (): void => { changed = true })
        watcher.start()
        watching = true
      } catch (_unsupported) {
        // A provider may only support ordinary sequential reads.
      }
      // A native hash has no descriptor lock. A watcher can also notify
      // after the await returns. Verify the public name at commit in both
      // cases, and whenever a rename cannot be detected through the inode.
      if (verification) {
        verification.confirm = (): boolean => StorageService.confirmImportPath(path, before, expected, snapshot)
      }
      try {
        const digest: string = await fileHash.hash(path, 'sha256')
        return !changed && digest.toLowerCase() === expected
      } catch (_noNativeHash) {
        if (changed) return false
      }

      // Without an inode or notifications, a rename during the yield would
      // leave the verification handle reading an undetectably stale file.
      const yieldBeforeOpen: boolean = !watching && !before.ino
      if (yieldBeforeOpen) await StorageService.yieldToUi()
      reader = fs.openSync(path, fs.OpenMode.READ_ONLY)
      if (!watching) {
        // Avoid yielding after consuming any bytes of an unmonitored file.
        if (!yieldBeforeOpen) await StorageService.yieldToUi()
        if (StorageService.lockImportReader(reader)) {
          return await taskpool.execute(verifyLockedImport, reader.fd, before.size, expected) as boolean
        }
        // No further yield between reading the first and last blocks.
        if (before.ino && verification) verification.confirm = undefined
        if (snapshot) return StorageService.compareImportBytes(reader, snapshot)
      }
      const hash: SyncHasher = Sha256Compat.createSyncHasher()
      const buffer: ArrayBuffer = new ArrayBuffer(StorageService.cleanupBlockBytes)
      let total: number = 0
      let nextYield: number = StorageService.cleanupBlockBytes
      while (total < before.size) {
        const count: number = fs.readSync(reader.fd, buffer)
        if (count <= 0 || count > before.size - total || count > buffer.byteLength) return false
        hash.updateSync(new Uint8Array(buffer, 0, count))
        total += count
        if (watching && total < before.size && total >= nextYield) {
          await StorageService.yieldToUi()
          if (changed) return false
          nextYield = total + StorageService.cleanupBlockBytes
        }
      }
      return !changed && hash.digestHexSync() === expected
    } catch (_unavailable) {
      return false
    } finally {
      try {
        if (reader) fs.closeSync(reader.fd)
      } catch (_closeError) {
        hilog.warn(DOMAIN, TAG, 'Unable to close import verification reader')
      }
      try {
        watcher?.stop()
      } catch (_closed) {
        // The provider may already have closed the notification channel.
      }
    }
  }

  private static getManagedItemDirectories(rootUri: string, itemId: number = -1, strict: boolean = false,
    owners?: Map<string, number>): Array<string> {
    const indexed: Array<string> = DBHelper.queryExternalManagedPathsSync(rootUri, 'item', itemId, strict, owners)
    if (indexed.length > 0) return indexed
    if (itemId > 0) {
      // Older index rows may not contain item_id. Recover them from the
      // metadata marker instead of making an otherwise valid PDF unreachable.
      const knownOwners: Map<string, number> = new Map<string, number>()
      const allIndexed: Array<string> = DBHelper.queryExternalManagedPathsSync(rootUri, 'item', -1, strict, knownOwners)
      const rootPath: string = StorageService.uriToPath(rootUri)
      const recovered: Array<string> = []
      for (let i: number = 0; i < allIndexed.length; i++) {
        if ((knownOwners.get(allIndexed[i]) ?? 0) > 0) continue
        if (StorageService.managedDirectoryBelongsToItem(rootPath, allIndexed[i], itemId, strict)) {
          recovered.push(allIndexed[i])
        }
      }
      if (recovered.length > 0) return recovered
    }
    if (PreferencesUtil.getExternalViewRoot() !== rootUri) return []
    const legacy: Array<string> = PreferencesUtil.getExternalItemDirs()
    if (itemId < 0) return legacy
    const rootPath: string = StorageService.uriToPath(rootUri)
    const filtered: Array<string> = []
    for (let i: number = 0; i < legacy.length; i++) {
      if (StorageService.managedDirectoryBelongsToItem(rootPath, legacy[i], itemId, strict)) {
        filtered.push(legacy[i])
      }
    }
    return filtered
  }

  private static getManagedCollectionDirectories(rootUri: string): Array<string> {
    const indexed: Array<string> = DBHelper.queryExternalManagedPathsSync(rootUri, 'collection')
    if (indexed.length > 0) return indexed
    return PreferencesUtil.getExternalViewRoot() === rootUri ?
      PreferencesUtil.getExternalCollectionDirs() : []
  }

  // Migration is the last opportunity to account for busy mirrors at this
  // root. Never discard an incomplete index if a lookup or cleanup failed.
  private static migrationDirectories(root: string, owners: Map<string, number>): string[] {
    const active: string[] = StorageService.getManagedItemDirectories(root, -1, true, owners).slice()
    const retired: Map<string, number> = new Map<string, number>()
    const pending: string[] = DBHelper.queryExternalManagedPathsSync(root, 'retired', -1, true, retired)
    const seen: Set<string> = new Set<string>(active)
    for (let i: number = 0; i < pending.length; i++) {
      const path: string = pending[i]
      const id: number = retired.get(path) ?? 0
      if (id <= 0 || seen.has(path)) throw new Error('Unverified retired directory')
      owners.set(path, id)
      active.push(path)
    }
    return active
  }

  private static findManagedExternalAttachmentPath(attachment: Attachment, strict: boolean = false): string {
    const rootUri: string = StorageService.normalizeFolderUri(PreferencesUtil.getStorageUri())
    if (rootUri.length === 0 || PreferencesUtil.getExternalViewRoot() !== rootUri) {
      return ''
    }
    const itemDirs: Array<string> = StorageService.getManagedItemDirectories(rootUri, attachment.itemId, strict)
    return StorageService.findManagedAttachmentPathInDirectories(
      attachment, StorageService.uriToPath(rootUri), itemDirs, strict)
  }

  private static findManagedAttachmentPathInDirectories(
    attachment: Attachment,
    rootPath: string,
    itemDirs: Array<string>,
    strict: boolean = false
  ): string {
    let truncated: string = ''
    for (let i: number = 0; i < itemDirs.length; i++) {
      const relativePath: string = itemDirs[i]
      if (!StorageService.isSafeManagedRelativePath(relativePath)) {
        continue
      }
      if (!StorageService.matchesManagedAttachment(rootPath, relativePath, attachment, strict)) {
        continue
      }
      const candidate: string = rootPath + '/' + relativePath + '/' + attachment.fileName
      if (!StorageService.attachmentPathExists(candidate, strict)) continue
      if (itemDirs.length === 1) return candidate
      // A damaged category copy cannot authorize removing a healthy sibling.
      try {
        const size: number = fs.statSync(candidate).size
        if (size > 100 && (!(size < attachment.fileSize) || StorageService.hasPdfEnvelope(candidate))) return candidate
        if (!truncated) truncated = candidate
      } catch (e) {
        if (strict) throw e as Error
      }
    }
    return truncated
  }

  private static matchesManagedAttachment(root: string, relative: string, row: Attachment,
    strict: boolean = false, deleting: boolean = false): boolean {
    try {
      const marker: string = root + '/' + relative + '/' + METADATA_FILE
      // Only a confirmed missing marker enables the legacy name fallback.
      // A denied lookup must never be treated as an unmarked directory.
      if (!StorageService.attachmentPathExists(marker, true)) {
        return !deleting && (relative === row.id || relative.endsWith('/' + row.id))
      }
      const meta: ItemMetadataFile = JSON.parse(fs.readTextSync(marker)) as ItemMetadataFile
      if (!(row.itemId > 0) || meta.item?.id !== row.itemId) return false
      const files: Attachment[] = meta.attachments ?? []
      if (meta.attachment) files.push(meta.attachment)
      if (!deleting && !files.length && !meta.attachments) return true
      return files.some((file: Attachment): boolean =>
        file.itemId === row.itemId && file.id === row.id && file.fileName === row.fileName)
    } catch (e) {
      if (strict) throw e as Error
      return false
    }
  }

  private static managedDirectoryBelongsToItem(
    rootPath: string,
    relativePath: string,
    itemId: number,
    strict: boolean = false
  ): boolean {
    if (itemId <= 0) return false
    try {
      const metadataPath: string = rootPath + '/' + relativePath + '/' + METADATA_FILE
      if (!StorageService.attachmentPathExists(metadataPath, strict)) return false
      const metadata: ItemMetadataFile = JSON.parse(fs.readTextSync(metadataPath)) as ItemMetadataFile
      return metadata.item !== null && metadata.item.id === itemId
    } catch (_e) {
      if (strict) throw _e as Error
      return false
    }
  }

  private static readManagedDirectoryItemId(rootPath: string, relativePath: string): number {
    try {
      const metadataPath: string = rootPath + '/' + relativePath + '/' + METADATA_FILE
      if (!fs.accessSync(metadataPath)) return 0
      const metadata: ItemMetadataFile = JSON.parse(fs.readTextSync(metadataPath)) as ItemMetadataFile
      return metadata.item !== null ? metadata.item.id : 0
    } catch (_e) {
      return 0
    }
  }

  private static externalWrapperCollidesWithManagedItem(
    folderUri: string,
    wrapperName: string,
    attachment: Attachment
  ): boolean {
    const normalizedRoot: string = StorageService.normalizeFolderUri(folderUri)
    if (normalizedRoot.length === 0 || PreferencesUtil.getExternalViewRoot() !== normalizedRoot) return false
    const relativeDir: string = wrapperName + '/' + attachment.id
    try {
      const dir: string = StorageService.uriToPath(normalizedRoot) + '/' + relativeDir
      if (fs.accessSync(dir + '/' + METADATA_FILE)) return true
      if (!fs.accessSync(dir) && !fs.accessSync(dir + '/' + attachment.fileName)) return false
      return StorageService.getManagedItemDirectories(normalizedRoot, -1, true).indexOf(relativeDir) >= 0
    } catch (_unavailable) {
      return true
    }
  }

  // An interrupted publication may only have a retry index entry. Compare
  // against the still-owned staging file before rollback removes that proof.
  private static publicationDigest(dir: string, row: Attachment): string {
    try {
      const marker: string = dir + '/' + METADATA_FILE
      if (!StorageService.attachmentPathExists(marker, true) || fs.lstatSync(marker).isSymbolicLink()) return ''
      const meta: ItemMetadataFile = JSON.parse(fs.readTextSync(marker)) as ItemMetadataFile
      if (meta.item?.id !== row.itemId || !Array.isArray(meta.publicationCopies)) return ''
      const copy: PublicationCopy | undefined = meta.publicationCopies.find((entry: PublicationCopy): boolean =>
        entry.id === row.id && entry.fileName === row.fileName)
      return copy && /^[0-9a-f]{64}$/.test(copy.digest) ? copy.digest : ''
    } catch (_unavailable) {
      return ''
    }
  }

  private static async canResumePublication(dir: string, row: Attachment, source: string): Promise<boolean> {
    const digest: string = StorageService.publicationDigest(dir, row)
    const path: string = dir + '/' + row.fileName
    return !!digest && source !== path && await StorageService.sha256File(source, true) === digest &&
      await StorageService.sha256File(path, true) === digest
  }

  private static async removePublishedCopies(row: Attachment, context: common.UIAbilityContext, importedDigest: string = '',
    held?: Map<string, string>): Promise<boolean> {
    const rootUri: string = StorageService.normalizeFolderUri(PreferencesUtil.getStorageUri())
    if (!rootUri || !StorageService.isValidHexId(row.id) || !row.fileName ||
      /[\\/]/.test(row.fileName) || row.fileName === '.' || row.fileName === '..') return true
    const root: string = StorageService.uriToPath(rootUri)
    const source: string = root + '/' + INCOMING_DIR + '/' + row.id + '/' + row.fileName
    const staged: boolean = StorageService.legacyAttachmentExists(source, row, true)
    const expected: string = importedDigest || (staged ? await StorageService.sha256File(source, true) : '')
    if (importedDigest && staged && await StorageService.sha256File(source, true) !== importedDigest) return false
    const pending: string[] = DBHelper.queryExternalManagedPathsSync(rootUri, 'retired', row.itemId, true)
    // A supplement can be installed into an already active primary folder.
    // After that point an editor may change it before the last read finishes.
    const active: string[] = PreferencesUtil.getExternalViewRoot() === rootUri ?
      StorageService.getManagedItemDirectories(rootUri, row.itemId, true) : []
    for (let i: number = 0; expected && i < active.length; i++) {
      if (pending.indexOf(active[i]) < 0) pending.push(active[i])
    }
    for (let i: number = 0; i < pending.length; i++) {
      const rel: string = pending[i]
      if (!StorageService.isSafeManagedRelativePath(rel)) continue
      const dir: string = root + '/' + rel
      const target: string = dir + '/' + row.fileName
      if (target === source || !StorageService.attachmentPathExists(target, true)) continue
      const recorded: string = StorageService.publicationDigest(dir, row)
      const listed: boolean = StorageService.matchesManagedAttachment(root, rel, row, true, true)
      const witnessed: boolean = !!expected && expected === recorded &&
        StorageService.unpublishedCopies.get(target) === recorded
      if (!listed && !witnessed) {
        // After a restart a pending copy can have a matching manifest
        // without proof of who created it. Preserve its owner and staging
        // until the regular publication pass can reconcile both files.
        if (importedDigest && recorded === importedDigest) return false
        continue
      }
      try {
        if (fs.lstatSync(dir).isSymbolicLink() || fs.lstatSync(dir + '/' + METADATA_FILE).isSymbolicLink()) continue
        const stat: fs.Stat = fs.lstatSync(target)
        const digest: string = expected || recorded
        if (!stat.isFile() || !digest || digest !== await StorageService.sha256File(target, true)) {
          if (importedDigest && active.indexOf(rel) >= 0) return false
          continue
        }
        const now: fs.Stat = fs.lstatSync(target)
        if (!now.isFile() || now.size !== stat.size || now.mtime !== stat.mtime || now.ctime !== stat.ctime ||
          (listed ? !StorageService.matchesManagedAttachment(root, rel, row, true, true) :
            StorageService.unpublishedCopies.get(target) !== digest ||
            StorageService.publicationDigest(dir, row) !== digest) ||
          (!expected && StorageService.publicationDigest(dir, row) !== digest)) return false
        if (!StorageService.removeOrHoldFile(target, row, digest, context, held, !listed && witnessed)) return false
        StorageService.unpublishedCopies.delete(target)
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'Interrupted publication cleanup deferred: ' + (e as Error).message)
        return false
      }
    }
    return !!expected || StorageService.deleteManagedExternalAttachmentCopies(row)
  }

  /** Delete one PDF from every verified managed category mirror. */
  private static deleteManagedExternalAttachmentCopies(attachment: Attachment): boolean {
    const rootUri: string = StorageService.normalizeFolderUri(PreferencesUtil.getStorageUri())
    if (rootUri.length === 0 || PreferencesUtil.getExternalViewRoot() !== rootUri) {
      return true
    }
    const itemDirs: Array<string> = StorageService.getManagedItemDirectories(rootUri, attachment.itemId)
    const rootPath: string = StorageService.uriToPath(rootUri)
    let success: boolean = true
    for (let i: number = 0; i < itemDirs.length; i++) {
      const relativePath: string = itemDirs[i]
      if (!StorageService.isSafeManagedRelativePath(relativePath)) {
        continue
      }
      if (!StorageService.matchesManagedAttachment(rootPath, relativePath, attachment, false, true)) {
        continue
      }
      const candidate: string = rootPath + '/' + relativePath + '/' + attachment.fileName
      try {
        if (fs.accessSync(candidate)) {
          fs.unlinkSync(candidate)
        }
        if (fs.accessSync(candidate)) {
          success = false
        }
      } catch (e) {
        success = false
        hilog.warn(DOMAIN, TAG, `Failed to delete managed attachment ${candidate}: ${(e as Error).message}`)
      }
    }
    return success
  }

  /** Delete only recorded item directories whose metadata confirms ownership. */
  private static async deleteManagedExternalItemDirectories(itemId: number,
    context: common.UIAbilityContext): Promise<boolean> {
    const rootUri: string = StorageService.normalizeFolderUri(PreferencesUtil.getStorageUri())
    if (rootUri.length === 0 || PreferencesUtil.getExternalViewRoot() !== rootUri) {
      return true
    }
    const itemDirs: Array<string> = StorageService.getManagedItemDirectories(rootUri, itemId)
    const rootPath: string = StorageService.uriToPath(rootUri)
    let success: boolean = true
    for (let i: number = 0; i < itemDirs.length; i++) {
      const relativePath: string = itemDirs[i]
      if (!StorageService.isSafeManagedRelativePath(relativePath) ||
        !StorageService.managedDirectoryBelongsToItem(rootPath, relativePath, itemId)) {
        continue
      }
      if (!await StorageService.removeManagedMirror(rootPath, relativePath, context, itemId)) {
        success = false
      }
    }
    return success
  }

  private static writeMetadataFile(
    directoryPath: string,
    item: LiteratureItem,
    attachment: Attachment | null,
    attachments: Array<Attachment>,
    linkedCollections: Array<Collection>,
    tags: Array<Tag>,
    notes: Array<Note>
  ): boolean {
    if (!StorageService.ensureDirectory(directoryPath)) {
      return false
    }
    const metadata: ItemMetadataFile = new ItemMetadataFile()
    metadata.itemKey = StorageService.getItemFolderName(item, attachment)
    metadata.item = item
    metadata.attachment = attachment
    metadata.attachments = attachments
    metadata.collections = linkedCollections
    metadata.tags = tags
    metadata.notes = notes
    metadata.generatedAt = Date.now()
    return StorageService.publishMetadata(directoryPath, JSON.stringify(metadata, null, 2))
  }

  // The marker also proves directory ownership. Never unlink the live
  // marker first: even an import rollback needs that identity to find it.
  private static publishMetadata(directory: string, content: string, name: string = METADATA_FILE): boolean {
    const metadataPath: string = directory + '/' + name
    let pending: string = ''
    try {
      const path: string = StorageService.uniqueMigrationPath(metadataPath,
        '.citeora-pending-' + Math.random().toString(36).slice(2) + '-')
      const file: fs.File = fs.openSync(path, fs.OpenMode.WRITE_ONLY | fs.OpenMode.CREATE | fs.OpenMode.NOFOLLOW)
      pending = path
      try {
        fs.writeSync(file.fd, content)
      } finally {
        fs.closeSync(file)
      }
      if (fs.readTextSync(pending) !== content) return false
      fs.renameSync(pending, metadataPath)
      pending = ''
      return true
    } catch (e) {
      hilog.error(DOMAIN, TAG, `writeMetadataFile failed for ${metadataPath}: ${(e as Error).message}`)
      return false
    } finally {
      if (pending) StorageService.removeFileIfExists(pending)
    }
  }

  // A single-item publication cannot satisfy a queued full projection (or
  // another import). Share its lock, but let each caller run its own pass.
  static async syncImportedItem(context: common.UIAbilityContext, itemId: number): Promise<boolean> {
    while (StorageService.librarySyncPromise !== null) await StorageService.librarySyncPromise
    if (!Number.isSafeInteger(itemId) || itemId <= 0 || StorageService.isExternalStorage()) {
      return StorageService.syncLibraryStructure(context)
    }
    StorageService.publishingImport = true
    StorageService.librarySyncPromise = StorageService.publishPrivateImport(context, itemId)
    try {
      return await StorageService.librarySyncPromise
    } finally {
      StorageService.publishingImport = false
      StorageService.librarySyncPromise = null
    }
  }

  // Reject links, inaccessible paths and files in place of directories. A
  // missing suffix is safe to create in this private tree, in the same turn.
  private static importDirectory(root: string, relative: string): boolean {
    if (!StorageService.isSafeManagedRelativePath(relative)) throw new Error('Invalid import directory')
    let path = root
    for (const name of relative.split('/')) {
      path += '/' + name
      try {
        if (!fs.lstatSync(path).isDirectory()) throw new Error('Occupied import directory')
      } catch (e) {
        if ((e as BusinessError).code === 13900002) return false
        throw e as Error
      }
    }
    return true
  }

  private static importMarker(directory: string): string {
    const path = directory + '/' + METADATA_FILE
    try {
      if (!fs.lstatSync(path).isFile()) throw new Error('Invalid import marker')
      const content = fs.readTextSync(path)
      if (!content) throw new Error('Empty import marker')
      return content
    } catch (e) {
      if ((e as BusinessError).code === 13900002) return ''
      throw e as Error
    }
  }

  // Private Storage/ is authoritative. Only project a standard single PDF
  // or a metadata-only row. Restore, migration and irregular source layouts
  // still need the full planner and its recovery and revision checks.
  private static async publishPrivateImport(context: common.UIAbilityContext, itemId: number): Promise<boolean> {
    const root = context.filesDir
    const revision = StorageService.locationRevision
    const sameRoot = (): boolean => root === context.filesDir && revision === StorageService.locationRevision &&
      !StorageService.isExternalStorage() && StorageService.locationSwitch === null
    const full = (): Promise<boolean> => sameRoot() ? StorageService.runLibrarySyncLoop(context) : Promise.resolve(false)
    try {
      if (!root || !sameRoot()) return false
      if (StorageService.importDirectory(root, COLLECTIONS_DIR) ||
        !await StorageService.recoverHeldFiles(context, root)) return full()
      const unchanged = await DBHelper.migrationWriteGuard()
      if (!unchanged()) return full()
      const item = await DBHelper.queryActiveLiteratureItemById(itemId)
      if (!item || item.id !== itemId) return full()
      const rows = (await DBHelper.queryAttachmentsByItemIds([itemId])).get(itemId) ?? []
      const row = rows.length ? rows[0] : null
      if (row && (!row.fileName || /[\\/]/.test(row.fileName) || row.fileName === '.' || row.fileName === '..' ||
        row.fileName.toLowerCase() === METADATA_FILE || !StorageService.isSafeManagedRelativePath(row.id) ||
        /[\\/]/.test(row.id))) return false
      if (rows.length > 1 || (row && (!row.isPrimary || row.itemId !== itemId ||
        !StorageService.isValidHexId(row.id) ||
        row.relativePath !== STORAGE_DIR + '/' + row.id + '/' + row.fileName)) ||
        (item.filePath && item.filePath !== row?.relativePath)) return full()
      const groups = await DBHelper.queryAllCollections()
      const ids = (await DBHelper.queryCollectionIdsByArticleIds([itemId])).get(itemId) ?? []
      const linked: Collection[] = []
      for (const id of ids) {
        const group = groups.find((entry: Collection): boolean => entry.id === id)
        if (!group) return full()
        linked.push(group)
      }
      const tags = (await DBHelper.queryTagsByArticleIds([itemId])).get(itemId) ?? []
      const notes = (await DBHelper.queryNotesByArticleIds([itemId])).get(itemId) ?? []
      const retained = new Set<string>()
      const protectedPaths = await StorageService.protectedMirrors(context, retained)
      if (!sameRoot() || !unchanged() || (row && retained.has(row.id.toLowerCase()))) return full()
      const paths = StorageService.buildCollectionPathIndex(groups)
      const key = StorageService.getItemFolderName(item, row)
      const initialKey = StorageService.getItemFolderName(item, null)
      const parent = INTERNAL_LIBRARY_DIR + '/' + (paths.get(ids[0]) || '未分类')
      const target = parent + '/' + key
      const canonical = root + '/' + STORAGE_DIR + '/' + key
      const mirror = root + '/' + target
      const exists = StorageService.importDirectory(root, STORAGE_DIR + '/' + key)
      const current = exists ? StorageService.importMarker(canonical) : ''
      if (!current && exists && !row && fs.listFileSync(canonical).length) return false
      let priorKey = key
      let prior = current
      if (row && !prior && StorageService.importDirectory(root, STORAGE_DIR + '/' + initialKey)) {
        priorKey = initialKey
        prior = StorageService.importMarker(root + '/' + STORAGE_DIR + '/' + priorKey)
        if (!prior) return full()
      }
      let previous = ''
      let mirrorMarker = ''
      let existingCopy = ''
      if (prior) {
        const old = JSON.parse(prior) as ItemMetadataFile
        if (old.item?.id !== itemId || old.itemKey !== priorKey) return false
        if (old.schemaVersion !== 1 || !Array.isArray(old.collections) || !Array.isArray(old.attachments) ||
          old.attachments.length !== (priorKey === initialKey ? 0 : 1)) return full()
        if (priorKey !== initialKey && (!row || old.attachment?.id !== row.id ||
          old.attachments[0].id !== row.id || old.attachments[0].fileName !== row.fileName)) return full()
        const previousParent = old.collections.length ? paths.get(old.collections[0].id) : '未分类'
        if (!previousParent) return full()
        const relative = INTERNAL_LIBRARY_DIR + '/' + previousParent + '/' + priorKey
        previous = root + '/' + relative
        if (!StorageService.importDirectory(root, relative) || protectedPaths.has(previous.toLowerCase())) return full()
        mirrorMarker = StorageService.importMarker(previous)
        if (mirrorMarker !== prior && (mirrorMarker || priorKey !== key)) return false
        if (fs.listFileSync(previous).length !== (mirrorMarker ? 1 : 0) + old.attachments.length) return false
        if (priorKey === key && row) existingCopy = previous + '/' + row.fileName
      }
      if (protectedPaths.has(mirror.toLowerCase()) || protectedPaths.has(canonical.toLowerCase())) return full()
      if (previous !== mirror && StorageService.importDirectory(root, target)) {
        // An interrupted marker write can leave the sole, installed copy in
        // place. Reuse it only after fresh byte verification, never replace it.
        const entries = fs.listFileSync(mirror)
        if (previous && priorKey === key) return false
        if (entries.length) {
          if (!row || entries.length !== 1 || entries[0] !== row.fileName) return false
          existingCopy = mirror + '/' + row.fileName
        }
      }
      // Imported categories, including non-primary memberships, may be new.
      const parents = new Set<string>(['未分类'])
      paths.forEach((path: string): void => { parents.add(path) })
      let checked = 0
      for (const path of parents) {
        if (++checked % 50 === 0) {
          await StorageService.yieldToUi()
          if (!sameRoot() || !unchanged()) return full()
        }
        const relative = INTERNAL_LIBRARY_DIR + '/' + path
        if (relative === target || root + '/' + relative === previous) return false
        if (StorageService.importDirectory(root, relative)) {
          // A prior category projection unaccounted for by the canonical
          // marker must not silently become a stale second mirror.
          const candidate = root + '/' + relative + '/' + key
          if (candidate !== mirror && candidate !== previous && fs.accessSync(candidate)) {
            if (!StorageService.importDirectory(root, relative + '/' + key) ||
              !prior || StorageService.importMarker(candidate) !== prior) return false
            return full()
          }
        } else if (path !== '未分类' && !StorageService.ensureDirectory(root + '/' + relative)) {
          return false
        }
      }
      if (!StorageService.ensureDirectory(root + '/' + parent)) return false
      if (row) {
        const source = StorageService.resolveAttachmentPath(row, context, true)
        if (!source || source !== canonical + '/' + row.fileName) return full()
        const sourceStat = fs.lstatSync(source)
        if (!sourceStat.isFile()) return false
        if (sourceStat.size !== row.fileSize || sourceStat.size <= 100) return full()
        if (existingCopy) {
          if (!fs.lstatSync(existingCopy).isFile() ||
            !await StorageService.filesMatchBySha256(source, existingCopy, false, true, true)) return false
        } else {
          if (!StorageService.ensureDirectory(mirror) ||
            !await StorageService.copyPdfIfChanged(source, mirror + '/' + row.fileName, false)) return false
        }
        if (!sameRoot() || !StorageService.sameCleanupFile(source, sourceStat)) return false
      }
      if (!sameRoot() || !unchanged()) return full()
      // No further await between the ownership checks, relocation and the
      // two verified marker writes. Never recursively remove private folders.
      if ((exists && !StorageService.importDirectory(root, STORAGE_DIR + '/' + key)) ||
        StorageService.importMarker(canonical) !== current ||
        (previous && StorageService.importMarker(previous) !== mirrorMarker)) return false
      if (previous && previous !== mirror && priorKey === key) {
        if (StorageService.importDirectory(root, target) ||
          fs.listFileSync(previous).length !== 1 + rows.length) return false
        fs.renameSync(previous, mirror)
      }
      if (!StorageService.ensureDirectory(mirror) ||
        StorageService.importMarker(mirror) !== (priorKey === key ? mirrorMarker : '')) return false
      if (!StorageService.writeMetadataFile(canonical, item, row, rows, linked, tags, notes)) return false
      const metadata = fs.readTextSync(canonical + '/' + METADATA_FILE)
      if (!StorageService.publishMetadata(mirror, metadata)) {
        // Preserve the matching pair on a failed refresh so a later retry
        // can still validate ownership instead of seeing divergent markers.
        if (current && StorageService.importMarker(canonical) === metadata) {
          StorageService.publishMetadata(canonical, current)
        }
        return false
      }
      if (previous && priorKey !== key) {
        // A browser import can acquire a PDF after its metadata-only row.
        // Retire only that exact generated marker, never any other contents.
        if (StorageService.importMarker(previous) !== prior || fs.listFileSync(previous).length !== 1) return false
        fs.unlinkSync(previous + '/' + METADATA_FILE)
        StorageService.removeDirectoryIfEmpty(previous)
      }
      return true
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'Could not publish imported item: ' + (e as Error).message)
      return false
    }
  }

  /**
   * Rebuild the literature tree and refresh every metadata.json.
   * Sandbox mode keeps the private Storage/Collections layout. In external
   * mode, the user-selected folder contains category directories directly.
   * One category directory is the authoritative PDF location; additional
   * categories contain metadata.json references only, avoiding N full copies
   * of a large attachment.
   */
  static async syncLibraryStructure(context: common.UIAbilityContext,
    projectNotes?: (itemId: number, rows: Note[]) => Note[], publications?: Map<string, string>,
    restoringItemId: number = 0, restoreRoot: string = '', organization?: CloudOrganization,
    observe?: DirectoryObserver): Promise<boolean> {
    // An import with pending note deletions needs its own projection. An
    // ordinary pass already in progress cannot publish that future snapshot.
    while ((StorageService.publishingImport || observe || projectNotes || publications || organization || restoringItemId > 0) &&
      StorageService.librarySyncPromise !== null) {
      await StorageService.librarySyncPromise
    }
    if (StorageService.librarySyncPromise !== null) {
      StorageService.librarySyncRequested = true
      return await StorageService.librarySyncPromise
    }
    StorageService.librarySyncPromise = StorageService.runLibrarySyncLoop(context, projectNotes, publications,
      restoringItemId, restoreRoot, organization, observe)
    try {
      return await StorageService.librarySyncPromise
    } finally {
      StorageService.librarySyncPromise = null
    }
  }

  private static async runLibrarySyncLoop(context: common.UIAbilityContext,
    projectNotes?: (itemId: number, rows: Note[]) => Note[], publications?: Map<string, string>,
    restoringItemId: number = 0, restoreRoot: string = '', organization?: CloudOrganization,
    observe?: DirectoryObserver): Promise<boolean> {
    let success: boolean = true
    do {
      if (restoringItemId > 0 && restoreRoot !==
        (StorageService.isExternalStorage() ? StorageService.getStorageUri() : '')) return false
      StorageService.librarySyncRequested = false
      success = await StorageService.syncLibraryStructureOnce(context, projectNotes, publications, restoringItemId,
        organization, observe)
    } while (StorageService.librarySyncRequested)
    return success
  }

  // Keep the entire item together if a user file already occupies a planned
  // destination. Never treat a matching folder name as proof of ownership.
  private static async chooseExternalFolder(parent: string, name: string, itemId: number,
    rows: Attachment[], sources: string[], relativeParent: string, retired: Map<string, number>): Promise<string> {
    for (let attempt: number = 0; attempt < 100; attempt++) {
      const candidate: string = attempt === 0 ? name : name + ' [Citeora-' + itemId + '-' + attempt + ']'
      const dir: string = parent + '/' + candidate
      const marker: string = dir + '/' + METADATA_FILE
      try {
        if (fs.accessSync(dir) && !fs.lstatSync(dir).isDirectory()) continue
        const marked: boolean = StorageService.attachmentPathExists(marker, true)
        if (marked && (fs.lstatSync(marker).isSymbolicLink() ||
          !StorageService.managedDirectoryBelongsToItem(parent, candidate, itemId))) continue
        if (marked && retired.has(relativeParent + '/' + candidate)) {
          // Do not discard an old inventory that still lists other files.
          const previous: ItemMetadataFile = JSON.parse(fs.readTextSync(marker)) as ItemMetadataFile
          const files: Attachment[] = previous.attachments ?? []
          if (previous.attachment) files.push(previous.attachment)
          if (files.some((old: Attachment): boolean => !rows.some((row: Attachment): boolean =>
            row.id === old.id && row.fileName === old.fileName && row.itemId === old.itemId))) continue
        }
        let occupied: boolean = false
        for (let i: number = 0; i < rows.length; i++) {
          const path: string = dir + '/' + rows[i].fileName
          if (!StorageService.attachmentPathExists(path, true)) continue
          if (!fs.lstatSync(path).isFile() ||
            (!StorageService.matchesManagedAttachment(parent, candidate, rows[i], false, true) &&
            !await StorageService.canResumePublication(dir, rows[i], sources[i]))) {
            occupied = true
            break
          }
          if (sources[i] !== path) {
            // A confirmed edit requires a different destination. A read
            // error must stop this attempt, never allocate another copy.
            if (fs.statSync(path).size !== fs.statSync(sources[i]).size ||
              await StorageService.mirrorDigest(path) !== await StorageService.mirrorDigest(sources[i])) {
              occupied = true
              break
            }
          }
        }
        if (!occupied) return candidate
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'Cannot verify publication directory: ' + (e as Error).message)
        return ''
      }
    }
    return ''
  }

  private static async publishItemMirror(parent: string, folder: string, rows: Attachment[],
    sources: string[], metadata: string, external: boolean, publications?: Map<string, string>,
    recoveries?: Map<string, RetainedDuplicate>, pinnedSources?: Map<string, string>,
    counter?: DirectoryCounter): Promise<boolean> {
    const dir: string = parent + '/' + folder
    try {
      if (!StorageService.ensureDirectory(dir)) return false
      // Preflight marker writes without claiming any missing name. Each
      // successful installation is then recoverable even if verification fails.
      const missing: Set<number> = new Set<number>()
      const copies: PublicationCopy[] = []
      let inventory: string = metadata
      const publishInventory = (): boolean => {
        const current: ItemMetadataFile = JSON.parse(metadata) as ItemMetadataFile
        current.publicationCopies = copies
        if (missing.size) {
          current.attachments = rows.filter((_row: Attachment, index: number): boolean => !missing.has(index))
          current.attachment = current.attachments.find((row: Attachment): boolean => row.isPrimary) ?? null
        }
        inventory = JSON.stringify(current, null, 2)
        return StorageService.publishMetadata(dir, inventory)
      }
      if (external) {
        const marker: string = dir + '/' + METADATA_FILE
        const before: string = StorageService.attachmentPathExists(marker, true) ? fs.readTextSync(marker) : ''
        for (let i: number = 0; i < rows.length; i++) {
          const target: string = dir + '/' + rows[i].fileName
          const recovery: RetainedDuplicate | undefined = recoveries?.get(rows[i].id)
          if (recovery && !await StorageService.verifiedRecoveryCopy(recovery, sources[i])) return false
          if (!StorageService.attachmentPathExists(target, true)) {
            StorageService.unpublishedCopies.delete(target)
            missing.add(i)
            copies.push({ id: rows[i].id, fileName: rows[i].fileName,
              digest: recovery?.digest ?? pinnedSources?.get(sources[i]) ?? await StorageService.mirrorDigest(sources[i]) })
          } else if (!StorageService.matchesManagedAttachment(parent, folder, rows[i], true, true) &&
            !await StorageService.canResumePublication(dir, rows[i], sources[i])) {
            return false
          }
        }
        if ((StorageService.attachmentPathExists(marker, true) ? fs.readTextSync(marker) : '') !== before) return false
        if (missing.size > 0 && !publishInventory()) return false
      }
      const installing: boolean = missing.size > 0
      for (let i: number = 0; i < rows.length; i++) {
        counter?.report(rows[i].fileName)
        const target: string = dir + '/' + rows[i].fileName
        if (missing.has(i)) {
          const previous: string = inventory
          const installed: boolean = await StorageService.copyPdfIfChanged(sources[i], target, false, (): boolean => {
            if (fs.readTextSync(dir + '/' + METADATA_FILE) !== inventory) return false
            if (publications) publications.set(sources[i], target)
            missing.delete(i)
            if (publishInventory()) return true
            const proof: string = StorageService.publicationDigest(dir, rows[i])
            if (proof) {
              if (StorageService.unpublishedCopies.size >= 1024) StorageService.unpublishedCopies.clear()
              StorageService.unpublishedCopies.set(target, proof)
            }
            return false
          }, '', recoveries?.get(rows[i].id), pinnedSources?.get(sources[i]) ?? '')
          if (!installed) {
            // Withdraw a newly recorded name if another writer actually
            // replaced its bytes. Preserve the retry record on read errors.
            if (!missing.has(i)) {
              const same: boolean = await StorageService.sha256File(sources[i], true) ===
                await StorageService.sha256File(target, true)
              const current: string = fs.readTextSync(dir + '/' + METADATA_FILE)
              if (!same && current === inventory) {
                missing.add(i)
                publishInventory()
              } else if (same && current === previous) {
                // Retry a transient second rename so rollback can identify
                // the installed file even if staging disappears afterwards.
                if (publishInventory()) StorageService.unpublishedCopies.delete(target)
              }
            }
            return false
          }
        } else if (external && sources[i] !== target) {
          // A prior interrupted publication is reusable only byte for byte.
          if (!await StorageService.filesMatchBySha256(sources[i], target, false, true)) return false
          const pinned: string = pinnedSources?.get(sources[i]) ?? ''
          if (pinned && await StorageService.sha256File(target, true) !== pinned) return false
        } else if (!await StorageService.copyPdfIfChanged(sources[i], target, !external)) return false
        counter?.report(rows[i].fileName, true)
      }
      const published: boolean = installing ? fs.readTextSync(dir + '/' + METADATA_FILE) === inventory :
        StorageService.publishMetadata(dir, metadata)
      if (external && published) {
        rows.forEach((row: Attachment): void => { StorageService.unpublishedCopies.delete(dir + '/' + row.fileName) })
      }
      return published
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'Mirror publication failed: ' + (e as Error).message)
      return false
    }
  }

  private static normalizedMigrationPath(path: string, foldCase: boolean = true): string {
    const physical: string = StorageService.uriToPath(path).replace(/\\/g, '/')
    const parts: string[] = []
    const segments: string[] = physical.split('/')
    for (let i: number = 0; i < segments.length; i++) {
      if (segments[i] === '..') parts.pop()
      else if (segments[i] && segments[i] !== '.') parts.push(segments[i])
    }
    const result: string = (physical.startsWith('/') ? '/' : '') + parts.join('/')
    return foldCase ? result.toLowerCase() : result
  }

  private static reservedMigrationNames(paths: Set<string>, directory: string, privateDir: boolean = false): Set<string> {
    const names: Set<string> = new Set<string>()
    const root: string = StorageService.normalizedMigrationPath(directory, false)
    paths.forEach((value: string): void => {
      const path: string = StorageService.normalizedMigrationPath(value, false)
      const split: number = path.lastIndexOf('/')
      // Old journals knew only Storage/HEXID/name. Preserve that name
      // conservatively when the original physical root was never recorded.
      if (path.startsWith('/')) {
        if (path.startsWith(root + '/')) {
          const name: string = path.substring(root.length + 1).split('/')[0]
          names.add(privateDir ? name : name.toLowerCase())
        }
      } else {
        // A relative journal still identifies the outer Storage directory.
        // A matching segment farther down belongs to that other owner.
        const parts: string[] = path.split('/')
        if (parts.length >= 3 && parts[0].toLowerCase() === STORAGE_DIR.toLowerCase() &&
          parts[1].toLowerCase() !== root.substring(root.lastIndexOf('/') + 1).toLowerCase()) return
        if (privateDir && parts.length > 3 && parts[0].toLowerCase() === STORAGE_DIR.toLowerCase()) {
          names.add('/' + parts[2].toLowerCase())
          return
        }
        // A leading slash cannot be a filename. It marks a legacy entry
        // for which we cannot assume case-sensitive storage.
        names.add((privateDir ? '/' : '') + path.substring(split + 1).toLowerCase())
      }
    })
    return names
  }

  private static reservedPrivateName(names: Set<string>, fileName: string): boolean {
    return names.has(fileName) || names.has('/' + fileName.toLowerCase())
  }

  // The old layout and a generated mirror can share a directory. Reserve
  // still-referenced files (including trash) and retained migration originals.
  private static async protectedMirrors(context: common.UIAbilityContext, retainedIds: Set<string>): Promise<Set<string>> {
    const protectedPaths: Set<string> = new Set<string>()
    const files: string[] = await DBHelper.protectedMigrationPaths()
    const base: string = context.filesDir.toLowerCase() + '/'
    for (let i: number = 0; i < files.length; i++) {
      const path: string = StorageService.uriToPath(files[i]).replace(/\\/g, '/')
      // Reuse the journal scan to find interrupted publications. This is
      // only a lookup hint; the cleanup pass verifies ownership and bytes.
      const key: string = StorageService.normalizedMigrationPath(path.startsWith('/') ? path : base + path)
      const saved: RegExpMatchArray | null = key.match(/\/([a-f0-9]{8})\/[^/]+\.citeora-recovery-\d+-\d+$/i)
      if (saved) retainedIds.add(saved[1])
      if (key.startsWith(base + INTERNAL_LIBRARY_DIR.toLowerCase() + '/') ||
        key.startsWith(base + COLLECTIONS_DIR.toLowerCase() + '/')) {
        protectedPaths.add(key)
        protectedPaths.add(key.substring(0, key.lastIndexOf('/')))
      }
    }
    return protectedPaths
  }

  private static async syncLibraryStructureOnce(context: common.UIAbilityContext,
    projectNotes?: (itemId: number, rows: Note[]) => Note[], publications?: Map<string, string>,
    restoringItemId: number = 0, organization?: CloudOrganization, observe?: DirectoryObserver): Promise<boolean> {
    const counter = observe ? new DirectoryCounter(observe) : undefined
    const isExternal: boolean = StorageService.isExternalStorage()
    const rootUri: string = isExternal ?
      StorageService.normalizeFolderUri(PreferencesUtil.getStorageUri()) : ''
    const rootPath: string = StorageService.getActiveRootPath(context)
    const revision: number = StorageService.locationRevision
    // Both source selection and cleanup consult the current preferences.
    // Never mix those paths with a projection planned for an earlier root.
    const sameRoot: () => boolean = (): boolean => revision === StorageService.locationRevision &&
      isExternal === StorageService.isExternalStorage() && (!isExternal ||
      (StorageService.externalPermissionHealthy &&
      rootUri === StorageService.normalizeFolderUri(PreferencesUtil.getStorageUri())))
    try {
      hilog.info(DOMAIN, TAG, `[SYNC-DEBUG] syncLibraryStructureOnce: isExternal=${isExternal}, rootUri='${rootUri.substring(0, 40)}...', rootPath='${rootPath.substring(0, 40)}...', permissionHealthy=${StorageService.externalPermissionHealthy}`)
      if (isExternal && (rootUri.length === 0 || rootPath.length === 0 ||
        !StorageService.externalPermissionHealthy)) {
        hilog.error(DOMAIN, TAG, `[SYNC-DEBUG] Early return FALSE: rootUri empty=${rootUri.length === 0}, rootPath empty=${rootPath.length === 0}, permissionHealthy=${StorageService.externalPermissionHealthy}`)
        return false
      }

      // An inaccessible rollback file must not roll back unrelated imports.
      // Keep old directory ownership and retry before the next projection.
      let recoverableErrors: boolean = !await StorageService.recoverHeldFiles(context, rootPath)
      let collections: Array<Collection> = await DBHelper.queryAllCollections()
      if (!sameRoot()) return false
      // Publish the same future snapshot as the guarded database commit.
      const planned = new Map<number, OrganizationLinkChange>()
      if (organization) {
        for (const link of organization.links) planned.set(link.item, link)
        if (organization.deleted?.size) {
          collections = collections.filter((row: Collection): boolean => !organization.deleted.has(row.id))
        }
        for (const row of collections) {
          const next = organization.moved.get(row.id)
          if (next) {
            row.name = next.name
            row.parentId = next.parentId
            row.sortOrder = next.sortOrder
          }
        }
      }
      const collectionById: Map<number, Collection> = new Map<number, Collection>()
      const externalCollectionPathById: Map<number, string> =
        StorageService.buildCollectionPathIndex(collections)
      const sandboxCollectionPathById: Map<number, string> = new Map<number, string>()
      for (let i: number = 0; i < collections.length; i++) {
        collectionById.set(collections[i].id, collections[i])
      }
      const oldOwners: Map<string, number> = new Map<string, number>()
      const oldManagedItemDirs: Array<string> = isExternal ?
        StorageService.getManagedItemDirectories(rootUri, -1, true, oldOwners).slice() : []
      const retiredOwners: Map<string, number> = new Map<string, number>()
      if (isExternal) {
        const retired: string[] = DBHelper.queryExternalManagedPathsSync(rootUri, 'retired', -1, true, retiredOwners)
        const active: Set<string> = new Set<string>(oldManagedItemDirs)
        for (let i: number = 0; i < retired.length; i++) {
          const path: string = retired[i]
          if (!active.has(path) && (retiredOwners.get(path) ?? 0) > 0) oldManagedItemDirs.push(path)
        }
      }
      const oldManagedCollectionDirs: Array<string> = isExternal ?
        StorageService.getManagedCollectionDirectories(rootUri) : []

      const retainedIds: Set<string> = new Set<string>()
      const protectedPaths: Set<string> = await StorageService.protectedMirrors(context, retainedIds)
      if (!sameRoot()) return false
      if (!isExternal) {
        const collectionsRoot: string = rootPath + '/' + INTERNAL_LIBRARY_DIR
        StorageService.removeDirectoryTree(collectionsRoot, protectedPaths)
        if (!StorageService.ensureDirectory(collectionsRoot)) {
          return false
        }
      }

      const managedCollectionDirs: Array<string> = []
      const managedCollectionDirSet: Set<string> = new Set<string>()
      const managedItemDirs: Array<string> = []
      const managedItemDirSet: Set<string> = new Set<string>()
      const itemIdByManagedDir: Map<string, number> = new Map<string, number>()
      const publishedDirsByItemId: Map<number, Array<string>> = new Map<number, Array<string>>()
      const publishedAttachmentIds: Set<string> = new Set<string>()
      const recoverableTrashAttachmentIds: Set<string> = new Set<string>()
      const alternateTrashCopies: Set<string> = new Set<string>()
      const recoveries: Map<string, RetainedDuplicate> = new Map<string, RetainedDuplicate>()
      const pinnedSources: Map<string, string> = new Map<string, string>()
      const wrapperConflicts: Set<string> = new Set<string>()
      const restores: Map<string, string> = new Map<string, string>()
      let transientCleanupSucceeded: boolean = true
      let processedItemCount: number = 0
      let processedTrashCount: number = 0
      if (collections.length) counter?.start('folders', collections.length)
      for (let i: number = 0; i < collections.length; i++) {
        const indexedExternalPath: string | undefined = externalCollectionPathById.get(collections[i].id)
        const externalCollectionPath: string = indexedExternalPath === undefined ? '' : indexedExternalPath
        const sandboxCollectionPath: string = INTERNAL_LIBRARY_DIR +
          (externalCollectionPath.length > 0 ? '/' + externalCollectionPath : '')
        sandboxCollectionPathById.set(collections[i].id, sandboxCollectionPath)
        const relativeCollectionDir: string = isExternal ? externalCollectionPath : sandboxCollectionPath
        const collectionDir: string = rootPath + '/' + relativeCollectionDir
        if (!StorageService.ensureDirectory(collectionDir)) {
          return false
        }
        counter?.report(collections[i].name, true)
        if (isExternal) {
          managedCollectionDirs.push(relativeCollectionDir)
          managedCollectionDirSet.add(relativeCollectionDir)
        }
        if ((i + 1) % 50 === 0) {
          await StorageService.yieldToUi()
        }
      }

      const unfiledRelativeDir: string = isExternal ? '未分类' : INTERNAL_LIBRARY_DIR + '/未分类'
      const unfiledRoot: string = rootPath + '/' + unfiledRelativeDir
      if (counter) await counter.files(false)
      const itemPageSize: number = 200
      let beforeDateAdded: number = 0
      let beforeItemId: number = 0
      let itemPage: Array<LiteratureItem> =
        await DBHelper.queryLiteratureItemsKeysetPage(beforeDateAdded, beforeItemId, itemPageSize)
      while (itemPage.length > 0) {
        const pageItemIds: Array<number> = []
        for (let pageIndex: number = 0; pageIndex < itemPage.length; pageIndex++) {
          pageItemIds.push(itemPage[pageIndex].id)
        }
        // Fetch all relations for this page in four bounded queries. This
        // replaces the former four-query-per-item N+1 pattern on large stores.
        const attachmentsByItem: Map<number, Array<Attachment>> =
          await DBHelper.queryAttachmentsByItemIds(pageItemIds)
        const collectionIdsByItem: Map<number, Array<number>> =
          await DBHelper.queryCollectionIdsByArticleIds(pageItemIds)
        const tagsByItem: Map<number, Array<Tag>> = await DBHelper.queryTagsByArticleIds(pageItemIds)
        const notesByItem: Map<number, Array<Note>> = await DBHelper.queryNotesByArticleIds(pageItemIds)
        for (let i: number = 0; i < itemPage.length; i++) {
        const item: LiteratureItem = itemPage[i]
        processedItemCount++
        let attachments: Array<Attachment> | undefined = attachmentsByItem.get(item.id)
        if (attachments === undefined) attachments = []
        let attachment: Attachment | null = null
        for (let j: number = 0; j < attachments.length; j++) {
          if (attachments[j].isPrimary) {
            attachment = attachments[j]
            break
          }
        }
        if (attachment === null && attachments.length > 0) attachment = attachments[0]
        let collectionIds: Array<number> | undefined = collectionIdsByItem.get(item.id)
        if (collectionIds === undefined) collectionIds = []
        let tags: Array<Tag> | undefined = tagsByItem.get(item.id)
        if (tags === undefined) tags = []
        const link = planned.get(item.id)
        if (link) {
          collectionIds = link.groups
          const current = tags
          tags = link.tags.map((name: string): Tag => {
            const tag = current.find((t: Tag): boolean => t.name === name) ?? new Tag()
            tag.name = name
            return tag
          })
        }
        let notes: Array<Note> | undefined = notesByItem.get(item.id)
        if (notes === undefined) notes = []
        if (projectNotes) notes = projectNotes(item.id, notes)
        const linkedCollections: Array<Collection> = []
        for (let j: number = 0; j < collectionIds.length; j++) {
          const linked: Collection | undefined = collectionById.get(collectionIds[j])
          if (linked !== undefined) {
            linkedCollections.push(linked)
          }
        }

        const itemFolderName: string = StorageService.getItemFolderName(item, attachment)
        const canonicalRoot: string = isExternal ? context.filesDir : rootPath
        const canonicalDir: string = canonicalRoot + '/' + STORAGE_DIR + '/' + itemFolderName
        const sourcePdfPaths: Array<string> = []
        let itemSourcesAvailable: boolean = true
        for (let j: number = 0; j < attachments.length; j++) {
          if (!sameRoot()) return false
          const sourcePath: string = await StorageService.publicationSource(attachments[j], context,
            recoveries, pinnedSources, wrapperConflicts, restoringItemId === item.id, restores)
          if (!sameRoot()) return false
          if (sourcePath.length === 0) {
            if (isExternal && (restoringItemId === item.id || await DBHelper.archiveHint(
              'pdfRestore:' + item.id + ':' + attachments[j].id))) transientCleanupSucceeded = false
            hilog.warn(DOMAIN, TAG,
              `syncLibraryStructure: missing source PDF for attachment ${attachments[j].id} ` +
              `(relativePath=${attachments[j].relativePath}, fileName=${attachments[j].fileName})`)
            recoverableErrors = true
            itemSourcesAvailable = false
            break
          }
          try {
            const sourceSize: number = fs.statSync(sourcePath).size
            if (sourceSize <= 100 || (sourceSize < attachments[j].fileSize && !StorageService.hasPdfEnvelope(sourcePath))) {
              recoverableErrors = true
              itemSourcesAvailable = false
              break
            }
            if (attachments[j].isPrimary && sourceSize !== attachments[j].fileSize &&
              !await StorageService.verifyPdfRevision(attachments[j], sourcePath, sourceSize,
                await StorageService.sha256File(sourcePath, true))) {
              recoverableErrors = true
              itemSourcesAvailable = false
              break
            }
            if (attachments[j].fileSize !== sourceSize) {
              attachments[j].fileSize = sourceSize
              await DBHelper.updateAttachmentFileSize(attachments[j].id, sourceSize)
            }
          } catch (e) {
            hilog.warn(DOMAIN, TAG,
              `syncLibraryStructure: unreadable source ${attachments[j].id}: ${(e as Error).message}`)
            recoverableErrors = true
            itemSourcesAvailable = false
            break
          }
          sourcePdfPaths.push(sourcePath)
        }
        // Notes and tags remain independently recoverable even when a PDF
        // cannot be rebuilt. Never publish or clean up unverified PDF bytes.
        if (!StorageService.writeMetadataFile(
          canonicalDir, item, attachment, attachments, linkedCollections, tags, notes)) {
          return false
        }
        if (!itemSourcesAvailable) {
          if (isExternal) {
            const retained: string[] = StorageService.getManagedItemDirectories(rootUri, item.id, true)
            for (let j: number = 0; j < retained.length; j++) {
              const path: string = retained[j]
              if (!StorageService.isSafeManagedRelativePath(path) ||
                !StorageService.managedDirectoryBelongsToItem(rootPath, path, item.id, true)) continue
              // A missing source cannot grant ownership of a same-name user
              // file. Keep the existing mirror's attachment inventory intact.
              const dir: string = rootPath + '/' + path
              const previous: ItemMetadataFile =
                JSON.parse(fs.readTextSync(dir + '/' + METADATA_FILE)) as ItemMetadataFile
              if (previous.item?.id !== item.id) continue
              previous.item = item
              previous.collections = linkedCollections
              previous.tags = tags
              previous.notes = notes
              previous.generatedAt = Date.now()
              if (!StorageService.publishMetadata(dir, JSON.stringify(previous, null, 2))) return false
            }
          }
          if (processedItemCount % 20 === 0) {
            await StorageService.yieldToUi()
          }
          continue
        }
        const canonicalMetadata: string = fs.readTextSync(canonicalDir + '/' + METADATA_FILE)

        const targetCollectionDirs: Array<string> = []
        const targetRelativeDirs: Array<string> = []
        if (linkedCollections.length === 0) {
          targetCollectionDirs.push(unfiledRoot)
          targetRelativeDirs.push(unfiledRelativeDir)
          if (isExternal && !managedCollectionDirSet.has(unfiledRelativeDir)) {
            managedCollectionDirs.push(unfiledRelativeDir)
            managedCollectionDirSet.add(unfiledRelativeDir)
          }
        } else {
          // One physical location per item, matching OneDrive-style MOVE
          // semantics. All category memberships remain in metadata/the DB;
          // the first stable collection id is the primary filesystem path.
          let relativeCollectionDir: string | undefined = isExternal ?
            externalCollectionPathById.get(linkedCollections[0].id) :
            sandboxCollectionPathById.get(linkedCollections[0].id)
          if (relativeCollectionDir === undefined) relativeCollectionDir = unfiledRelativeDir
          targetCollectionDirs.push(rootPath + '/' + relativeCollectionDir)
          targetRelativeDirs.push(relativeCollectionDir)
        }

        for (let j: number = 0; j < targetCollectionDirs.length; j++) {
          let folder: string = isExternal ? await StorageService.chooseExternalFolder(
            targetCollectionDirs[j], itemFolderName, item.id, attachments, sourcePdfPaths, targetRelativeDirs[j],
            retiredOwners) : itemFolderName
          let suffix: number = 0
          while (!isExternal && protectedPaths.has((targetCollectionDirs[j] + '/' + folder).toLowerCase())) {
            folder = itemFolderName + '-' + (++suffix).toString()
          }
          if (!folder) return false
          const relativeItemDir: string = targetRelativeDirs[j] + '/' + folder
          if (isExternal && attachments.length > 0 && !oldOwners.has(relativeItemDir) &&
            !retiredOwners.has(relativeItemDir)) {
            await DBHelper.trackExternalPublication(rootUri, relativeItemDir, item.id)
          }
          if (!sameRoot() || !await StorageService.publishItemMirror(targetCollectionDirs[j], folder, attachments,
            sourcePdfPaths, canonicalMetadata, isExternal, publications, recoveries, pinnedSources, counter) ||
            !sameRoot()) return false
          if (isExternal) {
            if (!managedItemDirSet.has(relativeItemDir)) {
              managedItemDirs.push(relativeItemDir)
              managedItemDirSet.add(relativeItemDir)
            }
            itemIdByManagedDir.set(relativeItemDir, item.id)
            let publishedDirs: Array<string> | undefined = publishedDirsByItemId.get(item.id)
            if (publishedDirs === undefined) {
              publishedDirs = []
              publishedDirsByItemId.set(item.id, publishedDirs)
            }
            publishedDirs.push(relativeItemDir)
          }
        }
        if (isExternal) {
          for (let j: number = 0; j < attachments.length; j++) {
            publishedAttachmentIds.add(attachments[j].id)
          }
        }
        if (processedItemCount % 20 === 0) {
          await StorageService.yieldToUi()
        }
        }
        const lastItem: LiteratureItem = itemPage[itemPage.length - 1]
        beforeDateAdded = lastItem.dateAdded
        beforeItemId = lastItem.id
        itemPage = await DBHelper.queryLiteratureItemsKeysetPage(
          beforeDateAdded, beforeItemId, itemPageSize)
      }
      if (isExternal) {
        // Trashed PDFs must remain recoverable without creating a private
        // sandbox exception. Older private trash copies are migrated here.
        let trashOffset: number = 0
        let trashPage: Array<LiteratureItem> =
          await DBHelper.queryTrashedLiteratureItemsPage(trashOffset, itemPageSize)
        if (counter && trashPage.length) await counter.files(true)
        while (trashPage.length > 0) {
          for (let i: number = 0; i < trashPage.length; i++) {
          processedTrashCount++
          const attachments: Array<Attachment> =
            await DBHelper.queryAttachmentsByItemId(trashPage[i].id)
          for (let j: number = 0; j < attachments.length; j++) {
            if (!sameRoot()) return false
            counter?.report(attachments[j].fileName)
            const original: string = rootPath + '/' + TRASH_DIR + '/' + attachments[j].id + '/' + attachments[j].fileName
            if (StorageService.attachmentPathExists(original, true) && fs.statSync(original).size > 0) {
              await DBHelper.recordTrashFallback(attachments[j])
              if (!sameRoot()) return false
            }
            const sourcePath: string = await StorageService.publicationSource(attachments[j], context,
              recoveries, pinnedSources, wrapperConflicts, true)
            if (!sameRoot()) return false
            if (sourcePath.length === 0) {
              hilog.warn(DOMAIN, TAG,
                `syncLibraryStructure: missing trashed attachment ${attachments[j].id}`)
              recoverableErrors = true
              continue
            }
            const sourceSize: number = fs.statSync(sourcePath).size
            if (sourceSize <= 100 || (sourceSize < attachments[j].fileSize && !StorageService.hasPdfEnvelope(sourcePath))) {
              recoverableErrors = true
              continue
            }
            let trashDir: string = rootPath + '/' + TRASH_DIR + '/' + attachments[j].id
            const recovery: RetainedDuplicate | undefined = recoveries.get(attachments[j].id)
            const target: string = trashDir + '/' + attachments[j].fileName
            // A zero-byte file can belong to another writer. Keep its name
            // and install the verified PDF in an available fallback wrapper.
            if (StorageService.attachmentPathExists(target, true) && fs.statSync(target).size === 0) {
              if (!fs.lstatSync(target).isFile() || !StorageService.wrapperAvailable(trashDir, true)) return false
              trashDir = StorageService.alternateTrashDirectory(rootPath, rootUri, attachments[j], sourcePath)
              if (!trashDir) return false
              alternateTrashCopies.add(attachments[j].id)
            }
            if (!StorageService.ensureDirectory(trashDir) ||
              !await StorageService.copyPdfIfChanged(
                sourcePath, trashDir + '/' + attachments[j].fileName,
                false, undefined, trashDir, recovery,
                pinnedSources.get(sourcePath) ?? '')) return false
            const trashSize: number = fs.statSync(trashDir + '/' + attachments[j].fileName).size
            if (trashSize !== sourceSize) return false
            if (attachments[j].isPrimary && trashSize !== attachments[j].fileSize &&
              !await StorageService.verifyPdfRevision(attachments[j], sourcePath, trashSize,
                await StorageService.sha256File(sourcePath, true))) return false
            if (attachments[j].fileSize !== trashSize) {
              attachments[j].fileSize = trashSize
              await DBHelper.updateAttachmentFileSize(attachments[j].id, trashSize)
            }
            if (alternateTrashCopies.has(attachments[j].id)) {
              const alternate: string = trashDir + '/' + attachments[j].fileName
              const digest: string = await StorageService.sha256File(alternate, true)
              if (!digest || !sameRoot() || digest !== await StorageService.sha256File(sourcePath, true) ||
                !sameRoot() || fs.statSync(target).size !== 0) return false
              await DBHelper.recordTrashFallback(attachments[j], alternate, digest, true)
            } else if (original !== sourcePath) {
              await DBHelper.recordTrashFallback(attachments[j])
            }
            recoverableTrashAttachmentIds.add(attachments[j].id)
            counter?.report(attachments[j].fileName, true)
          }
          if (processedTrashCount % 20 === 0) {
            await StorageService.yieldToUi()
          }
          }
          trashOffset += trashPage.length
          trashPage = await DBHelper.queryTrashedLiteratureItemsPage(trashOffset, itemPageSize)
        }
      }
      if (isExternal) {
        const staleItemDirs: Array<string> = []
        const staleCollectionDirs: Array<string> = []
        const pendingCleanup: Map<string, number> = new Map<string, number>()
        for (let i: number = 0; i < oldManagedItemDirs.length; i++) {
          const old: string = oldManagedItemDirs[i]
          if (managedItemDirSet.has(old) || !StorageService.isSafeManagedRelativePath(old)) continue
          const expected: number = oldOwners.get(old) ?? retiredOwners.get(old) ?? 0
          const id: number = StorageService.readManagedDirectoryItemId(rootPath, old)
          if (id <= 0) {
            if (recoverableErrors && oldOwners.has(old) && !publishedDirsByItemId.has(expected)) {
              managedItemDirs.push(old)
              managedItemDirSet.add(old)
              itemIdByManagedDir.set(old, expected)
              continue
            }
            // Drop successfully removed mirrors, but keep unreadable ones for retry.
            if (expected > 0) {
              try {
                if (StorageService.attachmentPathExists(rootPath + '/' + old + '/' + METADATA_FILE, true)) {
                  pendingCleanup.set(old, expected)
                }
              } catch (_busy) {
                pendingCleanup.set(old, expected)
              }
            }
            continue
          }
          if (expected > 0 && id !== expected) continue
          const current: string[] | undefined = publishedDirsByItemId.get(id)
          if (recoverableErrors && !current) {
            if (retiredOwners.has(old)) {
              pendingCleanup.set(old, id)
            } else {
              managedItemDirs.push(old)
              managedItemDirSet.add(old)
              itemIdByManagedDir.set(old, id)
            }
            continue
          }
          pendingCleanup.set(old, id)
          if (current && current.length > 0) {
            // Retain the old inventory. A locked obsolete marker must not
            // prevent a verified replacement from becoming authoritative.
            try {
              const previous: ItemMetadataFile =
                JSON.parse(fs.readTextSync(rootPath + '/' + old + '/' + METADATA_FILE)) as ItemMetadataFile
              const latest: ItemMetadataFile =
                JSON.parse(fs.readTextSync(rootPath + '/' + current[0] + '/' + METADATA_FILE)) as ItemMetadataFile
              if (previous.item.id !== id || latest.item.id !== id) continue
              if (JSON.stringify(previous.notes) !== JSON.stringify(latest.notes)) {
                previous.notes = latest.notes
                previous.generatedAt = latest.generatedAt
                if (!StorageService.publishMetadata(rootPath + '/' + old, JSON.stringify(previous, null, 2))) continue
              }
            } catch (_busy) {
              hilog.warn(DOMAIN, TAG, 'Old metadata refresh deferred')
              continue
            }
          }
          staleItemDirs.push(old)
        }
        if (recoverableErrors) {
          for (let i: number = 0; i < oldManagedCollectionDirs.length; i++) {
            if (!managedCollectionDirSet.has(oldManagedCollectionDirs[i])) {
              managedCollectionDirs.push(oldManagedCollectionDirs[i])
              managedCollectionDirSet.add(oldManagedCollectionDirs[i])
            }
          }
        }
        for (let i: number = 0; i < oldManagedCollectionDirs.length; i++) {
          if (!managedCollectionDirSet.has(oldManagedCollectionDirs[i])) {
            staleCollectionDirs.push(oldManagedCollectionDirs[i])
          }
        }
        let verifyAfterId: string = ''
        if (publishedAttachmentIds.size) counter?.start('verify', publishedAttachmentIds.size)
        let verifyPage: Array<Attachment> =
          await DBHelper.queryAllAttachmentsAfterId(verifyAfterId, itemPageSize)
        while (verifyPage.length > 0) {
          for (let i: number = 0; i < verifyPage.length; i++) {
            const published: Attachment = verifyPage[i]
            if (!publishedAttachmentIds.has(published.id)) continue
            counter?.report(published.fileName)
            let itemDirs: Array<string> | undefined = publishedDirsByItemId.get(published.itemId)
            if (itemDirs === undefined) itemDirs = []
            const externalPath: string = StorageService.findManagedAttachmentPathInDirectories(
              published, rootPath, itemDirs)
            if (externalPath.length === 0) return false
            try {
              if (fs.statSync(externalPath).size !== published.fileSize) return false
              counter?.report(published.fileName, true)
            } catch (_e) {
              return false
            }
          }
          verifyAfterId = verifyPage[verifyPage.length - 1].id
          verifyPage = await DBHelper.queryAllAttachmentsAfterId(verifyAfterId, itemPageSize)
          await StorageService.yieldToUi()
        }
        // Persist and verify the new path index before removing any fallback
        // source. If preferences are not ready, staging/private PDFs remain.
        if (!sameRoot()) return false
        await DBHelper.replaceExternalManagedPaths(
          rootUri, managedCollectionDirs, managedItemDirs, itemIdByManagedDir, pendingCleanup)
        if (!sameRoot()) return false
        // Preferences is limited to 8192 characters per value. Keep only a
        // bounded compatibility copy; the database is authoritative.
        await PreferencesUtil.setExternalManagedPathsAndWait(rootUri, [], [])
        const persistedCollectionDirs: Array<string> =
          DBHelper.queryExternalManagedPathsSync(rootUri, 'collection')
        const persistedItemDirs: Array<string> = DBHelper.queryExternalManagedPathsSync(rootUri, 'item')
        if (PreferencesUtil.getExternalViewRoot() !== rootUri ||
          persistedCollectionDirs.length !== managedCollectionDirs.length ||
          persistedItemDirs.length !== managedItemDirs.length) {
          hilog.error(DOMAIN, TAG, 'External managed-path index could not be persisted')
          return false
        }
        // Only after every category copy is verified may transient PDF copies
        // be removed. The private canonical directory keeps metadata.json.
        let cleanupAfterId: string = ''
        const cleanupTotal: number = publishedAttachmentIds.size + recoverableTrashAttachmentIds.size
        if (cleanupTotal) counter?.start('cleanup', cleanupTotal)
        let cleanupPage: Array<Attachment> =
          await DBHelper.queryAllAttachmentsAfterId(cleanupAfterId, itemPageSize)
        while (cleanupPage.length > 0) {
          for (let i: number = 0; i < cleanupPage.length; i++) {
            const attachment: Attachment = cleanupPage[i]
            if (!sameRoot()) return false
            const tracked: boolean = publishedAttachmentIds.has(attachment.id) ||
              recoverableTrashAttachmentIds.has(attachment.id)
            if (tracked) counter?.report(attachment.fileName)
            let recovery: RetainedDuplicate | undefined = recoveries.get(attachment.id)
            let committedDigest: string = recovery?.digest ?? ''
            if (!recovery && retainedIds.has(attachment.id.toLowerCase()) &&
              (publishedAttachmentIds.has(attachment.id) || recoverableTrashAttachmentIds.has(attachment.id))) {
              // If the previous directory commit failed after installation,
              // lookup already sees the managed PDF instead of its source.
              const receipts: RetainedDuplicate[] = await StorageService.retainedExternalCopies(attachment, rootUri, true)
              const saved: RetainedDuplicate[] = []
              for (const receipt of receipts) {
                if (StorageService.attachmentPathExists(receipt.path, true)) {
                  saved.push(receipt)
                } else if (await StorageService.releaseMissingRecovery(receipt, rootUri)) {
                  committedDigest = receipt.digest
                }
              }
              if (saved.length === 1 && saved[0].digest &&
                (!attachment.promotionDigest || attachment.promotionDigest === saved[0].digest)) {
                const managed: string = StorageService.findManagedExternalAttachmentPath(attachment, true)
                if (managed && await StorageService.verifiedRecoveryCopy(saved[0], managed)) {
                  recovery = saved[0]
                  committedDigest = saved[0].digest
                }
              }
            }
            if (!sameRoot()) return false
            if (recovery && (publishedAttachmentIds.has(attachment.id) ||
              recoverableTrashAttachmentIds.has(attachment.id))) {
              const dir: string = recovery.path.slice(0, recovery.path.lastIndexOf('/'))
              if (!await StorageService.verifiedRecoveryCopy(recovery, recovery.path)) {
                // A later edit to an isolated file is no longer a duplicate.
                // Preserve both versions without blocking unrelated imports.
                if (!await StorageService.editedRecoveryWithValidPublication(recovery)) {
                  transientCleanupSucceeded = false
                  continue
                }
              } else if (!await StorageService.removePublishedDuplicate(attachment, dir, recovery.path, recovery)) {
                transientCleanupSucceeded = false
                continue
              } else {
                const retired: string = recovery.path
                const absent: () => boolean = (): boolean => !StorageService.attachmentPathExists(retired, true)
                await DBHelper.recordRemovedDuplicate(recovery.row, recovery.digest, recovery.registrations, absent)
                await DBHelper.releaseMigrationFallback(recovery.registrations[0], recovery.row, recovery.digest,
                  recovery.registrations.slice(1), absent, true)
              }
            }
            if (!sameRoot()) return false
            if (publishedAttachmentIds.has(attachment.id)) {
              const intent: string = restores.get(attachment.id) ?? ''
              if (intent) await DBHelper.finishPdfIntent('pdfRestore:' + attachment.itemId + ':' + attachment.id, intent)
              if (!sameRoot()) return false
              const privateRemoved: boolean =
                await StorageService.removePrivateAttachmentCopy(attachment, context)
              if (!sameRoot()) return false
              const stagingRemoved: boolean = !wrapperConflicts.has(attachment.id + '/' + INCOMING_DIR) &&
                await StorageService.removeExternalStagingAttachmentCopy(attachment, committedDigest)
              if (!sameRoot()) return false
              const trashRemoved: boolean = !wrapperConflicts.has(attachment.id + '/' + TRASH_DIR) &&
                await StorageService.removeExternalTrashAttachmentCopy(attachment, committedDigest)
              if (!privateRemoved || !stagingRemoved || !trashRemoved) {
                transientCleanupSucceeded = false
                hilog.warn(DOMAIN, TAG,
                  `Transient cleanup deferred for attachment ${attachment.id}`)
              } else {
                counter?.report(attachment.fileName, true)
              }
            } else if (recoverableTrashAttachmentIds.has(attachment.id)) {
              const privateRemoved: boolean =
                await StorageService.removePrivateAttachmentCopy(attachment, context)
              if (!sameRoot()) return false
              const stagingRemoved: boolean = alternateTrashCopies.has(attachment.id) ||
                (!wrapperConflicts.has(attachment.id + '/' + INCOMING_DIR) &&
                await StorageService.removeExternalStagingAttachmentCopy(attachment, committedDigest))
              if (!privateRemoved || !stagingRemoved) {
                transientCleanupSucceeded = false
                hilog.warn(DOMAIN, TAG,
                  `Trash cleanup deferred for attachment ${attachment.id}`)
              } else {
                counter?.report(attachment.fileName, true)
              }
            }
          }
          cleanupAfterId = cleanupPage[cleanupPage.length - 1].id
          cleanupPage = await DBHelper.queryAllAttachmentsAfterId(cleanupAfterId, itemPageSize)
          await StorageService.yieldToUi()
        }
        // Remove mirrors created by the former sandbox-only layout. Active
        // PDFs now live exclusively in the verified external category view.
        if (!sameRoot()) return false
        if (!StorageService.removeDirectoryTree(context.filesDir + '/' + COLLECTIONS_DIR, protectedPaths)) {
          hilog.warn(DOMAIN, TAG, 'Former sandbox collection mirrors could not be fully removed')
        }
        if (!await StorageService.cleanupManagedExternalView(
          rootUri, staleItemDirs, staleCollectionDirs, context, pendingCleanup)) {
          hilog.warn(DOMAIN, TAG, 'Some stale managed external directories could not be removed')
        }
      } else if (INTERNAL_LIBRARY_DIR !== COLLECTIONS_DIR) {
        // The replacement Citeora/ projection has been fully generated, so
        // the former disposable Collections/ mirror can now be removed.
        if (!StorageService.removeDirectoryTree(context.filesDir + '/' + COLLECTIONS_DIR, protectedPaths)) {
          hilog.warn(DOMAIN, TAG, 'Former internal Collections mirror could not be fully removed')
        }
      }
      hilog.info(DOMAIN, TAG,
        `syncLibraryStructure: directExternal=${isExternal}, ${collections.length} collections, ` +
        `${processedItemCount} items, ${processedTrashCount} trashed items, ` +
        `recoverableIssues=${recoverableErrors}`)
      // Missing attachment sources (or trashed copies) are recoverable: the
      // affected items keep their DB rows and re-sync once the files are
      // restored. Failing the whole sync here used to roll back completed
      // imports — an hour of work — for the sake of a handful of missing
      // files, so only hard structural failures return false now.
      return sameRoot() && transientCleanupSucceeded && wrapperConflicts.size === 0
    } catch (e) {
      hilog.error(DOMAIN, TAG, `syncLibraryStructure failed: ${(e as Error).message}`)
      return false
    }
  }

  /** Return the preferred browsable collection copy for an item. */
  static async getBrowsableItemFolderUri(itemId: number, preferredCollectionId: number): Promise<string> {
    if (!StorageService.isExternalStorage() || !StorageService.externalPermissionHealthy) {
      return ''
    }
    const rootUri: string = StorageService.normalizeFolderUri(PreferencesUtil.getStorageUri())
    if (rootUri.length === 0) {
      return ''
    }
    const item: LiteratureItem | null = await DBHelper.queryLiteratureItemById(itemId)
    if (item === null) {
      return ''
    }
    const attachment: Attachment | null = await DBHelper.queryPrimaryAttachment(itemId)
    const collections: Array<Collection> = await DBHelper.queryAllCollections()
    const collectionIds: Array<number> = await DBHelper.queryCollectionIdsByArticleId(itemId)
    let relativeCollectionDir: string = '未分类'
    let targetId: number = 0
    for (let i: number = 0; i < collectionIds.length; i++) {
      if (collectionIds[i] === preferredCollectionId) {
        targetId = preferredCollectionId
        break
      }
    }
    if (targetId === 0 && collectionIds.length > 0) {
      targetId = collectionIds[0]
    }
    if (targetId > 0) {
      relativeCollectionDir = StorageService.getCollectionRelativePath(targetId, collections)
    }
    // The projected folder may have a collision suffix. Never infer ownership
    // from a guessed name or an unrelated file at the expected location.
    if (attachment !== null) {
      return StorageService.getBrowsableAttachmentFolderUri(attachment, relativeCollectionDir)
    }
    const root: string = StorageService.uriToPath(rootUri)
    const dirs: string[] = StorageService.getManagedItemDirectories(rootUri, itemId)
    let fallback: string = ''
    for (let i: number = 0; i < dirs.length; i++) {
      const path: string = dirs[i]
      if (!StorageService.isSafeManagedRelativePath(path) ||
        !StorageService.managedDirectoryBelongsToItem(root, path, itemId)) continue
      if (path.substring(0, path.lastIndexOf('/')) === relativeCollectionDir) return rootUri + '/' + path
      if (!fallback) fallback = rootUri + '/' + path
    }
    return fallback
  }

  private static removeFileIfExists(filePath: string): boolean {
    try {
      if (fs.accessSync(filePath)) fs.unlinkSync(filePath)
      return !fs.accessSync(filePath)
    } catch (e) {
      hilog.warn(DOMAIN, TAG, `removeFileIfExists failed for ${filePath}: ${(e as Error).message}`)
      return false
    }
  }

  /**
   * Save a file to the HEXID-based storage location.
   * Works for both sandbox and external storage modes.
   * Returns the Attachment object on success, or null on failure.
   */
  static async saveFileToHexStorage(
    hexId: string,
    sourceFilePath: string,
    fileName: string,
    itemId: number,
    context: common.UIAbilityContext,
    onIncompleteCleanup?: () => void
  ): Promise<Attachment | null> {
    const hexDir: string = StorageService.ensureHexDirForImport(hexId, context)
    return StorageService.saveFileToHexDirectory(
      hexDir, hexId, sourceFilePath, fileName, itemId, 'saveFileToHexStorage', onIncompleteCleanup)
  }

  /** Copy picker URIs as well as ordinary paths. */
  private static copySourceFile(sourceFilePath: string, destPath: string, staged: boolean): void {
    try {
      fs.copyFileSync(sourceFilePath, destPath)
      return
    } catch (pathError) {
      // Some providers leave a short partial copy before requiring an FD.
      // A denied or conflicting create cannot establish ownership, even
      // when the occupant is smaller than the minimum PDF size.
      if (staged && StorageService.attachmentPathExists(destPath, true)) {
        const code: number = (pathError as BusinessError).code
        if (code === 13900012 || code === 13900015) throw pathError as Error
        let partial: fs.Stat
        try {
          partial = fs.statSync(destPath)
        } catch (_uncertain) {
          throw pathError as Error
        }
        if (partial.size > 100 || !StorageService.discardImportCopy(destPath, partial, false)) throw pathError as Error
      }
      hilog.warn(DOMAIN, TAG,
        `Direct source copy failed, retrying by fd: ${(pathError as Error).message}`)
    }
    let sourceFile: fs.File | null = null
    try {
      sourceFile = fs.openSync(sourceFilePath, fs.OpenMode.READ_ONLY)
      if (staged && StorageService.attachmentPathExists(destPath, true)) throw new Error('Import target occupied')
      fs.copyFileSync(sourceFile.fd, destPath)
    } catch (fdError) {
      throw new Error(`File descriptor copy failed: ${(fdError as Error).message}`)
    } finally {
      if (sourceFile !== null) {
        try {
          fs.closeSync(sourceFile.fd)
        } catch (closeError) {
          hilog.warn(DOMAIN, TAG,
            `Source file close failed: ${(closeError as Error).message}`)
        }
      }
    }
  }

  // Keep failed copies away from the public name. A provider can report
  // failure after moving the file or success without actually unlinking it.
  private static discardImportCopy(path: string, before: fs.Stat | undefined, publishing: boolean): boolean {
    try {
      if (!StorageService.attachmentPathExists(path, true)) return !publishing
      // A new stat after a failed first read may describe someone else's
      // file. Only a snapshot from this copy can authorize its removal.
      if (!before) return false
      const entry: fs.Stat = fs.lstatSync(path)
      if (!entry.isFile() || !before.ino || entry.ino !== before.ino ||
        !StorageService.sameCleanupFile(path, before)) return false
      return StorageService.unlinkImportFile(path)
    } catch (_uncertain) {
      return false
    }
  }

  private static unlinkImportFile(path: string): boolean {
    try {
      fs.unlinkSync(path)
    } catch (_reportedFailure) {
      // Some providers remove the entry and only then return an error.
    }
    try {
      return !StorageService.attachmentPathExists(path, true)
    } catch (_uncertain) {
      return false
    }
  }

  private static saveFileToHexDirectory(
    hexDir: string,
    hexId: string,
    sourceFilePath: string,
    fileName: string,
    itemId: number,
    operation: string,
    onIncompleteCleanup?: () => void
  ): Attachment | null {
    let destPath: string = ''
    let copied: fs.Stat | undefined = undefined
    let publishing: boolean = false
    let checkTarget: boolean = false
    try {
      if (hexDir.length === 0 || fileName.length === 0 || fileName === '.' || fileName === '..' ||
        fileName.indexOf('/') >= 0 || fileName.indexOf('\\') >= 0) {
        return null
      }

      // Check the physical target as well as the database. A previous write
      // can exist without an attachment row, including a failed migration.
      const target: string = hexDir + '/' + fileName
      if (sourceFilePath !== target && StorageService.attachmentPathExists(target, true)) return null
      if (onIncompleteCleanup) {
        // Never adopt an existing source as an import-owned rollback file.
        if (sourceFilePath === target) return null
        // The staging name can be kept as the final PDF on providers
        // without move support. Leave enough UTF-8 bytes for the suffix.
        const prefix: string = 'import-' + Date.now().toString() + '-' + Math.random().toString(36).slice(2) + '-'
        const limit: number = Math.floor((255 - prefix.length) / 3)
        const suffix: string = fileName.lastIndexOf('.') > 0 ? fileName.substring(fileName.lastIndexOf('.')) : ''
        const shortName: string = suffix.length < limit ?
          fileName.substring(0, limit - suffix.length).replace(/[\uD800-\uDBFF]$/, '') + suffix : 'paper.pdf'
        const pending: string = hexDir + '/' + prefix + (fileName.length <= limit ? fileName : shortName)
        if (pending === target || pending === sourceFilePath || StorageService.attachmentPathExists(pending, true)) return null
        destPath = pending
      } else {
        destPath = target
      }
      if (sourceFilePath !== destPath) StorageService.copySourceFile(sourceFilePath, destPath, !!onIncompleteCleanup)

      // Get file size
      const stat: fs.Stat = fs.statSync(destPath)
      copied = stat
      if (stat.size <= 100) throw new Error('Copied PDF is incomplete')

      const attachment: Attachment = new Attachment()
      attachment.id = hexId
      attachment.itemId = itemId
      attachment.fileName = fileName
      attachment.relativePath = STORAGE_DIR + '/' + hexId + '/' + fileName
      attachment.fileSize = stat.size
      attachment.mimeType = 'application/pdf'
      attachment.isPrimary = true
      attachment.createdTime = Date.now()

      if (onIncompleteCleanup) {
        publishing = true
        checkTarget = true
        try {
          fs.moveFileSync(destPath, target, 1)
        } catch (moveError) {
          // copyFileSync and renameSync may overwrite the public name.
          // Keep the unique copy only for a provider that cannot move it.
          // The importer verifies its stored bytes before registering it.
          const code: number = (moveError as BusinessError).code
          // A no-replace conflict proves prior ownership. Every other
          // ambiguous move needs its target rechecked on the failure path.
          checkTarget = code !== 13900015
          if ((code === 13900031 || code === 13900016) &&
            !StorageService.attachmentPathExists(target, true) &&
            StorageService.sameCleanupFile(destPath, stat) && fs.lstatSync(destPath).isFile()) {
            attachment.fileName = destPath.substring(hexDir.length + 1)
            attachment.relativePath = STORAGE_DIR + '/' + hexId + '/' + attachment.fileName
            return attachment
          }
          throw moveError as Error
        }
        // A provider can leave the staging copy behind. Never assume
        // either name vanished, or delete an ambiguous published file.
        if (StorageService.attachmentPathExists(destPath, true)) throw new Error('Import copy was not moved')
        if (!StorageService.attachmentPathExists(target, true)) throw new Error('Import copy is unavailable')
      }
      hilog.info(DOMAIN, TAG, `${operation}: saved ${target}`)
      return attachment
    } catch (e) {
      hilog.error(DOMAIN, TAG, `${operation} failed: ${(e as BusinessError).message}`)
      try {
        if (onIncompleteCleanup) {
          if (checkTarget) {
            try {
              if (StorageService.attachmentPathExists(hexDir + '/' + fileName, true)) onIncompleteCleanup()
            } catch (_offline) {
              onIncompleteCleanup()
            }
          }
          if (destPath && !StorageService.discardImportCopy(destPath, copied, publishing)) onIncompleteCleanup()
        } else if (destPath.length > 0 && destPath !== sourceFilePath && fs.accessSync(destPath)) {
          fs.unlinkSync(destPath)
        }
        if (hexDir.length > 0 && fs.accessSync(hexDir) && fs.listFileSync(hexDir).length === 0) {
          fs.rmdirSync(hexDir)
        }
      } catch (cleanupError) {
        hilog.warn(DOMAIN, TAG,
          `${operation} cleanup failed: ${(cleanupError as Error).message}`)
      }
      return null
    }
  }

  /**
   * Resolve the full file path for an attachment.
   * Works for both sandbox and external storage modes.
   * Returns the file path string, or '' on failure.
   */
  static resolveAttachmentPath(attachment: Attachment, context: common.UIAbilityContext, strict: boolean = false): string {
    if (StorageService.isExternalStorage()) {
      // External mode is strict: never hide a missing external copy by opening
      // a stale PDF left in the application sandbox.
      return StorageService.resolveExternalAttachmentPath(attachment, strict)
    }
    const sandboxPath: string = context.filesDir + '/' + STORAGE_DIR + '/' +
      attachment.id + '/' + attachment.fileName
    return StorageService.attachmentPathExists(sandboxPath, strict) ? sandboxPath : ''
  }

  /** The general resolver also opens staging and trash copies. A successful
   * publication receipt must point at the managed external library itself. */
  static async isAttachmentPublished(itemId: number, hexId: string, context?: common.UIAbilityContext,
    minSize: number = 0): Promise<boolean> {
    const external: boolean = StorageService.isExternalStorage()
    if (external && !StorageService.externalPermissionHealthy) return false
    const primary: Attachment | null = await DBHelper.queryPrimaryAttachment(itemId)
    if (primary === null || primary.id !== hexId) return false
    try {
      const path: string = external ? StorageService.findManagedExternalAttachmentPath(primary) :
        (context ? StorageService.resolveAttachmentPath(primary, context, true) : '')
      if (!path) return false
      const size: number = fs.statSync(path).size
      return size > 100 && size >= minSize && (primary.fileSize <= 0 || primary.fileSize === size ||
        (size < primary.fileSize && StorageService.hasPdfEnvelope(path)))
    } catch (_unavailable) {
      return false
    }
  }

  private static alternateTrashDirectory(root: string, uri: string, row: Attachment, source: string): string {
    try {
      for (const wrapper of [INCOMING_DIR, STORAGE_DIR]) {
        const parent: string = root + '/' + wrapper
        const dir: string = parent + '/' + row.id
        const path: string = dir + '/' + row.fileName
        if (StorageService.externalWrapperCollidesWithManagedItem(uri, wrapper, row) ||
          (StorageService.attachmentPathExists(parent, true) && !fs.lstatSync(parent).isDirectory()) ||
          !StorageService.wrapperAvailable(dir, true)) continue
        if (path === source || !StorageService.attachmentPathExists(path, true)) return dir
      }
    } catch (_denied) {
      return ''
    }
    return ''
  }

  // Validate competing copies before the first open, including a managed
  // file or legacy location which the synchronous size probe preferred.
  static async resolveReaderAttachmentPath(row: Attachment, context: common.UIAbilityContext,
    rejected: Set<string> = new Set<string>(), filePath: string = '', retry: boolean = true): Promise<string> {
    const path: string = StorageService.resolveAttachmentPath(row, context)
    if (!path || !StorageService.isExternalStorage()) return path
    const uri: string = StorageService.normalizeFolderUri(PreferencesUtil.getStorageUri())
    const suffix: string = '/' + row.id + '/' + row.fileName
    const incoming: string = StorageService.uriToPath(uri + '/' + INCOMING_DIR + suffix)
    const trash: string = StorageService.uriToPath(uri + '/' + TRASH_DIR + suffix)
    const candidates: Set<string> = new Set<string>([path, trash, incoming,
      StorageService.uriToPath(uri + '/' + STORAGE_DIR + suffix)])
    if (row.relativePath && StorageService.isSafeManagedRelativePath(row.relativePath)) {
      candidates.add(StorageService.uriToPath(uri + '/' + row.relativePath))
    }
    if (filePath) {
      const legacy: string = StorageService.resolveLegacyFilePath(filePath, context, row.id, false, row.itemId)
      if (legacy) candidates.add(legacy)
    }
    const available: string[] = []
    for (const other of candidates) {
      if (other === path || StorageService.legacyAttachmentExists(other, row, false)) available.push(other)
    }
    if (available.length === 1 && !rejected.has(path)) return path
    let selected: string = ''
    for (const other of available) {
      let digest: string = await StorageService.wrapperDigest(other, '')
      // The only usable copy may itself be a fallback. Give each candidate
      // one independent retry on a failed read, never on a positive mismatch.
      if (!digest && StorageService.externalPermissionHealthy &&
        uri === StorageService.normalizeFolderUri(PreferencesUtil.getStorageUri())) {
        digest = await StorageService.wrapperDigest(other, '')
      }
      let confirmed: string = digest ? await StorageService.wrapperDigest(other, '') : ''
      // A transient failure can also occur on the confirmation pass. Never
      // retry a positive mismatch, which is evidence of a concurrent edit.
      if (digest && !confirmed && StorageService.externalPermissionHealthy &&
        uri === StorageService.normalizeFolderUri(PreferencesUtil.getStorageUri())) {
        confirmed = await StorageService.wrapperDigest(other, '')
      }
      if (digest && confirmed === digest) {
        selected = other
        rejected.delete(other)
        break
      }
      rejected.add(other)
    }
    if (!StorageService.isExternalStorage() || !StorageService.externalPermissionHealthy ||
      uri !== StorageService.normalizeFolderUri(PreferencesUtil.getStorageUri())) return ''
    const current: string = StorageService.resolveAttachmentPath(row, context)
    if (current === path) return selected
    return retry ? StorageService.resolveReaderAttachmentPath(row, context, rejected, filePath, false) : ''
  }

  // Synchronous opens may precede the first publication pass.
  private static readableWrapper(path: string, uri: string, row: Attachment, strict: boolean): string {
    try {
      const standard: string = STORAGE_DIR + '/' + row.id + '/' + row.fileName
      const candidates: Set<string> = new Set<string>([standard])
      if (row.relativePath && StorageService.isSafeManagedRelativePath(row.relativePath)) candidates.add(row.relativePath)
      for (const relative of candidates) {
        const other: string = StorageService.uriToPath(uri + '/' + relative)
        if (other === path || !StorageService.legacyAttachmentExists(other, row, strict) ||
          !fs.lstatSync(other).isFile() || fs.statSync(other).size <= 100) continue
        if (StorageService.readablePdf(path)) return path
        if (StorageService.readablePdf(other)) return other
      }
    } catch (_unavailable) {
      // This is a read hint only. The publisher separately verifies bytes.
    }
    return path
  }

  private static readablePdf(path: string): boolean {
    if (!StorageService.hasPdfEnvelope(path)) return false
    try {
      const size: number = fs.statSync(path).size
      if (size > StorageService.cleanupBlockBytes) return true
      const file: fs.File = fs.openSync(path, fs.OpenMode.READ_ONLY)
      try {
        const bytes: Uint8Array = new Uint8Array(size)
        if (fs.readSync(file.fd, bytes.buffer) !== size) return true
        const scan: PdfRevisionScanner = new PdfRevisionScanner()
        if (scan.consume(bytes, 0) !== size) return true
        scan.endLine()
        return scan.readablePageTree()
      } finally {
        fs.closeSync(file)
      }
    } catch (_uncertain) {
      return true
    }
  }

  /** Resolve an attachment only from the user-selected external library. */
  static resolveExternalAttachmentPath(attachment: Attachment, strict: boolean = false): string {
    if (!StorageService.isExternalStorage() || !StorageService.externalPermissionHealthy) return ''
    const directPath: string = StorageService.findManagedExternalAttachmentPath(attachment, strict)
    let placeholder: string = ''
    if (directPath.length > 0) {
      // A managed copy is named by article and filename. A replacement's
      // incoming copy additionally carries its own id. An old truncated
      // placeholder must not hide a verified replacement during publication.
      try {
        const size: number = fs.statSync(directPath).size
        if (size === 0) placeholder = directPath
        if (size > 100 && (!(size < attachment.fileSize) || StorageService.hasPdfEnvelope(directPath))) return directPath
      } catch (_unavailable) {
        if (strict) throw _unavailable as Error
        return directPath
      }
    }
    const folderUri: string = StorageService.normalizeFolderUri(PreferencesUtil.getStorageUri())
    if (folderUri.length === 0) return directPath
    const incomingPath: string = StorageService.uriToPath(
      folderUri + '/' + INCOMING_DIR + '/' + attachment.id + '/' + attachment.fileName
    )
    const trashPath: string = StorageService.uriToPath(
      folderUri + '/' + TRASH_DIR + '/' + attachment.id + '/' + attachment.fileName
    )
    try {
      if (StorageService.legacyAttachmentExists(incomingPath, attachment, strict)) {
        const size: number = fs.statSync(incomingPath).size
        if (size > 100 || (!directPath && size > 0)) {
          // A staged file can arrive after this item moved to trash. Use
          // the preserved original for lookup, publication and restoration.
          if (StorageService.legacyAttachmentExists(trashPath, attachment, strict) &&
            StorageService.wrapperAvailable(trashPath.slice(0, trashPath.lastIndexOf('/')), strict) &&
            fs.lstatSync(trashPath).isFile() && fs.statSync(trashPath).size > 100 &&
            StorageService.readablePdf(trashPath)) return trashPath
          return StorageService.readableWrapper(incomingPath, folderUri, attachment, strict)
        }
        if (!directPath && size === 0) placeholder = incomingPath
      }
    } catch (_e) {
      if (strict) throw _e as Error
    }
    if (directPath.length > 0 && !placeholder) return directPath
    try {
      if (StorageService.legacyAttachmentExists(trashPath, attachment, strict)) {
        const size: number = fs.statSync(trashPath).size
        if (size > 100 || (!placeholder && size > 0)) {
          return StorageService.readableWrapper(trashPath, folderUri, attachment, strict)
        }
        if (!placeholder && size === 0) placeholder = trashPath
      }
    } catch (_denied) {
      if (strict) throw _denied as Error
    }
    const legacyStandardPath: string = StorageService.uriToPath(
      folderUri + '/' + STORAGE_DIR + '/' + attachment.id + '/' + attachment.fileName
    )
    if (StorageService.legacyAttachmentExists(legacyStandardPath, attachment, strict)) return legacyStandardPath
    if (attachment.relativePath.length > 0) {
      const legacyRelativePath: string = StorageService.uriToPath(folderUri + '/' + attachment.relativePath)
      if (StorageService.legacyAttachmentExists(legacyRelativePath, attachment, strict)) return legacyRelativePath
    }
    return placeholder
  }

  static ownsAttachmentDirectory(dir: string, row: Attachment): boolean {
    try {
      const slash: number = dir.lastIndexOf('/')
      return !fs.lstatSync(dir).isSymbolicLink() &&
        (StorageService.wrapperAvailable(dir) || StorageService.matchesManagedAttachment(
          dir.substring(0, slash), dir.substring(slash + 1), row, true))
    } catch (_denied) {
      return false
    }
  }

  private static legacyAttachmentExists(path: string, attachment: Attachment, strict: boolean = false): boolean {
    if (!StorageService.attachmentPathExists(path, strict)) return false
    const dir: string = path.substring(0, path.lastIndexOf('/'))
    const slash: number = dir.lastIndexOf('/')
    try {
      return !StorageService.attachmentPathExists(dir + '/' + METADATA_FILE, true) ||
        StorageService.matchesManagedAttachment(dir.substring(0, slash), dir.substring(slash + 1), attachment, strict)
    } catch (e) {
      if (strict) throw e as Error
      return false
    }
  }

  // Ordinary lookup can try other copies on failure. A destructive
  // replacement must distinguish a missing path from a denied lookup.
  private static attachmentPathExists(path: string, strict: boolean): boolean {
    try {
      if (fs.accessSync(path)) return true
      if (!strict) return false
      fs.statSync(path)
      return true
    } catch (e) {
      if (strict && (e as BusinessError).code !== 13900002) throw e as Error
      return false
    }
  }

  private static sameCleanupFile(path: string | number, before: fs.Stat, retry: boolean = false): boolean {
    try {
      const after: fs.Stat = fs.statSync(path)
      return after.size === before.size && after.mtime === before.mtime &&
        after.ctime === before.ctime && after.ino === before.ino &&
        after.mtimeNs === before.mtimeNs && after.ctimeNs === before.ctimeNs
    } catch (_unavailable) {
      // Retry only I/O failure, never a changed file identity.
      return retry && StorageService.sameCleanupFile(path, before)
    }
  }

  // Compare small files in one turn. For larger PDFs keep reads off the
  // UI thread and revalidate ownership and file identity after yielding.
  private static readonly cleanupBlockBytes: number = 256 * 1024

  private static async freshCleanupDigest(first: string, second: string): Promise<boolean> {
    StorageService.fileHashCache.delete(first)
    StorageService.fileHashCache.delete(second)
    return StorageService.filesMatchBySha256(first, second)
  }

  private static async sameCleanupBytes(first: string, second: string, size: number,
    deferDigest: boolean = false): Promise<boolean> {
    // A writer can edit an already-read block while the next block is in
    // flight. The private copy path defers this check until ownership is known.
    if (size <= StorageService.cleanupBlockBytes || deferDigest) {
      return StorageService.readCleanupBytes(first, second, size)
    }
    if (!await StorageService.readCleanupBytes(first, second, size)) return false
    return StorageService.confirmLargeCopy(first, second, size)
  }

  private static async confirmLargeCopy(first: string, second: string, size: number): Promise<boolean> {
    // The two hashes finish at different times. Reopen both paths after
    // hashing to catch equal-size edits on coarse timestamp providers.
    if (!await StorageService.freshCleanupDigest(first, second)) return false
    return StorageService.readCleanupBytes(first, second, size)
  }

  private static async finalCleanupHash(path: string): Promise<string> {
    try {
      // Reopen independently of the block comparison, using the native
      // asynchronous file API so verification cannot monopolize the UI.
      return (await fileHash.hash(path, 'sha256')).toLowerCase()
    } catch (_unsupported) {
      // Some providers expose readable descriptors but not native hashing.
      // Reuse the yielding, uncached reader without requesting a peer check.
      return StorageService.sha256File(path, true)
    }
  }

  private static async confirmCleanupAfterHash(first: string, second: string, before: fs.Stat,
    digest: string): Promise<boolean> {
    const watchers: fs.Watcher[] = []
    let changed: boolean = false
    try {
      try {
        // IN_MODIFY, IN_CLOSE_WRITE, IN_DELETE_SELF, IN_MOVE_SELF.
        // A write to an already compared middle block need not change
        // either size or the provider's timestamps.
        for (const path of [first, second]) {
          const watcher: fs.Watcher = fs.createWatcher(path, 0x002 | 0x008 | 0x400 | 0x800,
            (): void => { changed = true })
          watcher.start()
          watchers.push(watcher)
        }
      } catch (_unsupported) {
        // Some external providers do not implement file notifications.
      }
      if (!await StorageService.readCleanupBytes(first, second, before.size) || changed) return false
      if (watchers.length === 2) {
        await StorageService.yieldToUi()
      } else {
        // Reopen both files and check all blocks, not just the prefix.
        if (!await StorageService.readCleanupBytes(first, second, before.size)) return false
      }
      // A watch event may be delivered late, and the final asynchronous
      // comparison can itself race an edit to a previously read block.
      if (changed) return false
      const hashes: string[] = await Promise.all([StorageService.finalCleanupHash(first),
        StorageService.finalCleanupHash(second)])
      if (changed || hashes[0] !== digest || hashes[1] !== digest) return false
      // Both native calls may have consumed their input before either
      // promise resumes. Reopen after that boundary while still watching.
      if (!await StorageService.readCleanupBytes(first, second, before.size) || changed) return false
      // The final read may itself overlap an edit to any earlier block.
      // Verify the whole contents again, not just the sampled pages.
      const finalHashes: string[] = await Promise.all([StorageService.finalCleanupHash(first),
        StorageService.finalCleanupHash(second)])
      if (changed || finalHashes[0] !== digest || finalHashes[1] !== digest) return false
      // Native hashing can finish before its completion callback. Reopen
      // both names after that boundary, including on providers without a
      // watcher. Keep the unbounded work on the asynchronous read path.
      if (!await StorageService.readCleanupBytes(first, second, before.size) || changed) return false
      // Rebind the bytes to the expected digest after the asynchronous
      // comparison, before giving up either filename.
      const verified: string[] = await Promise.all([StorageService.finalCleanupHash(first),
        StorageService.finalCleanupHash(second)])
      if (changed || verified[0] !== digest || verified[1] !== digest) return false
      return StorageService.checkCleanupPages(first, second, before.size) && !changed
    } finally {
      for (const watcher of watchers) {
        try {
          watcher.stop()
        } catch (_closed) {
          // A provider can remove its watch when the inode disappears.
        }
      }
    }
  }

  // A document provider may split a block into several successful reads.
  // Preserve the caller's positioning mode and stop at the requested range.
  private static fillCleanupBlockSync(file: fs.File, data: Uint8Array, expected: number,
    offset: number = -1): boolean {
    try {
      let done: number = 0
      let block: ArrayBuffer = data.buffer as ArrayBuffer
      while (done < expected) {
        let count: number = 0
        if (offset < 0) {
          count = fs.readSync(file.fd, block)
        } else {
          try {
            count = fs.readSync(file.fd, block, { offset: offset + done })
          } catch (_noPosition) {
            fs.lseek(file.fd, offset + done, fs.WhenceType.SEEK_SET)
            count = fs.readSync(file.fd, block)
          }
        }
        if (count <= 0 || count > expected - done) return false
        if (done > 0) data.set(new Uint8Array(block, 0, count), done)
        done += count
        if (done < expected && (block === data.buffer || block.byteLength > expected - done)) {
          block = new ArrayBuffer(Math.min(count, expected - done))
        }
      }
      return true
    } catch (_unavailable) {
      return false
    }
  }

  // Only five bounded page reads are synchronous. This catches edits
  // in earlier blocks without walking the entire file on the UI thread.
  private static checkCleanupPages(first: string, second: string, size: number): boolean {
    try {
      const length: number = Math.min(4096, size)
      const a: Uint8Array = new Uint8Array(length)
      const b: Uint8Array = new Uint8Array(length)
      const left: fs.File = fs.openSync(first, fs.OpenMode.READ_ONLY)
      try {
        const right: fs.File = fs.openSync(second, fs.OpenMode.READ_ONLY)
        try {
          for (let i: number = 0; i <= 4; i++) {
            const offset: number = Math.floor((size - length) * i / 4)
            if (!StorageService.fillCleanupBlockSync(left, a, length, offset) ||
              !StorageService.fillCleanupBlockSync(right, b, length, offset)) return false
            for (let i: number = 0; i < length; i++) {
              if (a[i] !== b[i]) return false
            }
          }
          return true
        } finally {
          fs.closeSync(right)
        }
      } finally {
        fs.closeSync(left)
      }
    } catch (_unavailable) {
      return false
    }
  }

  // Path-only providers cannot recover an unlinked file from its descriptor.
  // Limit the final, non-yielding comparison to the existing fallback limit.
  private static readonly maxPathOnlyCleanupBytes: number = 2 * 1024 * 1024

  private static equalBoundedCopies(first: string, second: string, size: number): boolean {
    if (size <= 0 || size > StorageService.maxPathOnlyCleanupBytes) return false
    try {
      const left: fs.File = fs.openSync(first, fs.OpenMode.READ_ONLY)
      try {
        const right: fs.File = fs.openSync(second, fs.OpenMode.READ_ONLY)
        try {
          const a: Uint8Array = new Uint8Array(Math.min(size, StorageService.cleanupBlockBytes))
          const b: Uint8Array = new Uint8Array(a.length)
          for (let offset: number = 0; offset < size; offset += a.length) {
            const length: number = Math.min(size - offset, a.length)
            if (!StorageService.fillCleanupBlockSync(left, a, length) ||
              !StorageService.fillCleanupBlockSync(right, b, length)) return false
            for (let i: number = 0; i < length; i++) {
              if (a[i] !== b[i]) return false
            }
          }
          return true
        } finally {
          fs.closeSync(right)
        }
      } finally {
        fs.closeSync(left)
      }
    } catch (_unavailable) {
      return false
    }
  }

  private static async readCleanupBytes(first: string, second: string, size: number): Promise<boolean> {
    if (!Number.isSafeInteger(size) || size <= 0) return false
    try {
      const left: fs.File = fs.openSync(first, fs.OpenMode.READ_ONLY)
      let right: fs.File | null = null
      try {
        right = fs.openSync(second, fs.OpenMode.READ_ONLY)
        const capacity: number = Math.min(size, StorageService.cleanupBlockBytes)
        let a: Uint8Array = new Uint8Array(capacity)
        let b: Uint8Array = new Uint8Array(capacity)
        for (let offset: number = 0; offset < size; offset += a.byteLength) {
          const count: number = Math.min(size - offset, a.byteLength)
          // A failed temporary copy can be a prefix of a longer source.
          // Never read beyond that prefix when deciding if it is ours.
          if (count < a.byteLength) {
            a = new Uint8Array(count)
            b = new Uint8Array(count)
          }
          if (size > StorageService.cleanupBlockBytes) {
            if (!await StorageService.fillHeldBlock(left, a.buffer as ArrayBuffer, 0, count, false, true) ||
              !await StorageService.fillHeldBlock(right, b.buffer as ArrayBuffer, 0, count, false, true)) return false
          } else if (!StorageService.fillCleanupBlockSync(left, a, count) ||
            !StorageService.fillCleanupBlockSync(right, b, count)) return false
          for (let i: number = 0; i < count; i++) {
            if (a[i] !== b[i]) return false
          }
        }
        return true
      } finally {
        try {
          if (right) fs.closeSync(right)
        } finally {
          fs.closeSync(left)
        }
      }
    } catch (_unavailable) {
      // Losing access during comparison is never permission to unlink.
      return false
    }
  }

  // The chosen fallback and the isolated copy may be in different
  // wrappers. Only consider registered names under this external root.
  private static async retainedExternalCopies(row: Attachment, uri: string,
    includeMissing: boolean = false): Promise<RetainedDuplicate[]> {
    const result: RetainedDuplicate[] = []
    const ownedKeys: Set<string> = new Set<string>()
    const removedKeys: Set<string> = new Set<string>()
    const copies: Map<string, string> = await DBHelper.retainedDuplicates(row, ownedKeys, removedKeys)
    if (!uri || !ownedKeys.size) return result
    // Foreign receipts constrain aliases of our own files only. A different
    // isolated file with the same attachment id is not a second candidate.
    const physical: Set<string> = new Set<string>()
    for (const key of ownedKeys) physical.add(StorageService.normalizedMigrationPath(key, false))
    const marker: string = '.citeora-recovery-'
    for (const dir of [INCOMING_DIR, TRASH_DIR]) {
      const original: string = StorageService.normalizedMigrationPath(
        uri + '/' + dir + '/' + row.id + '/' + row.fileName, false)
      const prefix: string = StorageService.migrationTempBase(original, marker) + marker
      for (const saved of copies.keys()) {
        // A historical journal can contain ./, .. or repeated separators.
        // Compare case-sensitive physical paths but keep the exact database key.
        const path: string = StorageService.normalizedMigrationPath(saved, false)
        if (physical.has(path) && path.startsWith(prefix) && /^\d+-\d+$/.test(path.slice(prefix.length)) &&
          (includeMissing || StorageService.attachmentPathExists(path, true))) {
          const removed: boolean = removedKeys.has(saved)
          // A file that reappeared after unlink belongs to a new writer,
          // even if its name and bytes match the former duplicate.
          const digest: string = removed && StorageService.attachmentPathExists(path, true) ? '' : copies.get(saved) ?? ''
          const existing: RetainedDuplicate | undefined = result.find((entry: RetainedDuplicate): boolean =>
            entry.path === path)
          if (existing) {
            existing.registrations.push(saved)
            // An unowned alias or a different digest prevents publication
            // and deletion of the whole physical file.
            if (existing.digest !== digest || existing.removed !== removed) existing.digest = ''
          } else {
            result.push({ row, path, original, registrations: [saved], removed, digest })
          }
        }
      }
    }
    return result
  }

  private static async wrapperDigest(path: string, receipt: string): Promise<string> {
    try {
      if (!fs.lstatSync(path).isFile()) return ''
      // An existing receipt authenticates these exact bytes. Without one,
      // require the complete page tree before accepting an edited PDF.
      const digest: string = await StorageService.sha256File(path, true, '', !receipt)
      return !receipt || receipt === digest ? digest : ''
    } catch (_invalid) {
      return ''
    }
  }

  private static trashFileStat(path: string): fs.Stat | undefined {
    try {
      return fs.lstatSync(path).isFile() ? fs.statSync(path) : undefined
    } catch (_transient) {
      // Recheck the file type as well as size on a transient provider error.
      // Do not infer a missing alternate from two failed lookups.
      try {
        return fs.lstatSync(path).isFile() ? fs.statSync(path) : undefined
      } catch (error) {
        throw new Error('Cannot verify a trash file: ' + (error as Error).message)
      }
    }
  }

  // An upgrade can interrupt restore on either side of the DB commit.
  // Reconstruct evidence only while a genuine empty placeholder is visible.
  // Identical aliases constitute one version. A different valid PDF is a conflict.
  private static async legacyTrashEvidence(row: Attachment, root: string, trash: string): Promise<string> {
    const before: fs.Stat | undefined = StorageService.trashFileStat(trash)
    if (!before || before.size !== 0) return ''
    const uri: string = StorageService.normalizeFolderUri(root)
    let path: string = ''
    let digest: string = ''
    for (const wrapper of [INCOMING_DIR, STORAGE_DIR]) {
      const parent: string = StorageService.uriToPath(uri + '/' + wrapper + '/' + row.id)
      const alternate: string = parent + '/' + row.fileName
      if (StorageService.externalWrapperCollidesWithManagedItem(uri, wrapper, row) ||
        !StorageService.legacyAttachmentExists(alternate, row, true)) continue
      if (!StorageService.wrapperAvailable(parent, true)) return ''
      const size: number = StorageService.trashFileStat(alternate)?.size ?? -1
      if (size === 0) continue
      if (size <= 100) return ''
      const actual: string = await StorageService.wrapperDigest(alternate, '')
      if (!actual || (digest && digest !== actual)) return ''
      if (!path) path = alternate
      digest = actual
    }
    return path && root === PreferencesUtil.getStorageUri() && StorageService.isExternalStorage() &&
      StorageService.externalPermissionHealthy && StorageService.sameCleanupFile(trash, before) ?
      digest + '\n' + path : ''
  }

  static async prepareLegacyTrashRestore(itemId: number, root: string): Promise<void> {
    const uri: string = StorageService.normalizeFolderUri(root)
    if (!uri || !StorageService.externalPermissionHealthy) return
    for (const row of await DBHelper.queryAttachmentsByItemId(itemId)) {
      if (!StorageService.isExternalStorage() || root !== PreferencesUtil.getStorageUri()) return
      if (!StorageService.isValidHexId(row.id) || !row.fileName || /[\\/]/.test(row.fileName) ||
        row.fileName === '.' || row.fileName === '..') continue
      const directory: string = StorageService.uriToPath(uri + '/' + TRASH_DIR + '/' + row.id)
      const trash: string = directory + '/' + row.fileName
      if (!StorageService.legacyAttachmentExists(trash, row, true) ||
        !StorageService.wrapperAvailable(directory, true)) continue
      const before: fs.Stat | undefined = StorageService.trashFileStat(trash)
      if (!before) continue
      if (before.size > 0) {
        await DBHelper.recordTrashFallback(row)
        continue
      }
      const receipt: string = await DBHelper.archiveHint('pdfFallback:' + itemId + ':' + row.id)
      // Old unscoped receipts can outlive a conflicting primary. Only a
      // fresh trash projection (or the returning primary) may supersede them.
      if (receipt) continue
      const evidence: string = await StorageService.legacyTrashEvidence(row, root, trash)
      if (evidence) await DBHelper.recordTrashFallback(row, evidence.slice(65), evidence.slice(0, 64))
    }
  }

  private static async publicationSource(row: Attachment, context: common.UIAbilityContext,
    recoveries: Map<string, RetainedDuplicate>, pinnedSources: Map<string, string>,
    wrapperConflicts: Set<string>, preferTrash: boolean, restores?: Map<string, string>): Promise<string> {
    let path: string = StorageService.resolveAttachmentPath(row, context)
    let requested: boolean = false
    if (restores && StorageService.isExternalStorage()) {
      const root: string = PreferencesUtil.getStorageUri()
      let intent: string = await DBHelper.archiveHint('pdfRestore:' + row.itemId + ':' + row.id)
      if (!StorageService.isExternalStorage() || root !== PreferencesUtil.getStorageUri()) return ''
      const expected: string = row.createdTime + ':' + row.fileName + '/' + root
      if (intent === expected || intent.startsWith(expected + '\n')) {
        // An older managed mirror may have reappeared after an interrupted
        // restore. Resolve the requested copy before trusting that mirror.
        const uri: string = StorageService.normalizeFolderUri(root)
        const dir: string = StorageService.uriToPath(uri + '/' + TRASH_DIR + '/' + row.id)
        const trash: string = dir + '/' + row.fileName
        if (!StorageService.isValidHexId(row.id) || !row.fileName || /[\\/]/.test(row.fileName) ||
          row.fileName === '.' || row.fileName === '..') return ''
        try {
          const exists: boolean = StorageService.legacyAttachmentExists(trash, row, true)
          let evidence: string = intent.slice(expected.length + 1)
          if (exists || /^[a-f0-9]{64}\n/.test(evidence)) {
            if (exists && (!StorageService.wrapperAvailable(dir, true) || !fs.lstatSync(trash).isFile())) return ''
            if (exists && fs.statSync(trash).size > 0) {
              if (evidence !== 'primary') {
                await DBHelper.updatePdfRestoreIntent(row, intent, expected + '\nprimary')
                intent = expected + '\nprimary'
              }
              path = trash
              requested = true
              preferTrash = true
            } else {
              // An empty read after an interrupted restore can be transient.
              // Never replace an observed primary or a pinned but changed alternate.
              if (!evidence && exists) {
                evidence = await StorageService.legacyTrashEvidence(row, root, trash)
                if (!evidence) return ''
                const updated: string = expected + '\n' + evidence
                await DBHelper.updatePdfRestoreIntent(row, intent, updated)
                if (await DBHelper.archiveHint('pdfRestore:' + row.itemId + ':' + row.id) !== updated) return ''
                intent = updated
              }
              const alternate: string = evidence.slice(65)
              const digest: string = evidence.slice(0, 64)
              if (!/^[a-f0-9]{64}\n/.test(evidence)) return ''
              for (const wrapper of [INCOMING_DIR, STORAGE_DIR]) {
                const parent: string = StorageService.uriToPath(uri + '/' + wrapper + '/' + row.id)
                if (alternate !== parent + '/' + row.fileName ||
                  StorageService.externalWrapperCollidesWithManagedItem(uri, wrapper, row) ||
                  !StorageService.wrapperAvailable(parent, true) || !fs.lstatSync(alternate).isFile()) continue
                if (await StorageService.wrapperDigest(alternate, '') !== digest ||
                  (StorageService.attachmentPathExists(trash, true) && fs.statSync(trash).size !== 0)) return ''
                pinnedSources.set(alternate, digest)
                restores.set(row.id, intent)
                return alternate
              }
              return ''
            }
          } else if (path && fs.statSync(path).size > 0) {
            // ENOENT alone cannot authorize an older staging file. With no
            // ordinary source left, only a verified recovery receipt can win.
            wrapperConflicts.add(row.id + '/' + TRASH_DIR)
            return ''
          }
        } catch (_unavailable) {
          // A disappearing provider is not evidence of an empty placeholder.
          wrapperConflicts.add(row.id + '/' + TRASH_DIR)
          return ''
        }
        restores.set(row.id, intent)
      }
    }
    if (path) {
      try {
        if (!StorageService.isExternalStorage()) return path
        let source: fs.Stat = fs.statSync(path)
        if (source.size !== 0) {
          // A competing file may appear while the isolated copy is being
          // restored. A retry must not turn that conflict into a publication.
          const uri: string = StorageService.normalizeFolderUri(PreferencesUtil.getStorageUri())
          if (path.endsWith('/' + INCOMING_DIR + '/' + row.id + '/' + row.fileName) ||
            path.endsWith('/' + TRASH_DIR + '/' + row.id + '/' + row.fileName) ||
            path.endsWith('/' + STORAGE_DIR + '/' + row.id + '/' + row.fileName) ||
            (row.relativePath && path === StorageService.uriToPath(uri + '/' + row.relativePath))) {
            const copies: RetainedDuplicate[] = await StorageService.retainedExternalCopies(row, uri)
            const incoming: string = StorageService.uriToPath(uri + '/' + INCOMING_DIR + '/' +
              row.id + '/' + row.fileName)
            const trash: string = StorageService.uriToPath(uri + '/' + TRASH_DIR + '/' +
              row.id + '/' + row.fileName)
            const legacy: string = StorageService.uriToPath(uri + '/' + STORAGE_DIR + '/' +
              row.id + '/' + row.fileName)
            const candidates: Set<string> = new Set<string>([trash, incoming, legacy])
            if (row.relativePath && StorageService.isSafeManagedRelativePath(row.relativePath)) {
              candidates.add(StorageService.uriToPath(uri + '/' + row.relativePath))
            }
            const occupied: string[] = []
            for (const candidate of candidates) {
              if (StorageService.legacyAttachmentExists(candidate, row, true) &&
                fs.statSync(candidate).size > 0 && (candidate === path ||
                StorageService.wrapperAvailable(candidate.slice(0, candidate.lastIndexOf('/')), true))) {
                occupied.push(candidate)
              }
            }
            let selectedDigest: string = ''
            const restoredDigest: string = requested ? await StorageService.wrapperDigest(trash, '') : ''
            if (requested && !restoredDigest) {
              wrapperConflicts.add(row.id + '/' + TRASH_DIR)
              return ''
            }
            // A duplicate receipt identifies the isolated file, not a
            // later edit made to the copy the user explicitly restored.
            if (preferTrash && copies.length && occupied.includes(trash)) {
              const edited: string = restoredDigest || await StorageService.wrapperDigest(trash, '')
              if (edited && (copies.length > 1 || copies[0].digest !== edited)) {
                wrapperConflicts.add(row.id + '/recovery')
                copies.length = 0
              }
            }
            if (copies.length > 1) return ''
            if (occupied.length > 1) {
              // Explicit restore means the user's preserved version, which
              // may contain edits made since the last backup. Ordinary repair
              // prefers the pinned bytes when there is no restore intent.
              const digests: Map<string, string> = new Map<string, string>()
              for (const candidate of occupied) {
                const digest: string = candidate === trash && restoredDigest ? restoredDigest :
                  await StorageService.wrapperDigest(candidate, copies[0]?.digest ?? '')
                digests.set(candidate, digest)
                if (digest && (!selectedDigest || (digest === row.promotionDigest &&
                  selectedDigest !== row.promotionDigest && !(preferTrash && path === trash)))) {
                  selectedDigest = digest
                  path = candidate
                }
              }
              for (const candidate of occupied) {
                if (selectedDigest && digests.get(candidate) === selectedDigest) continue
                const wrapper: string = candidate === trash ? TRASH_DIR : candidate === incoming ? INCOMING_DIR : STORAGE_DIR
                wrapperConflicts.add(row.id + '/' + wrapper)
              }
              if (selectedDigest) {
                source = fs.statSync(path)
              } else if (!copies.length) return ''
            }
            // A normal wrapper may contain a legitimate same-size edit,
            // e.g. after the category copy was moved to trash. Validate
            // the actual PDF and bind installation to these exact bytes.
            // An isolated recovery still requires its original receipt.
            if (!copies.length) {
              const digest: string = selectedDigest || restoredDigest || await StorageService.sha256File(path, true, '', true)
              if (row.isPrimary && row.promotionDigest && digest !== row.promotionDigest &&
                source.size === row.fileSize &&
                !await StorageService.verifyPdfRevision(row, path, source.size, digest)) return ''
              pinnedSources.set(path, digest)
            }
            for (const recovery of copies) {
              if (!recovery.digest || (row.promotionDigest && row.promotionDigest !== recovery.digest)) return ''
              if (!await StorageService.verifiedRecoveryCopy(recovery, path)) {
                // A stale legacy/trash file must not displace a verified
                // sibling. Leave both files alone if the original name is busy.
                return StorageService.restoreRetainedDuplicate(row, recoveries, path, source)
              }
              // Keep the receipt through the preflight, actual copy and
              // publication. A staging file can change after the first read.
              recoveries.set(row.id, recovery)
            }
          }
          return path
        }
        if (!fs.lstatSync(path).isFile()) return ''
      } catch (_offline) {
        return ''
      }
    }
    // Keep an empty placeholder in place. The normal publication planner
    // selects a separate destination instead of replacing that file.
    return StorageService.restoreRetainedDuplicate(row, recoveries, path)
  }

  // The filesystem unlink and SQLite commit cannot be atomic. If the
  // transaction failed, retire the orphaned receipt only after validating
  // the committed bytes again. Reappearance of the original rolls it back.
  private static async releaseMissingRecovery(recovery: RetainedDuplicate, uri: string): Promise<boolean> {
    const row: Attachment = recovery.row
    if (!recovery.removed || !/^[a-f0-9]{64}$/.test(recovery.digest) ||
      (row.promotionDigest && row.promotionDigest !== recovery.digest)) return false
    const revision: number = StorageService.locationRevision
    const live: string = StorageService.resolveExternalAttachmentPath(row, true)
    let before: fs.Stat
    try {
      if (!live || live === recovery.path || !fs.lstatSync(live).isFile()) return false
      before = fs.statSync(live)
    } catch (_unavailable) {
      return false
    }
    const safe: () => boolean = (): boolean => revision === StorageService.locationRevision &&
      !StorageService.switchingToSandbox && uri === StorageService.normalizeFolderUri(PreferencesUtil.getStorageUri()) &&
      StorageService.resolveExternalAttachmentPath(row, true) === live && StorageService.sameCleanupFile(live, before) &&
      !StorageService.attachmentPathExists(recovery.path, true)
    if (before.size !== row.fileSize || await StorageService.sha256File(live, true) !== recovery.digest ||
      !safe()) return false
    await DBHelper.releaseMigrationFallback(recovery.registrations[0], row, recovery.digest,
      recovery.registrations.slice(1), safe, true)
    return true
  }

  private static async currentRecoveryRegistration(recovery: RetainedDuplicate): Promise<boolean> {
    const uri: string = StorageService.normalizeFolderUri(PreferencesUtil.getStorageUri())
    const entries: RetainedDuplicate[] = await StorageService.retainedExternalCopies(recovery.row, uri)
    if (!recovery.digest || entries.length !== 1 || entries[0].path !== recovery.path ||
      entries[0].digest !== recovery.digest ||
      entries[0].registrations.length !== recovery.registrations.length) return false
    const keys: Set<string> = new Set<string>(entries[0].registrations)
    return recovery.registrations.every((key: string): boolean => keys.has(key))
  }

  private static async verifiedRecoveryCopy(recovery: RetainedDuplicate, path: string): Promise<boolean> {
    try {
      const current: () => boolean = await DBHelper.migrationWriteGuard()
      if (!current() || !await StorageService.currentRecoveryRegistration(recovery) ||
        !current() || !fs.lstatSync(path).isFile()) return false
      const before: fs.Stat = fs.statSync(path)
      return before.size === recovery.row.fileSize && await StorageService.sha256File(path, true) === recovery.digest &&
        current() && StorageService.sameCleanupFile(path, before) && fs.lstatSync(path).isFile()
    } catch (_offline) {
      return false
    }
  }

  private static async editedRecoveryWithValidPublication(recovery: RetainedDuplicate): Promise<boolean> {
    try {
      const live: string = StorageService.resolveExternalAttachmentPath(recovery.row, true)
      if (!live || live === recovery.path || !fs.lstatSync(recovery.path).isFile()) return false
      const changed: boolean = await StorageService.sha256File(recovery.path, true) !== recovery.digest
      return changed && await StorageService.verifiedRecoveryCopy(recovery, live) &&
        StorageService.resolveExternalAttachmentPath(recovery.row, true) === live
    } catch (_offline) {
      return false
    }
  }

  // Only restore an isolated external duplicate if no regular copy remains.
  // A filename alone (including a generated recovery name) is never proof
  // of ownership. Recheck the recorded bytes even after a process restart.
  private static async restoreRetainedDuplicate(row: Attachment,
    recoveries?: Map<string, RetainedDuplicate>, placeholder: string = '', fallback?: fs.Stat): Promise<string> {
    if (!StorageService.isExternalStorage() || !StorageService.externalPermissionHealthy ||
      !StorageService.isValidHexId(row.id) || !row.fileName || /[\\/]/.test(row.fileName) ||
      row.fileName === '.' || row.fileName === '..' || row.fileSize <= 0) return ''
    const revision: number = StorageService.locationRevision
    try {
      const uri: string = StorageService.normalizeFolderUri(PreferencesUtil.getStorageUri())
      const missing: () => boolean = (): boolean => StorageService.resolveExternalAttachmentPath(row, true) === placeholder &&
        (!placeholder || (fs.lstatSync(placeholder).isFile() && (fallback ?
          StorageService.sameCleanupFile(placeholder, fallback) : fs.statSync(placeholder).size === 0)))
      if (!uri || !missing()) return ''
      const current: () => boolean = await DBHelper.migrationWriteGuard()
      if (!current()) return ''
      const copies: RetainedDuplicate[] = await StorageService.retainedExternalCopies(row, uri)
      if (copies.length !== 1) return ''
      const recovery: RetainedDuplicate = copies[0]
      const candidate: string = recovery.path
      const original: string = recovery.original
      const digest: string = recovery.digest
      if (!/^[a-f0-9]{64}$/.test(digest) || (row.promotionDigest && row.promotionDigest !== digest)) return ''
      const folder: string = original.substring(0, original.lastIndexOf('/'))
      const safe: () => boolean = (): boolean => current() && revision === StorageService.locationRevision &&
        !StorageService.switchingToSandbox && StorageService.isExternalStorage() &&
        StorageService.externalPermissionHealthy && uri === StorageService.normalizeFolderUri(PreferencesUtil.getStorageUri()) &&
        StorageService.wrapperAvailable(folder, true) && !fs.lstatSync(folder.substring(0, folder.lastIndexOf('/'))).isSymbolicLink() &&
        fs.lstatSync(candidate).isFile() && (!StorageService.attachmentPathExists(original, true) ||
          (!!recoveries && fs.lstatSync(original).isFile() && fs.statSync(original).size === 0)) &&
        missing()
      if (!safe()) return ''
      const stat: fs.Stat = fs.statSync(candidate)
      if (stat.size !== row.fileSize || await StorageService.sha256File(candidate, true) !== digest ||
        !safe() || !StorageService.sameCleanupFile(candidate, stat)) return ''
      if (recoveries) {
        // Never retire the only verified copy until publication and the
        // external directory index have both committed.
        recoveries.set(row.id, recovery)
        return candidate
      }
      // Immediate recovery has no committed publication. A writer may
      // change an already-read block during the final asynchronous read.
      // Keep the receipt and candidate until the publisher has committed
      // an independent copy and its directory index.
      const installed: boolean = await StorageService.copyPdfIfChanged(candidate, original, false,
        undefined, folder, recovery)
      if (!installed && !StorageService.attachmentPathExists(original, true)) return ''
      if (!current() || !StorageService.sameCleanupFile(candidate, stat) ||
        StorageService.resolveExternalAttachmentPath(row, true) !== original ||
        !await StorageService.verifiedRecoveryCopy(recovery, original)) return ''
      if (!await StorageService.readCleanupBytes(original, candidate, row.fileSize) ||
        !await StorageService.verifiedRecoveryCopy(recovery, candidate) ||
        !await StorageService.verifiedRecoveryCopy(recovery, original) || !current() ||
        revision !== StorageService.locationRevision ||
        StorageService.resolveExternalAttachmentPath(row, true) !== original) return ''
      return original
    } catch (_unavailable) {
      return ''
    }
  }

  // An uncooperative editor can still write in the gap between the last
  // verification and unlink. Where the provider supports descriptor stats,
  // keep both inodes open and compare them again before releasing either.
  private static async heldDuplicateMatches(live: fs.File, isolated: fs.File, size: number): Promise<boolean> {
    try {
      if (fs.statSync(live.fd).size !== size || fs.statSync(isolated.fd).size !== size) return false
      const capacity: number = StorageService.cleanupBlockBytes
      let a: Uint8Array = new Uint8Array(capacity)
      let b: Uint8Array = new Uint8Array(capacity)
      for (let offset: number = 0; offset < size; offset += capacity) {
        const count: number = Math.min(size - offset, capacity)
        if (count < capacity) {
          a = new Uint8Array(count)
          b = new Uint8Array(count)
        }
        if (await fs.read(live.fd, a.buffer) !== count ||
          await fs.read(isolated.fd, b.buffer) !== count) return false
        for (let i: number = 0; i < count; i++) {
          if (a[i] !== b[i]) return false
        }
      }
      return fs.statSync(live.fd).size === size && fs.statSync(isolated.fd).size === size
    } catch (_offline) {
      return false
    }
  }

  // The retired inode is still open. Re-materialize it in an empty private
  // work directory and install it without replacing a new writer's file.
  private static async restoreHeldDuplicate(reader: fs.File, original: string, directory: string,
    verify: boolean = false): Promise<string> {
    const firstAttempt: string = directory ? directory + '/copy.pdf' :
      StorageService.uniqueMigrationPath(original, '.citeora-recovery-')
    let partial: fs.Stat | undefined = undefined
    let temporary: string = firstAttempt
    try {
      const size: number = fs.statSync(reader.fd).size
      try {
        fs.lseek(reader.fd, 0, fs.WhenceType.SEEK_SET)
        await fs.copyFile(reader.fd, temporary)
        if (fs.statSync(temporary).size !== size ||
          (verify && !await StorageService.sameHeldCopy(reader, temporary, size, true))) throw new Error('Incomplete descriptor copy')
      } catch (_unsupported) {
        // Some providers support read but not copyFile on an open FD.
        // Keep any partial first attempt until recovery succeeds.
        if (StorageService.attachmentPathExists(firstAttempt, true)) partial = fs.statSync(firstAttempt)
        temporary = directory ? directory + '/stream.pdf' :
          StorageService.uniqueMigrationPath(original, '.citeora-recovery-')
        const out: fs.File = fs.openSync(temporary, fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.NOFOLLOW)
        try {
          const capacity: number = StorageService.cleanupBlockBytes
          let data: ArrayBuffer = new ArrayBuffer(capacity)
          let offset: number = 0
          let writeLimit: number = capacity
          while (offset < size) {
            if (size - offset < data.byteLength) data = new ArrayBuffer(size - offset)
            const count: number = await StorageService.readHeldBlock(reader, data, offset, verify)
            if (count <= 0 || count > data.byteLength) return ''
            let written: number = 0
            while (written < count) {
              const end: number = Math.min(count, written + writeLimit)
              const part: ArrayBuffer = written === 0 && end === data.byteLength ? data : data.slice(written, end)
              const accepted: number = await fs.write(out.fd, part)
              if (accepted <= 0 || accepted > part.byteLength) return ''
              if (accepted < part.byteLength) writeLimit = accepted
              written += accepted
            }
            offset += count
          }
        } finally {
          fs.closeSync(out)
        }
      }
      if (fs.statSync(temporary).size !== size || (verify &&
        !await StorageService.sameHeldCopy(reader, temporary, size, true))) return ''
      const recovered: string = StorageService.uniqueMigrationPath(original, '.citeora-recovery-')
      fs.moveFileSync(temporary, recovered, 1)
      if (partial && partial.size <= size && (verify || partial.size === 0 ||
        await StorageService.readCleanupBytes(firstAttempt, recovered, partial.size)) &&
        StorageService.sameCleanupFile(firstAttempt, partial)) StorageService.removeFileIfExists(firstAttempt)
      return recovered
    } catch (_offline) {
      hilog.warn(DOMAIN, TAG, 'Recovery of an open duplicate was interrupted')
      return ''
    }
  }

  // A new writer may have changed an already-read block during the last
  // asynchronous pass, without advancing coarse timestamps. Move the
  // candidate aside without replacement, then verify its actual bytes.
  // Never unlink the original name after yielding: it could be reused.
  private static async retireLargeDuplicate(path: string, live: string, source: fs.Stat,
    current: () => boolean, owner?: Attachment, expectedDigest: string = ''): Promise<boolean> {
    // A retry can itself be interrupted when retiring a retained duplicate.
    // Generate a sibling of the original PDF, never a nested recovery suffix.
    const original: string = owner ? path.slice(0, path.lastIndexOf('/') + 1) + owner.fileName : path
    let saved: string = StorageService.uniqueMigrationPath(original, '.citeora-recovery-')
    // The successful comparison just populated the live digest cache.
    const digest: string = expectedDigest || await StorageService.sha256File(live)
    let moved: boolean = false
    let uncertain: boolean = false
    let recoveryDirectory: string = ''
    const readers: fs.File[] = []
    try {
      if (!current() || !StorageService.sameCleanupFile(live, source) ||
        StorageService.attachmentPathExists(saved, true)) return false
      uncertain = true
      fs.moveFileSync(path, saved, 1)
      uncertain = false
      moved = true
      const copy: fs.Stat = fs.statSync(saved)
      if (copy.size !== source.size || !await StorageService.freshCleanupDigest(saved, live) ||
        !current() || !StorageService.sameCleanupFile(live, source) ||
        !StorageService.sameCleanupFile(saved, copy) || StorageService.attachmentPathExists(path, true)) return false
      // The comparison above can finish with stale bytes from either file.
      // Reopen both paths even for staging/trash siblings retired after
      // releasing the receipt. Their digest was pinned before isolation.
      if (expectedDigest && !await StorageService.readCleanupBytes(saved, live, source.size)) return false
      // Hold nonblocking shared locks through unlink for providers and
      // editors that support advisory locking. A busy file must be kept.
      for (const name of [live, saved]) {
        const reader: fs.File = fs.openSync(name, fs.OpenMode.READ_ONLY)
        readers.push(reader)
        if (typeof reader.tryLock === 'function') reader.tryLock(false)
      }
      if (!digest || await StorageService.sha256File(saved, true) !== digest ||
        await StorageService.sha256File(live, true, saved) !== digest || !current() ||
        !StorageService.sameCleanupFile(live, source) || !StorageService.sameCleanupFile(saved, copy) ||
        StorageService.attachmentPathExists(path, true)) return false
      let held: boolean = false
      try {
        const first: fs.Stat = fs.statSync(readers[0].fd)
        const second: fs.Stat = fs.statSync(readers[1].fd)
        if (first.ino !== source.ino || second.ino !== copy.ino ||
          first.size !== source.size || second.size !== copy.size) return false
        held = true
      } catch (_unsupported) {
        // A provider rejecting descriptor access cannot guarantee recovery.
        // Path-only adapters that report the descriptor as an absent path
        // must independently re-read both files after native hashing.
        const code: number = (_unsupported as BusinessError).code
        if (code && code !== 13900002) return false
        if (await StorageService.sha256File(saved, true) !== digest ||
          await StorageService.sha256File(live, true) !== digest || !current() ||
          !StorageService.sameCleanupFile(live, source) || !StorageService.sameCleanupFile(saved, copy) ||
          StorageService.attachmentPathExists(path, true)) return false
        // A shared lock on both readers spans the fresh hashes and unlink.
        // Without descriptor recovery or locks, re-open both paths for a
        // bounded asynchronous comparison. Retain larger uncertain copies.
        if (readers.some((file: fs.File): boolean => typeof file.tryLock !== 'function')) {
          if (source.size > StorageService.maxPathOnlyCleanupBytes ||
            !await StorageService.readCleanupBytes(saved, live, source.size)) return false
          // A last-block read may have raced a write to an earlier block.
          // Bind both fresh reads to the pre-isolation digest in parallel.
          const confirmed: string[] = await Promise.all([StorageService.sha256File(saved, true),
            StorageService.sha256File(live, true)])
          // A write can finish after the final hash consumed a block. Compare
          // the full bounded pair again without yielding between blocks.
          if (confirmed[0] !== digest || confirmed[1] !== digest ||
            !await StorageService.filesMatchBySha256(saved, live, true) ||
            !current() || !StorageService.sameCleanupFile(live, source) || !StorageService.sameCleanupFile(saved, copy) ||
            StorageService.attachmentPathExists(path, true)) return false
        }
      }
      // Check that the provider permits creating a separate recovery
      // location before removing the verified duplicate's directory entry.
      if (held) {
        recoveryDirectory = fs.mkdtempSync(original.slice(0, original.lastIndexOf('/') + 1) + '.citeora-restore-')
        if (!recoveryDirectory || !current() || !StorageService.sameCleanupFile(live, source) ||
          !StorageService.sameCleanupFile(saved, copy) || StorageService.attachmentPathExists(path, true)) return false
      }
      try {
        fs.unlinkSync(saved)
      } catch (error) {
        if (!held || StorageService.attachmentPathExists(saved, true)) throw error as Error
      }
      moved = false
      if (held && (!await StorageService.heldDuplicateMatches(readers[0], readers[1], source.size) ||
        !StorageService.sameCleanupFile(live, source))) {
        const restored: string = await StorageService.restoreHeldDuplicate(readers[1], original, recoveryDirectory)
        if (restored) {
          saved = restored
          moved = true
        }
        return false
      }
      return true
    } catch (e) {
      // An existing destination belongs to the competing writer.
      if ((e as BusinessError).code === 13900015) uncertain = false
      return false
    } finally {
      for (const reader of readers) {
        try {
          fs.closeSync(reader)
        } catch (_closed) {
          hilog.warn(DOMAIN, TAG, 'Failed to close a cleanup reader')
        }
      }
      if (recoveryDirectory) {
        try {
          if (!fs.listFileSync(recoveryDirectory).length) fs.rmdirSync(recoveryDirectory)
        } catch (_busy) {
          hilog.warn(DOMAIN, TAG, 'Recovery directory cleanup deferred')
        }
      }
      StorageService.fileHashCache.delete(saved)
      StorageService.fileHashCache.delete(path)
      if (moved) {
        try {
          fs.moveFileSync(saved, path, 1)
        } catch (_conflict) {
          // A replacement may already occupy path. Keep both versions.
          uncertain = true
        }
      }
      if (uncertain) {
        // A provider can report failure after either move has taken effect.
        // Never move unconfirmed bytes back over a path another writer owns.
        let keep: boolean = true
        try {
          keep = StorageService.attachmentPathExists(saved, true)
        } catch (_offline) {
          // Retain the recovery path if the volume became unavailable.
        }
        if (keep) {
          await DBHelper.retainMigrationFallback(saved, owner, digest)
          if (owner) await StorageService.restoreRetainedDuplicate(owner)
        }
      }
    }
  }

  /** Remove one verified import's PDF from private storage, leaving metadata intact. */
  static async removePrivateAttachmentCopy(
    attachment: Attachment,
    context: common.UIAbilityContext
  ): Promise<boolean> {
    const idPattern: RegExp = new RegExp('^[0-9a-fA-F]{8}$')
    if (!idPattern.test(attachment.id) || attachment.fileName.indexOf('/') >= 0 ||
      attachment.fileName.indexOf('\\') >= 0) return false
    const privateDir: string = context.filesDir + '/' + STORAGE_DIR + '/' + attachment.id
    const privatePath: string = privateDir + '/' + attachment.fileName
    try {
      if (fs.accessSync(privatePath)) {
        if (StorageService.switchingToSandbox || !StorageService.isExternalStorage()) return false
        const revision: number = StorageService.locationRevision
        const authoritativePath: string = StorageService.resolveExternalAttachmentPath(attachment)
        const local: fs.Stat = fs.statSync(privatePath)
        let remote: fs.Stat | null = null
        let verified: boolean = false
        if (authoritativePath.length > 0 && authoritativePath !== privatePath) {
          remote = fs.statSync(authoritativePath)
          // A cached comparison can predate an in-place replacement.
          StorageService.fileHashCache.delete(privatePath)
          StorageService.fileHashCache.delete(authoritativePath)
          verified = await StorageService.filesMatchBySha256(authoritativePath, privatePath)
        }
        // Check ownership after hashing. A second owner can appear while
        // the files are being read, including an article in the trash.
        const alias: string = STORAGE_DIR + '/' + attachment.id + '/' + attachment.fileName
        const ownAlias: boolean = attachment.isPrimary && attachment.relativePath === alias && attachment.itemId > 0
        const reserved = async (): Promise<boolean> => {
          const paths: Set<string> = await DBHelper.migrationReservedPaths(attachment.id,
            ownAlias ? attachment.itemId : 0, false, ownAlias ? alias : '')
          return StorageService.reservedPrivateName(
            StorageService.reservedMigrationNames(paths, privateDir, true), attachment.fileName)
        }
        if (await reserved()) return true
        if (!verified || !remote) {
          hilog.warn(DOMAIN, TAG,
            `Private PDF retained until an identical external copy is verified: ${attachment.id}`)
          return false
        }
        if (!await StorageService.sameCleanupBytes(authoritativePath, privatePath, local.size, true)) return false
        let unchanged: () => boolean = (): boolean => true
        if (local.size > StorageService.cleanupBlockBytes) {
          unchanged = await DBHelper.migrationWriteGuard()
          if (!unchanged()) return false
          if (await reserved()) return true
          // A same-size edit during the ownership lookup is invisible to
          // coarse timestamps. Read again only after that final lookup.
          if (!await StorageService.confirmLargeCopy(authoritativePath, privatePath, local.size) || !unchanged()) return false
        }
        // A sandbox switch can claim an existing copy before preferences
        // change. Never act on the old verification after that boundary.
        if (revision !== StorageService.locationRevision || StorageService.switchingToSandbox ||
          !StorageService.isExternalStorage() ||
          StorageService.resolveExternalAttachmentPath(attachment, true) !== authoritativePath ||
          !StorageService.sameCleanupFile(privatePath, local) ||
          !StorageService.sameCleanupFile(authoritativePath, remote)) return false
        if (local.size > StorageService.cleanupBlockBytes) {
          if (!await StorageService.retireLargeDuplicate(privatePath, authoritativePath, remote, (): boolean =>
            unchanged() && revision === StorageService.locationRevision && !StorageService.switchingToSandbox &&
            StorageService.isExternalStorage() &&
            StorageService.resolveExternalAttachmentPath(attachment, true) === authoritativePath)) return false
        } else fs.unlinkSync(privatePath)
      }
      if (fs.accessSync(privatePath)) return false
      if (fs.accessSync(privateDir) && fs.listFileSync(privateDir).length === 0) fs.rmdirSync(privateDir)
      return true
    } catch (e) {
      hilog.warn(DOMAIN, TAG,
        `removePrivateAttachmentCopy failed for ${attachment.id}: ${(e as Error).message}`)
      return false
    }
  }

  // An edited staging/trash sibling is no longer a duplicate. Only treat
  // that as a recoverable conflict after proving the published bytes and
  // positively reading a different, regular file at the other path.
  private static async preservePublishedConflict(row: Attachment, published: string, path: string,
    source: fs.Stat, copy: fs.Stat, committedDigest?: string): Promise<boolean> {
    try {
      if (source.size !== row.fileSize || copy.size <= 0 ||
        !fs.lstatSync(path).isFile() || !fs.lstatSync(published).isFile()) return false
      const current: () => boolean = await DBHelper.migrationWriteGuard()
      let digest: string = row.promotionDigest || committedDigest || ''
      // Older and supplementary attachments have no promotion digest.
      // After a restart the recovery receipt may already have been released.
      // Stability alone cannot establish that the managed file is readable.
      if (!digest && committedDigest !== undefined &&
        StorageService.findManagedExternalAttachmentPath(row, true) === published &&
        StorageService.hasPdfEnvelope(published)) {
        digest = await StorageService.sha256File(published, true, '', true)
      }
      return /^[a-f0-9]{64}$/.test(digest) && current() && await StorageService.sha256File(path, true) !== digest &&
        await StorageService.sha256File(published, true) === digest && current() &&
        StorageService.resolveExternalAttachmentPath(row, true) === published &&
        StorageService.sameCleanupFile(published, source) && StorageService.sameCleanupFile(path, copy)
    } catch (_unavailable) {
      return false
    }
  }

  // An external writer can replace either path while the digest is being
  // read. Reopen both files and check the active publication before unlink.
  // null means the path holds a confirmed edit and must be left in place.
  private static async removePublishedDuplicate(attachment: Attachment, dir: string, path: string,
    recovery?: RetainedDuplicate, committedDigest?: string): Promise<boolean | null> {
    const revision: number = StorageService.locationRevision
    const published: string = StorageService.resolveExternalAttachmentPath(attachment)
    if (!published || published === path || !StorageService.wrapperAvailable(dir)) return false
    try {
      const source: fs.Stat = fs.statSync(published)
      const copy: fs.Stat = fs.statSync(path)
      if (source.size !== copy.size || !await StorageService.freshCleanupDigest(published, path)) {
        const preserved: boolean = !recovery &&
          await StorageService.preservePublishedConflict(attachment, published, path, source, copy, committedDigest) &&
          revision === StorageService.locationRevision && !StorageService.switchingToSandbox &&
          StorageService.isExternalStorage() && StorageService.wrapperAvailable(dir)
        return preserved ? null : false
      }
      const unchanged: () => boolean = await DBHelper.migrationWriteGuard()
      if (!unchanged() || (recovery && !await StorageService.currentRecoveryRegistration(recovery)) ||
        !await StorageService.sameCleanupBytes(published, path, source.size) ||
        !unchanged() || revision !== StorageService.locationRevision || StorageService.switchingToSandbox ||
        !StorageService.isExternalStorage() || !StorageService.wrapperAvailable(dir) ||
        StorageService.resolveExternalAttachmentPath(attachment, true) !== published ||
        !StorageService.sameCleanupFile(published, source) || !StorageService.sameCleanupFile(path, copy)) return false
      if (source.size > StorageService.cleanupBlockBytes) {
        return await StorageService.retireLargeDuplicate(path, published, source, (): boolean =>
          unchanged() && revision === StorageService.locationRevision && !StorageService.switchingToSandbox &&
          StorageService.isExternalStorage() && StorageService.wrapperAvailable(dir) &&
          StorageService.resolveExternalAttachmentPath(attachment, true) === published, attachment, recovery?.digest ?? '')
      }
      fs.unlinkSync(path)
      return true
    } catch (_unavailable) {
      return false
    }
  }

  // An empty file is not a duplicate we own. Leave it untouched without
  // failing every future sync once a complete managed copy is available.
  private static preserveEmptyPlaceholder(path: string, row: Attachment): boolean | null {
    try {
      if (fs.statSync(path).size !== 0) return false
      if (!fs.lstatSync(path).isFile()) return null
      const managed: string = StorageService.resolveExternalAttachmentPath(row, true)
      if (!managed || managed === path || !fs.lstatSync(managed).isFile()) return null
      const size: number = fs.statSync(managed).size
      return size > 100 && size === row.fileSize ? true : null
    } catch (_offline) {
      // Unknown file identity blocks cleanup, even if a retry would succeed.
      return null
    }
  }

  /** Remove the app-owned external incoming staging copy after publish. */
  private static async removeExternalStagingAttachmentCopy(attachment: Attachment, committedDigest?: string): Promise<boolean> {
    if (!StorageService.isExternalStorage() || !StorageService.isValidHexId(attachment.id) ||
      attachment.fileName.length === 0 || attachment.fileName.indexOf('/') >= 0 ||
      attachment.fileName.indexOf('\\') >= 0) return true
    const rootUri: string = StorageService.normalizeFolderUri(PreferencesUtil.getStorageUri())
    if (rootUri.length === 0) return false
    const storageDir: string = StorageService.uriToPath(rootUri) + '/' + INCOMING_DIR
    const stagingDir: string = storageDir + '/' + attachment.id
    const stagingPath: string = stagingDir + '/' + attachment.fileName
    try {
      if (fs.accessSync(stagingPath)) {
        const placeholder: boolean | null = StorageService.preserveEmptyPlaceholder(stagingPath, attachment)
        if (placeholder !== false) return placeholder === true
        const removed: boolean | null = await StorageService.removePublishedDuplicate(attachment, stagingDir,
          stagingPath, undefined, committedDigest)
        if (removed !== true) return removed === null
      }
      if (fs.accessSync(stagingPath)) return false
      if (fs.accessSync(stagingDir) && fs.listFileSync(stagingDir).length === 0) fs.rmdirSync(stagingDir)
      if (fs.accessSync(storageDir) && fs.listFileSync(storageDir).length === 0) fs.rmdirSync(storageDir)
      return true
    } catch (e) {
      hilog.warn(DOMAIN, TAG,
        `removeExternalStagingAttachmentCopy failed for ${attachment.id}: ${(e as Error).message}`)
      return false
    }
  }

  /** Remove a restored item's verified PDF from the external trash area. */
  private static async removeExternalTrashAttachmentCopy(attachment: Attachment, committedDigest?: string): Promise<boolean> {
    if (!StorageService.isExternalStorage() || !StorageService.isValidHexId(attachment.id) ||
      attachment.fileName.length === 0 || attachment.fileName.indexOf('/') >= 0 ||
      attachment.fileName.indexOf('\\') >= 0) return true
    const rootUri: string = StorageService.normalizeFolderUri(PreferencesUtil.getStorageUri())
    if (rootUri.length === 0) return false
    const trashRoot: string = StorageService.uriToPath(rootUri) + '/' + TRASH_DIR
    const trashDir: string = trashRoot + '/' + attachment.id
    const trashPath: string = trashDir + '/' + attachment.fileName
    try {
      if (fs.accessSync(trashPath)) {
        const placeholder: boolean | null = StorageService.preserveEmptyPlaceholder(trashPath, attachment)
        if (placeholder !== false) return placeholder === true
        const removed: boolean | null = await StorageService.removePublishedDuplicate(attachment, trashDir,
          trashPath, undefined, committedDigest)
        if (removed !== true) return removed === null
      }
      if (fs.accessSync(trashPath)) return false
      if (fs.accessSync(trashDir) && fs.listFileSync(trashDir).length === 0) fs.rmdirSync(trashDir)
      if (fs.accessSync(trashRoot) && fs.listFileSync(trashRoot).length === 0) fs.rmdirSync(trashRoot)
      return true
    } catch (e) {
      hilog.warn(DOMAIN, TAG,
        `removeExternalTrashAttachmentCopy failed for ${attachment.id}: ${(e as Error).message}`)
      return false
    }
  }

  // Some providers lose asynchronous access after unlink. Only recovery
  // may fall back to bounded synchronous reads, yielding between blocks.
  private static async readHeldBlock(reader: fs.File, data: ArrayBuffer, offset: number,
    recovering: boolean): Promise<number> {
    // A block is requested only inside the known length. Retry an
    // interrupted or unexpectedly empty read on the same inode first.
    try {
      const count: number = await fs.read(reader.fd, data, { offset })
      if (count > 0) return count
    } catch (_interrupted) {
      // The descriptor may support positioned reads but not lseek.
    }
    try {
      return await fs.read(reader.fd, data, { offset })
    } catch (error) {
      try {
        // Some providers support seek followed by read, but not pread.
        fs.lseek(reader.fd, offset, fs.WhenceType.SEEK_SET)
        return await fs.read(reader.fd, data)
      } catch (_unavailable) {
        if (!recovering) throw error as Error
      }
      await StorageService.yieldToUi()
      try {
        return fs.readSync(reader.fd, data, { offset })
      } catch (_offline) {
        return -1
      }
    }
  }

  // A successful read can be short, and two providers can split the same
  // range differently. Compare complete blocks even on the reverse pass.
  private static async fillHeldBlock(reader: fs.File, data: ArrayBuffer, offset: number, expected: number,
    recovering: boolean, sequential: boolean = false): Promise<boolean> {
    try {
      const bytes: Uint8Array = new Uint8Array(data)
      let block: ArrayBuffer = data
      let done: number = 0
      while (done < expected) {
        const count: number = sequential ? await fs.read(reader.fd, block) :
          await StorageService.readHeldBlock(reader, block, offset + done, recovering)
        if (count <= 0 || count > expected - done) return false
        if (done > 0) bytes.set(new Uint8Array(block, 0, count), done)
        done += count
        if (done < expected && (block === data || block.byteLength > expected - done)) {
          block = new ArrayBuffer(Math.min(count, expected - done))
        }
      }
      return true
    } catch (_unavailable) {
      return false
    }
  }

  private static async sameHeldCopy(reader: fs.File, path: string, size: number,
    recovering: boolean = false, reverse: boolean = false): Promise<boolean> {
    let copy: fs.File | undefined = undefined
    let matches: boolean = false
    try {
      copy = fs.openSync(path, fs.OpenMode.READ_ONLY)
      const left: ArrayBuffer = new ArrayBuffer(StorageService.cleanupBlockBytes)
      const right: ArrayBuffer = new ArrayBuffer(left.byteLength)
      const a: Uint32Array = new Uint32Array(left)
      const b: Uint32Array = new Uint32Array(right)
      const tailA: Uint8Array = new Uint8Array(left)
      const tailB: Uint8Array = new Uint8Array(right)
      // The preceding hash reads from the front. Revisit those early
      // blocks last, including on providers without change notifications.
      let done: number = 0
      while (done < size) {
        const offset: number = reverse ? Math.max(0, size - done - left.byteLength) : done
        const n: number = Math.min(left.byteLength, size - offset)
        if (!await StorageService.fillHeldBlock(reader, left, offset, n, recovering) ||
          !await StorageService.fillHeldBlock(copy, right, offset, n, recovering)) return false
        const words: number = Math.floor(n / 4)
        for (let i: number = 0; i < words; i++) if (a[i] !== b[i]) return false
        for (let i: number = words * 4; i < n; i++) if (tailA[i] !== tailB[i]) return false
        done += n
      }
      matches = StorageService.purgeReaderStat(reader).size === size &&
        StorageService.purgeReaderStat(copy).size === size
    } catch (_offline) {
      return false
    } finally {
      try {
        if (copy) fs.closeSync(copy)
      } catch (_busy) {
        matches = false
      }
    }
    return matches
  }

  // When the provider cannot allocate a second file, preserve small in-place
  // edits using the already allocated reserve. Stage the changed blocks and
  // their undo data before modifying it. Never stream a partial edit over it.
  private static async patchPurgeReserve(reader: fs.File, path: string, original: fs.Stat): Promise<boolean> {
    const offsets: number[] = []
    const edits: ArrayBuffer[] = []
    const undo: ArrayBuffer[] = []
    let copy: fs.File | undefined = undefined
    try {
      const current: fs.Stat = fs.statSync(reader.fd)
      if (current.size !== original.size || !StorageService.sameCleanupFile(path, original)) return false
      copy = fs.openSync(path, fs.OpenMode.READ_ONLY)
      const block: number = StorageService.cleanupBlockBytes
      const left: ArrayBuffer = new ArrayBuffer(block)
      const right: ArrayBuffer = new ArrayBuffer(block)
      const a: Uint8Array = new Uint8Array(left)
      const b: Uint8Array = new Uint8Array(right)
      let staged: number = 0
      for (let offset: number = 0; offset < original.size; offset += block) {
        const count: number = Math.min(block, original.size - offset)
        if (await StorageService.readHeldBlock(reader, left, offset, true) !== count ||
          await StorageService.readHeldBlock(copy, right, offset, true) !== count) return false
        let start: number = 0
        let end: number = count
        while (start < end && a[start] === b[start]) start++
        if (start === end) continue
        while (end > start && a[end - 1] === b[end - 1]) end--
        staged += end - start
        if (staged > StorageService.maxPathOnlyCleanupBytes || offsets.length >= 1024) return false
        offsets.push(offset + start)
        edits.push(left.slice(start, end))
        undo.push(right.slice(start, end))
      }
      if (!offsets.length || !StorageService.sameCleanupFile(reader.fd, current) ||
        !StorageService.sameCleanupFile(path, original)) return false
      const out: fs.File = fs.openSync(path, fs.OpenMode.WRITE_ONLY | fs.OpenMode.NOFOLLOW)
      let i: number = 0
      try {
        if (!StorageService.sameCleanupFile(out.fd, original)) return false
        for (; i < offsets.length; i++) {
          if (fs.writeSync(out.fd, edits[i], { offset: offsets[i] }) !== edits[i].byteLength) {
            throw new Error('Incomplete PDF recovery write')
          }
        }
      } catch (_full) {
        for (; i >= 0; i--) {
          try {
            if (fs.writeSync(out.fd, undo[i], { offset: offsets[i] }) !== undo[i].byteLength) {
              hilog.warn(DOMAIN, TAG, 'Short write while undoing a PDF reserve edit')
            }
          } catch (_failed) {
            hilog.warn(DOMAIN, TAG, 'Could not undo a PDF reserve edit')
          }
        }
        return false
      } finally {
        fs.closeSync(out)
      }
      return await StorageService.sameHeldCopy(reader, path, original.size, true)
    } catch (_offline) {
      return false
    } finally {
      try {
        if (copy) fs.closeSync(copy)
      } catch (_busy) {
        hilog.warn(DOMAIN, TAG, 'Failed to close PDF reserve after recovery')
      }
    }
  }

  // Neither a failed write nor a failed rollback tells us which bytes
  // reached disk. Only the original digest or an exact copy of the held
  // descriptor can authorize installation at the original name.
  private static async verifiedPurgeRecovery(reader: fs.File, candidate: string, digest: string): Promise<boolean> {
    try {
      if (!fs.lstatSync(candidate).isFile()) return false
      const before: fs.Stat = fs.statSync(candidate)
      if (before.size <= 0) return false
      if (await StorageService.finalCleanupHash(candidate) !== digest) {
        const held: fs.Stat = fs.statSync(reader.fd)
        if (held.size !== before.size ||
          !await StorageService.sameHeldCopy(reader, candidate, held.size, true) ||
          !StorageService.sameCleanupFile(reader.fd, held)) return false
      }
      return StorageService.sameCleanupFile(candidate, before)
    } catch (_unavailable) {
      return false
    }
  }

  // A stat-able descriptor is not necessarily seekable. Retry the probe
  // before selecting the path-only isolation route for a bounded PDF.
  private static canReadPurgePosition(reader: fs.File): boolean {
    for (let attempt: number = 0; attempt < 2; attempt++) {
      try {
        if (fs.readSync(reader.fd, new ArrayBuffer(1), { offset: 0 }) === 1) return true
      } catch (_noOffset) {
        // A provider may support explicit seeks but not positioned reads.
      }
      try {
        fs.lseek(reader.fd, 0, fs.WhenceType.SEEK_SET)
        return true
      } catch (_unavailable) {
        // Retry on the same file. Never reopen a potentially changed name.
      }
    }
    return false
  }

  // Only a newly opened descriptor can start with sequential reads.
  // A held descriptor may have been consumed by a copy or an earlier hash.
  private static boundedPurgeDigest(reader: fs.File, size: number, start: number = 0,
    capture?: Uint8Array, fresh: boolean = false): string {
    if (size <= 0 || size > StorageService.maxPathOnlyCleanupBytes || (capture && capture.length < size)) return ''
    try {
      const data: ArrayBuffer = new ArrayBuffer(Math.min(size, StorageService.cleanupBlockBytes))
      const hash: SyncHasher = Sha256Compat.createSyncHasher()
      let sequential: boolean = fresh && start === 0
      let total: number = 0
      while (total < size) {
        let count: number = 0
        if (!sequential) {
          try {
            count = fs.readSync(reader.fd, data, { offset: start + total })
          } catch (_noOffset) {
            fs.lseek(reader.fd, start + total, fs.WhenceType.SEEK_SET)
            sequential = true
          }
        }
        if (sequential) count = fs.readSync(reader.fd, data)
        if (count <= 0 || count > size - total) return ''
        const block: Uint8Array = new Uint8Array(data, 0, count)
        capture?.set(block, total)
        hash.updateSync(block)
        total += count
      }
      return hash.digestHexSync()
    } catch (_unavailable) {
      return ''
    }
  }

  private static async detachedPurgeDigest(reader: fs.File, size: number,
    capture?: Uint8Array, sequential: boolean = false): Promise<string> {
    try {
      const hash: AsyncHasher = Sha256Compat.createHasher()
      const data: ArrayBuffer = new ArrayBuffer(StorageService.cleanupBlockBytes)
      let total: number = 0
      while (total < size) {
        const count: number = sequential ? await fs.read(reader.fd, data) :
          await StorageService.readHeldBlock(reader, data, total, false)
        if (count <= 0 || count > size - total) return ''
        const block: Uint8Array = new Uint8Array(data, 0, count)
        capture?.set(block, total)
        await hash.update(block)
        total += count
      }
      return await hash.digestHex()
    } catch (_unavailable) {
      // An unavailable descriptor requires recovery from the reserve.
      return ''
    }
  }

  // Closing the last reader may free the space needed for the edit.
  // Keep at most one bounded snapshot until the write is verified.
  private static pendingPurgeEdit: PendingPurgeEdit | undefined = undefined

  private static writePurgeBytes(out: fs.File, data: ArrayBuffer, length: number): void {
    let offset: number = 0
    let limit: number = StorageService.cleanupBlockBytes
    while (offset < length) {
      const block: ArrayBuffer = data.slice(offset, Math.min(offset + limit, length))
      let count: number
      try {
        count = fs.writeSync(out.fd, block)
      } catch (error) {
        throw error as Error
      }
      if (!Number.isInteger(count) || count <= 0 || count > block.byteLength) throw new Error('Incomplete PDF write')
      if (count < block.byteLength) limit = count
      offset += count
    }
  }

  private static readPathPurgeBlock(reader: fs.File, data: ArrayBuffer): number {
    let empty: number = 0
    for (let attempt: number = 0; attempt < 4; attempt++) {
      try {
        const count: number = fs.readSync(reader.fd, data)
        if (count !== 0) return count
        if (++empty === 3) return 0
      } catch (_temporary) {
        // An interruption or a temporary empty block leaves the cursor
        // unchanged. Confirm EOF on the same reader before publishing.
      }
    }
    return empty >= 2 ? 0 : -1
  }

  // Recheck the live extent even at the old EOF. An editor can append
  // during readback. Never spin indefinitely on a disconnected reader.
  private static async readRecoveryBlock(reader: fs.File, data: ArrayBuffer, total: number,
    expected: number): Promise<number> {
    for (let pass: number = 0; pass < 3; pass++) {
      const count: number = StorageService.readPathPurgeBlock(reader, data)
      if (count > 0) return count
      if (count === 0) {
        try {
          if (StorageService.purgeReaderStat(reader).size === total) return 0
        } catch (_unsupported) {
          // Without a live extent, confirm the empty reads in a separate
          // turn on this same cursor. Known unread bytes still veto EOF.
          if (pass > 0 && total >= expected) return 0
        }
      }
      if (pass < 2) await StorageService.yieldToUi()
    }
    return -1
  }

  // Verify the outcome of a no-replace move. A provider can report an
  // error after copying all bytes, leave a short prefix, or do nothing.
  private static movePurgeEdit(path: string, copy: string, size: number, evidence: PurgeMoveEvidence): boolean {
    if (StorageService.attachmentPathExists(path, true)) return false
    try {
      fs.moveFileSync(copy, path, 1)
    } catch (error) {
      if ((error as BusinessError).code === 13900015) return false
    }
    // A failed move can leave only the short destination. Keep its identity
    // until the journal has rebuilt the full copy for a prefix comparison.
    evidence.partial = undefined
    for (let attempt: number = 0; attempt < 3; attempt++) {
      try {
        const direct: fs.Stat = fs.lstatSync(path)
        const target: fs.Stat = attempt === 2 && direct.ino ? direct : fs.statSync(path)
        if (direct.isFile() && target.size < size) {
          evidence.partial = StorageService.purgeFileStamp(target)
        }
        break
      } catch (error) {
        if ((error as BusinessError).code === 13900002) break
      }
    }
    return true
  }

  private static async confirmPurgeEdit(path: string, copy: string, inode: string, size: number,
    digest: string, attempted: boolean, evidence: PurgeMoveEvidence,
    current: () => boolean = (): boolean => true): Promise<boolean> {
    if (!StorageService.attachmentPathExists(path, true)) return false
    try {
      const target: fs.Stat = fs.statSync(path)
      const present: boolean = StorageService.attachmentPathExists(copy, true)
      let matches: boolean = false
      if (fs.lstatSync(path).isFile() && target.size === size) {
        const actual: string = size <= 4 * StorageService.maxPathOnlyCleanupBytes ?
          StorageService.heldFileDigest(path, size) : await StorageService.finalCleanupHash(path)
        if (!actual || !StorageService.sameCleanupFile(path, target)) return false
        matches = actual === digest
      }
      if (!current()) return false
      if (!present) return matches && (size <= 4 * StorageService.maxPathOnlyCleanupBytes ||
        StorageService.livePurgeBytes(path, target, digest))
      const saved: fs.Stat = fs.statSync(copy)
      if (String(saved.ino) !== inode || saved.size !== size || !fs.lstatSync(copy).isFile() ||
        (size <= 4 * StorageService.maxPathOnlyCleanupBytes ? !StorageService.heldBytesMatch(copy, size, digest) :
          await StorageService.finalCleanupHash(copy) !== digest) || !current() || !StorageService.sameCleanupFile(copy, saved) ||
        !StorageService.sameCleanupFile(path, target)) return false
      // A copy-only move leaves two names. The native hash can finish
      // before an equal-size replacement under either name becomes visible.
      if ((matches || size > 4 * StorageService.maxPathOnlyCleanupBytes) &&
        !StorageService.livePurgeBytes(copy, saved, digest)) return false
      if (matches) {
        return (size <= 4 * StorageService.maxPathOnlyCleanupBytes ||
          StorageService.livePurgeBytes(path, target, digest)) &&
          StorageService.sameCleanupFile(copy, saved) && StorageService.unlinkImportFile(copy)
      }
      if ((attempted || evidence.partial) && target.size < size && fs.lstatSync(path).isFile()) {
        const stamp: string = StorageService.purgeFileStamp(target)
        const fragment: string = StorageService.heldFileDigest(path, target.size, 'partial')
        const proof: string = stamp + ':' + fragment
        const candidate: boolean = !!fragment && (evidence.partial === stamp || evidence.partial === proof)
        const prefix: string = candidate ? StorageService.heldFileDigest(copy, target.size, 'prefix') : ''
        if (candidate && !prefix) return false
        if (candidate && prefix === fragment) {
          if (!StorageService.sameCleanupFile(path, target) ||
            !StorageService.heldBytesMatch(path, target.size, fragment)) return false
          // Remember the exact interrupted output if it cannot be moved
          // aside yet. A subsequent retry must still reject replacements.
          evidence.partial = proof
          const suffix: string = '.citeora-recovery.partial'
          const base: string = StorageService.migrationTempBase(path, suffix) + suffix
          let backup: string = base
          for (let i: number = 1; StorageService.attachmentPathExists(backup, true); i++) {
            if (i > 10) return false
            const earlier: fs.Stat = fs.statSync(backup)
            if (!fs.lstatSync(backup).isFile() || earlier.size >= size ||
              !evidence.backup?.startsWith(StorageService.purgeFileStamp(earlier) + ':')) {
              backup = base + '-' + i
              continue
            }
            const previous: string = StorageService.heldFileDigest(backup, earlier.size, 'partial')
            if (!previous || evidence.backup !== StorageService.purgeFileStamp(earlier) + ':' + previous) {
              // Same coarse stamp, different content. Preserve the replacement.
              backup = base + '-' + i
              continue
            }
            if (StorageService.heldFileDigest(copy, earlier.size, 'prefix') !== previous ||
              !current() || !StorageService.livePurgeBytes(backup, earlier, previous) ||
              !StorageService.unlinkImportFile(backup)) return false
            break
          }
          if (!current() || !StorageService.sameCleanupFile(path, target) ||
            !StorageService.heldBytesMatch(path, target.size, fragment)) return false
          try {
            fs.moveFileSync(path, backup, 1)
          } catch (_interrupted) {
            // A provider can report an error after completing the copy.
          }
          // The backup move itself may short-write. Record only bytes of
          // our known prefix, and never remove the longer public fragment
          // on the strength of an incomplete copy.
          const kept: fs.Stat = fs.lstatSync(backup)
          if (kept.isFile()) {
            let observed: fs.Stat
            try {
              observed = fs.statSync(backup)
            } catch (_busy) {
              observed = kept
            }
            if (observed.ino && observed.size <= target.size) {
              const expected: string = observed.size === target.size ? fragment :
                StorageService.heldFileDigest(copy, observed.size, 'prefix')
              if (expected && StorageService.heldFileDigest(backup, observed.size, 'partial') === expected) {
                evidence.backup = StorageService.purgeFileStamp(observed) + ':' + expected
                if (observed.size === target.size && current() &&
                  StorageService.sameCleanupFile(backup, observed) &&
                  StorageService.livePurgeBytes(path, target, fragment)) StorageService.unlinkImportFile(path)
              }
            }
          }
          if (!attempted && current() && !StorageService.attachmentPathExists(path, true) &&
            StorageService.sameCleanupFile(copy, saved) && StorageService.movePurgeEdit(path, copy, size, evidence)) {
            return StorageService.confirmPurgeEdit(path, copy, inode, size, digest, true, evidence, current)
          }
          return false
        }
      }
      if (!current()) return false

      await DBHelper.retainMigrationFallback(copy)
      return true
    } catch (_busy) {
      return false
    }
  }

  // A non-seekable descriptor cannot be replayed after the volume fills.
  // Write the emergency stream to an independent, transactional journal
  // while trying the destination. Either store can fail on its own.
  private static async streamPurgeEdit(reader: fs.File, path: string, prefix: Uint8Array,
    data: ArrayBuffer, count: number, hash: SyncHasher, expectedSize: number = 0,
    isolation: string = '', current: () => boolean = (): boolean => true): Promise<void> {
    const info: PurgeEditReceipt = { path, size: 0, digest: '', stream: true }
    let started: boolean = false
    let receipt: string = ''
    const collect = async (append?: (part: Uint8Array) => Promise<void>): Promise<string> => {
      started = true
      let out: fs.File | undefined = undefined
      let writable: boolean = false
      let journal: boolean = append !== undefined
      try {
        const copy: string = StorageService.uniqueMigrationPath(path, '.citeora-recovery-')
        if (current() && !StorageService.attachmentPathExists(copy, true)) {
          out = fs.openSync(copy, fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.NOFOLLOW)
          info.copy = copy
          const opened: fs.Stat = fs.statSync(copy)
          if (opened.ino && opened.size === 0 && fs.lstatSync(copy).isFile()) {
            info.inode = String(opened.ino)
            writable = true
          }
        }
      } catch (_full) {
        // The private store can remain writable when this volume is full.
      }
      const write = async (part: Uint8Array): Promise<void> => {
        if (writable && out) {
          try {
            StorageService.writePurgeBytes(out, part.buffer as ArrayBuffer, part.length)
          } catch (_full) {
            writable = false
          }
        }
        if (journal && append) {
          try {
            await append(part)
          } catch (_unavailable) {
            journal = false
          }
        }
        if (!writable && !journal) throw new Error('No writable PDF recovery destination')
        info.size += part.length
      }
      try {
        const cap: number = StorageService.cleanupBlockBytes
        for (let i: number = 0; i < prefix.length; i += cap) await write(prefix.slice(i, i + cap))
        let nextYield: number = info.size
        while (count !== 0) {
          if (!Number.isInteger(count) || count < 0 || count > data.byteLength) return ''
          const part: Uint8Array = new Uint8Array(data, 0, count)
          hash.updateSync(part)
          await write(part)
          if (info.size >= nextYield) {
            await StorageService.yieldToUi()
            nextYield = info.size + cap
          }
          count = await StorageService.readRecoveryBlock(reader, data, info.size, expectedSize)
        }
        info.digest = hash.digestHexSync()
        return journal ? JSON.stringify(info) : ''
      } finally {
        try {
          if (out) fs.closeSync(out)
        } catch (_closed) {
          hilog.warn(DOMAIN, TAG, 'Cannot close streamed PDF')
        }
      }
    }
    if (isolation) {
      try {
        await DBHelper.savePurgeStream(isolation, collect)
        receipt = JSON.stringify(info)
      } catch (_unavailable) {
        // A complete file can still be published if SQLite is unavailable.
      }
    }
    if (!started) await collect()
    if (!info.digest || !info.copy || !info.inode) return
    if (await StorageService.completePurgeStream(info, receipt, isolation, current) && receipt && current()) {
      await DBHelper.finishPurgeRecovery(isolation, receipt)
    }
  }

  // Reopen only at the final decision on an emergency recovery. Metadata
  // alone cannot distinguish equal-length edits on coarse clocks.
  private static livePurgeBytes(path: string, before: fs.Stat, digest: string): boolean {
    try {
      return fs.lstatSync(path).isFile() && StorageService.sameCleanupFile(path, before) &&
        StorageService.heldBytesMatch(path, before.size, digest) && StorageService.sameCleanupFile(path, before)
    } catch (_unavailable) {
      return false
    }
  }

  private static async completePurgeStream(info: PurgeEditReceipt, receipt: string, isolation: string,
    current: () => boolean): Promise<boolean> {
    if (!info.copy || !info.inode || !current()) return false
    try {
      const saved: fs.Stat = fs.statSync(info.copy)
      if (String(saved.ino) !== info.inode || saved.size !== info.size || !fs.lstatSync(info.copy).isFile() ||
        await StorageService.finalCleanupHash(info.copy) !== info.digest || !current() ||
        !StorageService.livePurgeBytes(info.copy, saved, info.digest)) return false
      const attempted: boolean = StorageService.movePurgeEdit(info.path, info.copy, info.size, info)
      const done: boolean = await StorageService.confirmPurgeEdit(info.path, info.copy, info.inode,
        info.size, info.digest, attempted, info, current)
      if (!done && receipt && receipt !== JSON.stringify(info)) {
        await DBHelper.savePurgeRecovery(isolation, JSON.stringify(info), new Uint8Array(0), receipt)
      }
      return done && current()
    } catch (_busy) {
      return false
    }
  }

  private static async replayPurgeStream(info: PurgeEditReceipt, receipt: string, isolation: string,
    current: () => boolean): Promise<boolean> {
    let copy: string = info.copy ?? ''
    let reservedEmpty: boolean = false
    try {
      let incomplete: fs.Stat | undefined = undefined
      if (copy && StorageService.attachmentPathExists(copy, true)) {
        const saved: fs.Stat = fs.statSync(copy)
        reservedEmpty = !info.inode && saved.size === 0 && fs.lstatSync(copy).isFile()
        if (String(saved.ino) === info.inode && fs.lstatSync(copy).isFile()) {
          if (saved.size === info.size && await StorageService.finalCleanupHash(copy) === info.digest) {
            if (!current() || !StorageService.sameCleanupFile(copy, saved) ||
              !await StorageService.completePurgeStream(info, receipt, isolation, current) || !current()) return false
            await DBHelper.finishPurgeRecovery(isolation, receipt)
            return true
          }
          if (saved.size < info.size) incomplete = saved
        }
      } else if (StorageService.attachmentPathExists(info.path, true) && fs.lstatSync(info.path).isFile()) {
        const published: fs.Stat = fs.statSync(info.path)
        if (published.size === info.size && await StorageService.finalCleanupHash(info.path) === info.digest) {
          if (!current() || !StorageService.livePurgeBytes(info.path, published, info.digest)) return false
          await DBHelper.finishPurgeRecovery(isolation, receipt)
          return true
        }
      }
      // Validate all stored bytes before touching the last partial file.
      const prefix: SyncHasher = Sha256Compat.createSyncHasher()
      const hash: SyncHasher = Sha256Compat.createSyncHasher()
      let offset: number = 0
      while (offset < info.size) {
        const part: Uint8Array = await DBHelper.purgeStreamBlock(isolation, offset)
        if (!current() || part.length > info.size - offset) return false
        hash.updateSync(part)
        if (incomplete && offset < incomplete.size) {
          prefix.updateSync(part.subarray(0, Math.min(part.length, incomplete.size - offset)))
        }
        offset += part.length
      }
      if (hash.digestHexSync() !== info.digest || !current()) return false
      if (incomplete) {
        const actual: string = StorageService.heldFileDigest(copy, incomplete.size)
        if (!actual || !StorageService.sameCleanupFile(copy, incomplete)) return false
        if (actual === prefix.digestHexSync() && !StorageService.unlinkImportFile(copy)) return false
      }
    } catch (_offline) {
      return false
    }
    // Commit the reserved name before creating anything. A failed database
    // update or an unavailable stat must not leak empty files on each retry.
    const reuse: boolean = !!copy && !info.inode && reservedEmpty
    if (!reuse) {
      copy = StorageService.uniqueMigrationPath(info.path, '.citeora-recovery-')
      info.copy = copy
      info.inode = undefined
      const reserved: string = JSON.stringify(info)
      try {
        await DBHelper.savePurgeRecovery(isolation, reserved, new Uint8Array(0), receipt)
      } catch (_busy) {
        return false
      }
      receipt = reserved
    }
    let out: fs.File | undefined = undefined
    try {
      const exists: boolean = StorageService.attachmentPathExists(copy, true)
      if (!current() || (exists && (!reuse || !fs.lstatSync(copy).isFile() || fs.statSync(copy).size !== 0))) return false
      const flags: number = fs.OpenMode.WRITE_ONLY | fs.OpenMode.NOFOLLOW
      out = fs.openSync(copy, exists ? flags : (flags | fs.OpenMode.CREATE))

      const opened: fs.Stat = fs.statSync(copy)
      if (!opened.ino || opened.size !== 0 || !fs.lstatSync(copy).isFile()) return false
      info.copy = copy
      info.inode = String(opened.ino)
      const next: string = JSON.stringify(info)
      await DBHelper.savePurgeRecovery(isolation, next, new Uint8Array(0), receipt)
      receipt = next
      if (!current() || !StorageService.sameCleanupFile(copy, opened)) return false
      let offset: number = 0
      while (offset < info.size) {
        const part: Uint8Array = await DBHelper.purgeStreamBlock(isolation, offset)
        if (!current() || part.length > info.size - offset) return false
        StorageService.writePurgeBytes(out, part.buffer.slice(part.byteOffset, part.byteOffset + part.length), part.length)
        offset += part.length
      }
    } catch (_full) {
      return false
    } finally {
      try {
        if (out) fs.closeSync(out)
      } catch (_closed) {
        hilog.warn(DOMAIN, TAG, 'Cannot close replayed PDF')
      }
    }
    if (!current() || !await StorageService.completePurgeStream(info, receipt, isolation, current) || !current()) return false
    await DBHelper.finishPurgeRecovery(isolation, receipt)
    return true
  }

  // Keep the exact recovery name across failed verification attempts.
  // A provider may not allow a reader until the writer has closed.
  private static writePurgeEdit(copy: string, edit: PendingPurgeEdit): boolean {
    let out: fs.File | undefined = undefined
    try {
      if (!edit.copy && StorageService.attachmentPathExists(copy, true)) return false
      const create: number = edit.copy && StorageService.attachmentPathExists(copy, true) ? 0 : fs.OpenMode.CREATE
      out = fs.openSync(copy, create | fs.OpenMode.WRITE_ONLY | fs.OpenMode.NOFOLLOW)
      // A failure to stat even the new handle must not create another
      // empty sibling on every retry. Never truncate an occupied name.
      edit.copy = copy
      edit.inode = undefined
      let opened: fs.Stat
      try {
        opened = StorageService.purgeReaderStat(out)
      } catch (_pathOnly) {
        // Some providers expose no descriptor metadata, even for writes.
        // Only write an empty regular sibling and verify it again on close.
        if (!fs.lstatSync(copy).isFile()) return false
        opened = fs.statSync(copy)
      }
      if (opened.size > 0) edit.copy = undefined
      if (!opened.ino || opened.size !== 0 || !StorageService.sameCleanupFile(copy, opened)) return false
      edit.inode = String(opened.ino)
      StorageService.writePurgeBytes(out, edit.bytes.buffer as ArrayBuffer, edit.bytes.length)
    } catch (_full) {
      // The provider can fail after accepting some or all of the write.
    } finally {
      try {
        if (out) fs.closeSync(out)
      } catch (_closed) {
        hilog.warn(DOMAIN, TAG, 'Could not close recovered PDF')
      }
    }
    return edit.copy === copy && edit.inode !== undefined
  }

  private static verifyPurgeEdit(copy: string, edit: PendingPurgeEdit): boolean {
    try {
      const saved: fs.Stat = fs.statSync(copy)
      if (!saved.ino || !fs.lstatSync(copy).isFile()) return false
      if (String(saved.ino) !== edit.inode || saved.size > edit.bytes.length) {
        edit.copy = undefined
        return false
      }
      let expected: string = edit.digest
      if (saved.size < edit.bytes.length) {
        const prefix: SyncHasher = Sha256Compat.createSyncHasher()
        prefix.updateSync(edit.bytes.subarray(0, saved.size))
        expected = prefix.digestHexSync()
      }
      const actual: string = StorageService.heldFileDigest(copy, saved.size)
      if (!actual || !StorageService.sameCleanupFile(copy, saved)) return false
      // A confirmed replacement belongs to someone else. Keep it and
      // retry under a fresh name. A failed read alone never proves this.
      if (actual !== expected) edit.copy = undefined
      else if (saved.size === edit.bytes.length) return true
      else if (StorageService.unlinkImportFile(copy)) edit.copy = undefined
    } catch (_locked) {
      // Verify this copy again on the next attempt. Never generate a new
      // sibling simply because readback is temporarily unavailable.
    }
    return false
  }

  private static async retainPurgeEdit(edit: PendingPurgeEdit): Promise<void> {
    if (!edit.isolation) return
    const info: PurgeEditReceipt = {
      path: edit.path, digest: edit.digest, size: edit.bytes.length, copy: edit.copy, inode: edit.inode,
      partial: edit.partial, backup: edit.backup
    }
    const receipt: string = JSON.stringify(info)
    if (receipt === edit.receipt) return
    try {
      await DBHelper.savePurgeRecovery(edit.isolation, receipt, edit.bytes, edit.receipt)
      edit.receipt = receipt
    } catch (_full) {
      // Keep the in-memory retry alive if the private store is offline too.
      hilog.warn(DOMAIN, TAG, 'Could not persist pending PDF edit')
    }
  }

  private static async resumePurgeEdit(path: string, isolation: string, current: () => boolean): Promise<boolean> {
    const receipt: string = await DBHelper.archiveHint('pdfEdit:' + isolation)
    if (!receipt) return true
    if (!current() || StorageService.pendingPurgeEdit) return false
    const info: PurgeEditReceipt = JSON.parse(receipt) as PurgeEditReceipt
    if (info.path !== path || !Number.isInteger(info.size) || info.size <= 0 ||
      (!info.stream && info.size > 4 * StorageService.maxPathOnlyCleanupBytes) ||
      !/^[a-f0-9]{64}$/.test(info.digest)) return false
    if (info.copy) {
      const base: string = StorageService.migrationTempBase(path, '.citeora-recovery-')
      if (!info.copy.startsWith(base) || !/^\.citeora-recovery-\d+-\d{1,2}$/.test(info.copy.slice(base.length))) return false
    }
    if (info.stream) return StorageService.replayPurgeStream(info, receipt, isolation, current)
    const bytes: Uint8Array = await DBHelper.readPurgeRecovery(isolation, info.size)
    const hash: SyncHasher = Sha256Compat.createSyncHasher()
    hash.updateSync(bytes)
    if (hash.digestHexSync() !== info.digest || !current() || StorageService.pendingPurgeEdit) return false
    StorageService.pendingPurgeEdit = {
      path, bytes, digest: info.digest, isolation, receipt, copy: info.copy, inode: info.inode,
      partial: info.partial, backup: info.backup
    }
    return await StorageService.flushPurgeEdit()
  }

  private static async flushPurgeEdit(): Promise<boolean> {
    const edit: PendingPurgeEdit | undefined = StorageService.pendingPurgeEdit
    if (!edit) return true
    if (edit.busy) return false
    edit.busy = true
    try {
      // A process may exit after publication but before retiring the receipt.
      if (edit.isolation && edit.receipt && (!edit.copy || !StorageService.attachmentPathExists(edit.copy, true)) &&
        StorageService.attachmentPathExists(edit.path, true) && fs.lstatSync(edit.path).isFile() &&
        fs.statSync(edit.path).size === edit.bytes.length &&
        StorageService.heldBytesMatch(edit.path, edit.bytes.length, edit.digest)) {
        await DBHelper.finishPurgeRecovery(edit.isolation, edit.receipt)
        StorageService.pendingPurgeEdit = undefined
        return true
      }
      const copy: string = edit.copy ?? StorageService.uniqueMigrationPath(edit.path, '.citeora-recovery-')
      if (edit.partial && edit.copy && !StorageService.attachmentPathExists(copy, true)) edit.inode = undefined
      if ((!edit.copy || !edit.inode) && !StorageService.writePurgeEdit(copy, edit)) return false
      let attempted: boolean = false
      if (StorageService.attachmentPathExists(copy, true)) {
        if (!StorageService.verifyPurgeEdit(copy, edit)) return false
        attempted = StorageService.movePurgeEdit(edit.path, copy, edit.bytes.length, edit)
      }
      if (StorageService.attachmentPathExists(copy, true)) {
        if (!edit.inode || !await StorageService.confirmPurgeEdit(edit.path, copy, edit.inode,
          edit.bytes.length, edit.digest, attempted, edit)) return false
      } else if (!StorageService.attachmentPathExists(edit.path, true) ||
        !StorageService.heldBytesMatch(edit.path, edit.bytes.length, edit.digest)) {
        edit.copy = undefined
        return false
      }
      if (edit.isolation && edit.receipt) await DBHelper.finishPurgeRecovery(edit.isolation, edit.receipt)
      StorageService.pendingPurgeEdit = undefined
      return true
    } catch (_full) {
      return false
    } finally {
      if (StorageService.pendingPurgeEdit === edit && edit.isolation) {
        await StorageService.retainPurgeEdit(edit)
      }
      edit.busy = false
      if (StorageService.pendingPurgeEdit === edit && edit.retry === undefined) {
        // An external editor can hold the last descriptor for a while.
        edit.retry = setTimeout((): void => {
          edit.retry = undefined
          if (StorageService.pendingPurgeEdit === edit) StorageService.flushPurgeEdit()
        }, 3000)
      }
    }
  }

  // Retry only an unavailable read, never a mismatching digest.
  private static readDetachedDigest(reader: fs.File, size: number, bytes?: Uint8Array): string {
    return StorageService.boundedPurgeDigest(reader, size, 0, bytes) ||
      StorageService.boundedPurgeDigest(reader, size, 0, bytes)
  }

  // Some providers momentarily return EIO while a name is being detached.
  // Never reopen the public path to obtain the state of the original inode.
  private static purgeReaderStat(reader: fs.File): fs.Stat {
    try {
      return fs.statSync(reader.fd)
    } catch (_interrupted) {
      try {
        return fs.statSync(reader.fd)
      } catch (error) {
        throw error as Error
      }
    }
  }

  private static purgeNameExists(path: string): boolean {
    try {
      return StorageService.attachmentPathExists(path, true)
    } catch (_interrupted) {
      return StorageService.attachmentPathExists(path, true)
    }
  }

  // A non-seekable descriptor has one pass. Leave it untouched until
  // unlink and use a different reader to verify the isolated name.
  private static capturePurgeSource(detached: string, reader: fs.File, bytes: Uint8Array,
    sequential: boolean): string {
    if (!sequential) return StorageService.boundedPurgeDigest(reader, bytes.length, 0, bytes)
    let source: fs.File | undefined = undefined
    try {
      source = fs.openSync(detached, fs.OpenMode.READ_ONLY)
      return StorageService.boundedPurgeDigest(source, bytes.length, 0, bytes, true)
    } catch (_locked) {
      return ''
    } finally {
      try {
        if (source) fs.closeSync(source)
      } catch (error) {
        throw error as Error
      }
    }
  }

  // A sequential descriptor cannot rewind. Even a provider that supported
  // fstat before unlink can lose it afterwards. Read through EOF with the
  // same cursor, retrying an interrupted block before advancing.
  private static async retireSequentialPurgeReader(path: string, detached: string, isolation: string,
    reader: fs.File, size: number, digest: string, current: () => boolean,
    original?: Uint8Array): Promise<boolean | undefined> {
    const data: ArrayBuffer = new ArrayBuffer(StorageService.cleanupBlockBytes)
    const hash: SyncHasher = Sha256Compat.createSyncHasher()
    let bytes: Uint8Array = new Uint8Array(size)
    try {
      fs.unlinkSync(detached)
    } catch (_busy) {
      // An I/O error may follow a successful unlink. Inspect the open
      // reader before asking the provider about the name again.
    }
    let after: fs.Stat | undefined = undefined
    if (original) {
      try {
        after = StorageService.purgeReaderStat(reader)
      } catch (_unsupported) {
        // The cursor may outlive descriptor metadata. EOF still proves its extent.
      }
    }
    const limit: number = 4 * StorageService.maxPathOnlyCleanupBytes
    let total: number = 0
    let nextYield: number = StorageService.maxPathOnlyCleanupBytes
    let complete: boolean = false
    while (true) {
      const count: number = await StorageService.readRecoveryBlock(reader, data, total, after?.size ?? 0)
      if (count === 0) {
        complete = true
        break
      }
      if (!Number.isInteger(count) || count < 0 || count > data.byteLength) break
      if (total + count > limit) {
        await StorageService.streamPurgeEdit(reader, path, bytes.subarray(0, total), data, count, hash,
          after?.size ?? 0, isolation, current)
        return false
      }
      if (total + count > bytes.length) {
        const grown: Uint8Array = new Uint8Array(Math.min(limit, Math.max(total + count, bytes.length * 2)))
        grown.set(bytes)
        bytes = grown
      }
      const block: Uint8Array = new Uint8Array(data, 0, count)
      bytes.set(block, total)
      hash.updateSync(block)
      total += count
      if (total >= nextYield) {
        await StorageService.yieldToUi()
        nextYield += StorageService.cleanupBlockBytes
      }
    }
    let vacant: boolean = false
    try {
      // A path-backed reader could be showing a replacement at this name.
      if (StorageService.purgeNameExists(detached)) return undefined
      vacant = current() && !StorageService.purgeNameExists(path)
    } catch (_uncertain) {
      // Keep a complete edit even if the provider goes offline.
    }
    if (!complete || total === 0) {
      // A purely path-backed reader may disappear with its name. If an
      // independent snapshot was retained, prefer it to a partial stream.
      if (!original) return total === 0 && vacant
      if (!StorageService.pendingPurgeEdit) {
        StorageService.pendingPurgeEdit = { path, bytes: original, digest, isolation }
      }
      return false
    }
    const latest: string = hash.digestHexSync()
    if (total === size && latest === digest) {
      if (!original) return vacant
      if (vacant && (!after || (after.size === total && StorageService.sameCleanupFile(reader.fd, after, true)))) {
        return true
      }
    }
    if (!StorageService.pendingPurgeEdit) {
      StorageService.pendingPurgeEdit = { path, bytes: bytes.slice(0, total), digest: latest, isolation }
    }
    return false
  }

  // A bounded PDF can be checked in memory when the volume has no room
  // for a second copy. Keep its original descriptor open through unlink.
  private static async retireBoundedReader(path: string, directory: string, reader: fs.File, before: fs.Stat,
    digest: string, current: () => boolean, resuming: boolean = false, direct: boolean = false,
    sequential: boolean = false, replaceReader?: (next: fs.File | undefined) => void): Promise<boolean> {
    const detached: string = direct ? directory : directory + '/detached.pdf'
    try {
      if (StorageService.pendingPurgeEdit || !current() ||
        (!sequential && StorageService.boundedPurgeDigest(reader, before.size) !== digest)) return false
      const bytes: Uint8Array = new Uint8Array(before.size)
      if (!resuming) StorageService.isolatePurgeFile(path, detached, before, current)
      const held: fs.Stat = StorageService.purgeReaderStat(reader)
      if (!fs.lstatSync(detached).isFile() || held.ino !== before.ino || held.size !== before.size ||
        StorageService.attachmentPathExists(path, true) || !current()) return false
      if (sequential && replaceReader && StorageService.requiresSinglePurgeReader(detached)) {
        // One non-seekable reader per inode. Verify the isolated bytes first,
        // then hand off ownership to a fresh reader of the very same inode.
        // Its untouched cursor is needed to recover a save through unlink.
        if (StorageService.boundedPurgeDigest(reader, before.size, 0, bytes, true) !== digest ||
          !StorageService.sameCleanupFile(reader.fd, held) || !StorageService.sameCleanupFile(detached, held)) {
          return false
        }
        replaceReader(undefined)
        fs.closeSync(reader)
        reader = fs.openSync(detached, fs.OpenMode.READ_ONLY)
        replaceReader(reader)
        if (typeof reader.tryLock === 'function') reader.tryLock(false)
        if (!StorageService.sameCleanupFile(reader.fd, held)) return false
      } else if (StorageService.capturePurgeSource(detached, reader, bytes, sequential) !== digest) {
        return false
      }
      if (!current() || StorageService.attachmentPathExists(path, true) ||
        !StorageService.sameCleanupFile(detached, held)) return false
      if (sequential) {
        return await StorageService.retireSequentialPurgeReader(path, detached, directory, reader,
          before.size, digest, current, bytes) === true
      }
      try {
        fs.unlinkSync(detached)
      } catch (_busy) {
        // A provider may report failure after actually removing the entry.
        if (StorageService.purgeNameExists(detached)) return false
      }
      let vacant: boolean = false
      let after: fs.Stat | undefined = undefined
      try {
        if (StorageService.purgeNameExists(detached)) return false
        vacant = current() && !StorageService.purgeNameExists(path)
        after = StorageService.purgeReaderStat(reader)
      } catch (_uncertain) {
        // Even a failed lookup must not bypass recovery of an open edit.
      }
      const length: number = after?.size ?? before.size
      // An incremental save can grow past the synchronous comparison limit.
      if (length > 0 && length <= 4 * StorageService.maxPathOnlyCleanupBytes) {
        const snapshot: Uint8Array = new Uint8Array(length)
        const latest: string = length > StorageService.maxPathOnlyCleanupBytes ?
          await StorageService.detachedPurgeDigest(reader, length, snapshot) :
          StorageService.readDetachedDigest(reader, length, snapshot)
        if (latest && !StorageService.pendingPurgeEdit) {
          if (vacant && after && length === before.size && latest === digest &&
            StorageService.sameCleanupFile(reader.fd, after, true)) return true
          StorageService.pendingPurgeEdit = { path, bytes: snapshot, digest: latest, isolation: directory }
          return false
        }
      }
      // Stream larger edits to a unique sibling when even a work directory
      // could not be created. Never publish a partial recovery.
      const recovered: string = await StorageService.restoreHeldDuplicate(reader, path, direct ? '' : directory, true)
      if (recovered) {
        try {
          fs.moveFileSync(recovered, path, 1)
        } catch (_occupied) {
          await DBHelper.retainMigrationFallback(recovered)
        }
      } else if (!StorageService.pendingPurgeEdit) {
        StorageService.pendingPurgeEdit = { path, bytes, digest, isolation: directory }
      }
      return false
    } catch (_offline) {
      return false
    }
  }

  // A purge has no surviving peer. Keep a verified reserve on disk through
  // descriptor readback so a disappearing provider cannot erase the only PDF.
  private static async purgeHeldCopy(path: string, reader: fs.File, digest: string,
    current?: () => boolean, planned?: string, resuming?: fs.Stat): Promise<boolean> {
    const parent: string = path.slice(0, path.lastIndexOf('/'))
    let directory: string = ''
    let watcher: fs.Watcher | undefined = undefined
    let edited: boolean = false
    try {
      const before: fs.Stat = fs.statSync(reader.fd)
      const source: string = resuming ? planned + '/detached.pdf' : path
      if (!before.ino || !StorageService.sameCleanupFile(source, before) || !fs.lstatSync(source).isFile() ||
        (resuming && (!planned || !StorageService.sameCleanupFile(source, resuming)))) return false
      if (planned) {
        if (!resuming) {
          try {
            fs.mkdirSync(planned)
          } catch (_full) {
            if (before.size > StorageService.maxPathOnlyCleanupBytes ||
              StorageService.attachmentPathExists(planned, true)) return false
            return await StorageService.retireBoundedReader(path, planned, reader, before, digest,
              (): boolean => !current || current(), false, true)
          }
        }
        directory = planned
      } else {
        directory = fs.mkdtempSync(parent + '/.citeora-restore-')
      }
      if (!directory) return false
      const reserve: string = directory + '/reserve.pdf'
      let prepared: boolean = false
      let snapshot: fs.Stat
      try {
        try {
          // A write to an already-read block need not change timestamps.
          const monitor: fs.Watcher = fs.createWatcher(source, 0x002 | 0x008, (): void => { edited = true })
          monitor.start()
          watcher = monitor
        } catch (_unsupported) {
          // Keep the locked descriptor and compare its independent reserve.
        }
        if (!resuming) {
          try {
            await fs.copyFile(reader.fd, reserve)
          } catch (error) {
            // Providers disagree on the error code for path-only copies.
            // Never overwrite a partially written reserve.
            if (!planned || !StorageService.sameCleanupFile(path, before)) throw error as Error
            try {
              if (StorageService.attachmentPathExists(reserve, true)) throw error as Error
              await fs.copyFile(path, reserve)
            } catch (_unavailable) {
              // Check the actual reserve below, even when the copy failed.
            }
          }
          if (planned && (!StorageService.attachmentPathExists(reserve, true) ||
            fs.statSync(reserve).size < before.size)) {
            if (before.size > StorageService.maxPathOnlyCleanupBytes || edited ||
              !StorageService.sameCleanupFile(path, before) || (current && !current())) return false
            if (StorageService.attachmentPathExists(reserve, true)) {
              const prefix: fs.Stat = fs.statSync(reserve)
              if (!fs.lstatSync(reserve).isFile() || prefix.size > before.size ||
                (prefix.size > 0 && !await StorageService.readCleanupBytes(path, reserve, prefix.size)) ||
                !StorageService.sameCleanupFile(reserve, prefix) || !StorageService.sameCleanupFile(path, before) ||
                !StorageService.unlinkImportFile(reserve)) return false
            }
            return await StorageService.retireBoundedReader(path, directory, reader, before, digest,
              (): boolean => !edited && (!current || current()))
          }
        }
        snapshot = fs.statSync(reserve)
        if (!fs.lstatSync(reserve).isFile() || snapshot.size !== before.size ||
          await StorageService.finalCleanupHash(reserve) !== digest ||
          !StorageService.sameCleanupFile(reserve, snapshot) || !StorageService.sameCleanupFile(source, before) ||
          (current && !current())) return false
        if (edited) return false
        prepared = true
      } finally {
        // A full disk can leave a partial reserve. Remove it only when the
        // unchanged original still contains all of those bytes.
        if (!resuming && !prepared && StorageService.attachmentPathExists(reserve, true)) {
          const partial: fs.Stat = fs.statSync(reserve)
          if (partial.size <= before.size && (partial.size === 0 ||
            await StorageService.readCleanupBytes(path, reserve, partial.size)) &&
            StorageService.sameCleanupFile(path, before) && StorageService.sameCleanupFile(reserve, partial)) {
            StorageService.removeFileIfExists(reserve)
          }
        }
      }
      // Move without replacement to a new private name. A concurrent rename
      // of the public path must never make us unlink the replacement.
      const isolated: string = directory + '/detached.pdf'
      let moved: boolean = false
      try {
        if (!resuming) StorageService.isolatePurgeFile(path, isolated, before, current)
        moved = true
        const held: fs.Stat = fs.statSync(reader.fd)
        if (!fs.lstatSync(isolated).isFile() || !StorageService.sameCleanupFile(isolated, held) ||
          held.ino !== before.ino || held.size !== before.size || held.mtime !== before.mtime ||
          held.mtimeNs !== before.mtimeNs || edited || (current && !current()) ||
          StorageService.attachmentPathExists(path, true) ||
          (before.size <= StorageService.maxPathOnlyCleanupBytes &&
            StorageService.boundedPurgeDigest(reader, before.size) !== digest) ||
          !StorageService.sameCleanupFile(isolated, held)) throw new Error('PDF changed before purge')
        fs.unlinkSync(isolated)
        if (StorageService.attachmentPathExists(isolated, true)) throw new Error('Purge did not remove the PDF')
      } catch (_busy) {
        // With a durable plan an unchanged detached file can be retired on
        // restart. A second rename would invalidate its recorded ctime.
        if (planned && !edited && StorageService.attachmentPathExists(isolated, true) &&
          StorageService.sameCleanupFile(isolated, fs.statSync(reader.fd)) &&
          await StorageService.finalCleanupHash(isolated) === digest) return false
        if (StorageService.attachmentPathExists(isolated, true)) {
          try {
            fs.moveFileSync(isolated, path, 1)
          } catch (_occupied) {
            await DBHelper.retainMigrationFallback(isolated)
          }
          moved = false
        }
        if (!moved) {
          if (StorageService.attachmentPathExists(path, true) &&
            await StorageService.finalCleanupHash(path) === digest && StorageService.sameCleanupFile(reserve, snapshot)) {
            StorageService.removeFileIfExists(reserve)
          } else {
            const recovered: string = StorageService.uniqueMigrationPath(path, '.citeora-recovery-')
            fs.moveFileSync(reserve, recovered, 1)
            await DBHelper.retainMigrationFallback(recovered)
          }
          return false
        }
      }
      let lateEdit: PendingPurgeEdit | undefined = undefined
      try {
        // Unlink can advance ctime. Capture the detached inode afterwards
        // so another write during readback is visible even without a watch.
        const detached: fs.Stat = StorageService.purgeReaderStat(reader)
        if (!edited && await StorageService.detachedPurgeDigest(reader, before.size) === digest &&
          await StorageService.sameHeldCopy(reader, reserve, before.size, false, true)) {
          if (watcher) await StorageService.yieldToUi()
          // The reserve read itself yields after reading the editor's fd.
          // Check the fd last, including equal-size, equal-time writes.
          const bounded: boolean = before.size <= StorageService.maxPathOnlyCleanupBytes
          if (!edited && (!current || current()) && StorageService.sameCleanupFile(reserve, snapshot, true) &&
            (bounded ? StorageService.readDetachedDigest(reader, before.size) :
              await StorageService.detachedPurgeDigest(reader, before.size)) === digest &&
            !edited && (bounded || (StorageService.sameCleanupFile(reserve, snapshot, true) && (!current || current()))) &&
            StorageService.sameCleanupFile(reader.fd, detached, true)) {
            const bytes: Uint8Array | undefined = bounded ? new Uint8Array(before.size) : undefined
            const removed: boolean = StorageService.removeFileIfExists(reserve)
            const vacated: boolean = !StorageService.purgeNameExists(path)
            // Removing the reserve can itself give an editor time to save.
            // Capture that write before the last descriptor is released.
            const latest: string = bytes ? StorageService.readDetachedDigest(reader, before.size, bytes) :
              await StorageService.detachedPurgeDigest(reader, before.size)
            if (!edited && latest === digest && StorageService.sameCleanupFile(reader.fd, detached, true)) {
              return removed && vacated && (bounded || ((!current || current()) &&
                !StorageService.purgeNameExists(path)))
            }
            if (bytes && removed && latest && latest !== digest && !StorageService.pendingPurgeEdit &&
              StorageService.purgeReaderStat(reader).size === before.size) {
              lateEdit = { path, bytes, digest: latest, isolation: planned }
            }
          }
        }
      } catch (_offline) {
        // A failed post-unlink read also needs descriptor recovery.
      }
      // Prefer any final edit to the detached file. When the descriptor
      // itself has gone offline the reserve is still the verified original.
      let restored: string = ''
      try {
        // Copy and stream recovery support seek-only providers too.
        // A separate positional probe would reject an otherwise readable edit.
        if (StorageService.purgeReaderStat(reader).size > 0) {
          restored = await StorageService.restoreHeldDuplicate(reader, path, directory, true)
          if (!restored) {
            const repaired: boolean = await StorageService.patchPurgeReserve(reader, reserve, snapshot)
            for (const name of ['/copy.pdf', '/stream.pdf']) {
              const partial: string = directory + name
              if (!StorageService.attachmentPathExists(partial, true)) continue
              const prefix: fs.Stat = fs.statSync(partial)
              if (prefix.size === 0 || (repaired && prefix.size <= before.size &&
                await StorageService.readCleanupBytes(reserve, partial, prefix.size) &&
                StorageService.sameCleanupFile(partial, prefix))) {
                StorageService.removeFileIfExists(partial)
              }
            }
          }
        }
      } catch (_offline) {
        // Keep the reserve available below.
      }
      if (restored && !await StorageService.verifiedPurgeRecovery(reader, restored, digest)) {
        hilog.warn(DOMAIN, TAG, 'Isolated an unverified PDF edit after purge failure')
        await DBHelper.retainMigrationFallback(restored)
        restored = ''
      }
      if (!restored && lateEdit && !StorageService.pendingPurgeEdit) {
        StorageService.pendingPurgeEdit = lateEdit
        return false
      }
      if (!restored && !await StorageService.verifiedPurgeRecovery(reader, reserve, digest)) {
        hilog.warn(DOMAIN, TAG, 'PDF recovery interrupted. Kept the unverified reserve for manual recovery')
        let isolatedReserve: string = reserve
        try {
          const recovery: string = StorageService.uniqueMigrationPath(path, '.citeora-recovery-')
          fs.moveFileSync(reserve, recovery, 1)
          isolatedReserve = recovery
        } catch (_busy) {
          // Keep the private work directory registered if the rename failed.
        }
        await DBHelper.retainMigrationFallback(isolatedReserve)
        return false
      }
      try {
        fs.moveFileSync(restored || reserve, path, 1)
      } catch (_occupied) {
        await DBHelper.retainMigrationFallback(restored || reserve)
      }
      if (restored && StorageService.sameCleanupFile(reserve, snapshot)) StorageService.removeFileIfExists(reserve)
      return false
    } catch (_unavailable) {
      return false
    } finally {
      if (watcher) {
        try {
          watcher.stop()
        } catch (_closed) {
          // The provider may already have stopped watching the removed name.
        }
      }
      if (directory) {
        StorageService.removeDirectoryIfEmpty(directory)
        if (StorageService.pendingPurgeEdit?.path !== path) StorageService.removeDirectoryIfEmpty(parent)
      }
    }
  }

  private static closePurgeReaders(locks: Map<string, fs.File>): boolean {
    let closed: boolean = true
    for (const file of locks.values()) {
      try {
        fs.closeSync(file)
      } catch (_busy) {
        closed = false
        hilog.warn(DOMAIN, TAG, 'Failed to close a purge reader')
      }
    }
    locks.clear()
    return closed
  }

  private static ownsPurgeCategory(uri: string, relative: string, row: Attachment): boolean {
    if (!uri || PreferencesUtil.getExternalViewRoot() !== uri ||
      !StorageService.isSafeManagedRelativePath(relative)) return false
    const root: string = StorageService.uriToPath(uri)
    const dir: string = root + '/' + relative
    try {
      return !fs.lstatSync(dir).isSymbolicLink() && !fs.lstatSync(dir + '/' + METADATA_FILE).isSymbolicLink() &&
        StorageService.matchesManagedAttachment(root, relative, row, true, true)
    } catch (_offline) {
      // Do not treat unreadable ownership as an unrelated category.
      throw new Error('Cannot verify the category copy before deletion')
    }
  }

  // Confirm repeatable contention on a second open of an already locked
  // document. An unrelated I/O or permission error must still stop deletion.
  private static requiresSinglePurgeReader(path: string): boolean {
    for (let attempt: number = 0; attempt < 2; attempt++) {
      let second: fs.File
      try {
        second = fs.openSync(path, fs.OpenMode.READ_ONLY)
      } catch (error) {
        const code: number = (error as BusinessError).code
        if (code !== 13900014 && code !== 13900023 &&
          !/\b(?:EBUSY|busy)\b/i.test((error as Error).message)) throw error as Error
        continue
      }
      try {
        fs.closeSync(second)
      } catch (error) {
        throw error as Error
      }
      return false
    }
    return true
  }

  // A provider can allow just one reader and no pread or fstat. For
  // bounded documents only, verify each complete stream under its own
  // lock twice. The final isolation will need a fresh, unconsumed reader.
  private static async verifySinglePurgeReaders(files: Map<string, fs.Stat>, locks: Map<string, fs.File>,
    size: number, digest: string): Promise<boolean> {
    for (let pass: number = 0; pass < 2; pass++) {
      for (const path of files.keys()) {
        const before: fs.Stat | undefined = files.get(path)
        if (!before || !before.ino || before.size !== size ||
          !StorageService.sameCleanupFile(path, before)) return false
        let reader: fs.File | undefined = locks.get(path)
        if (!reader && pass === 1 && size <= StorageService.maxPathOnlyCleanupBytes) {
          try {
            reader = fs.openSync(path, fs.OpenMode.READ_ONLY)
            locks.set(path, reader)
            reader.tryLock(false)
          } catch (_busy) {
            return false
          }
        }
        if (!reader) return false
        let hasStat: boolean = true
        try {
          StorageService.purgeReaderStat(reader)
        } catch (_unsupported) {
          hasStat = false
        }
        if (hasStat && !StorageService.sameCleanupFile(reader.fd, before)) return false
        const sequential: boolean = !hasStat || !StorageService.canReadPurgePosition(reader)
        if (sequential && size > StorageService.maxPathOnlyCleanupBytes) return false
        const actual: string = size <= StorageService.maxPathOnlyCleanupBytes ?
          StorageService.boundedPurgeDigest(reader, size, 0, undefined, sequential) :
          await StorageService.detachedPurgeDigest(reader, size)
        if (actual !== digest || (hasStat && !StorageService.sameCleanupFile(reader.fd, before)) ||
          !StorageService.sameCleanupFile(path, before)) return false
        if (sequential) {
          locks.delete(path)
          try {
            fs.closeSync(reader)
          } catch (_busy) {
            return false
          }
        }
      }
    }
    return true
  }

  // The permanent-delete transaction must not authorize a competing
  // staging file or a later write to a formerly identical trash copy.
  private static async verifiedPurgeCopies(row: Attachment, uri: string, expected: string,
    context: common.UIAbilityContext, reservations?: Set<string>, locks?: Map<string, fs.File>,
    verified?: Map<string, fs.Stat>, pending?: Map<string, string>, retry: boolean = true,
    selectedDigest: string = ''): Promise<string> {
    try {
      const external: boolean = !!uri
      if (external !== StorageService.isExternalStorage() || (external && (!StorageService.externalPermissionHealthy ||
        StorageService.externalWrapperCollidesWithManagedItem(uri, TRASH_DIR, row)))) return ''
      const root: string = external ? StorageService.uriToPath(uri) : context.filesDir
      const trash: string = root + '/' + (external ? TRASH_DIR : STORAGE_DIR) + '/' + row.id + '/' + row.fileName
      const found: Map<string, fs.Stat> = new Map<string, fs.Stat>()
      const protectedPaths: Set<string> = reservations ??
        await DBHelper.migrationReservedPaths(row.id, row.itemId, false, '', true)
      const absent: string[] = []
      const wrappers: string[] = external ? [TRASH_DIR, INCOMING_DIR, STORAGE_DIR] : []
      for (const wrapper of wrappers) {
        if (StorageService.externalWrapperCollidesWithManagedItem(uri, wrapper, row)) continue
        const directory: string = root + '/' + wrapper + '/' + row.id
        if (!StorageService.wrapperAvailable(directory, true)) return ''
        const protectedNames: Set<string> = StorageService.reservedMigrationNames(protectedPaths, directory)
        for (const name of [row.fileName, 'original.pdf']) {
          const path: string = directory + '/' + name
          if (path !== trash && protectedNames.has(name.toLowerCase())) continue
          if (found.has(path)) continue
          if (!StorageService.attachmentPathExists(path, true)) {
            absent.push(path)
            continue
          }
          if (!fs.lstatSync(path).isFile()) return ''
          found.set(path, fs.statSync(path))
        }
      }
      // Publication can be interrupted while an active category still has
      // a copy. Its marker proves the name, not the contents. Include it
      // in the same two snapshots as the trash and staging files.
      if (external && PreferencesUtil.getExternalViewRoot() === uri) {
        const categories: string[] = StorageService.getManagedItemDirectories(uri, row.itemId, true)
        for (const relative of categories) {
          if (!StorageService.isSafeManagedRelativePath(relative)) continue
          const dir: string = root + '/' + relative
          const path: string = dir + '/' + row.fileName
          if (found.has(path) || (expected && pending?.get('category:' + path) !== relative)) continue
          if (StorageService.reservedMigrationNames(protectedPaths, dir).has(row.fileName.toLowerCase())) continue
          if (!StorageService.attachmentPathExists(path, true) ||
            !StorageService.attachmentPathExists(dir + '/' + METADATA_FILE, true) ||
            !StorageService.ownsPurgeCategory(uri, relative, row)) continue
          if (!fs.lstatSync(path).isFile()) return ''
          const stamp: fs.Stat = fs.statSync(path)
          if (expected && pending?.get('file:' + path) !== StorageService.purgeFileStamp(stamp)) continue
          if (!expected) pending?.set('category:' + path, relative)
          found.set(path, stamp)
        }
      }
      // Check private originals as well as mirrors left by migration.
      // Inspect everything the final directory sweep can remove, not just
      // the public wrappers. Unknown names cannot be claimed by the row.
      const directory: string = context.filesDir + '/' + STORAGE_DIR + '/' + row.id
      const privateFiles: Set<string> = new Set<string>()
      const markers: Map<string, string> = new Map<string, string>()
      const reserved: Set<string> = StorageService.reservedMigrationNames(protectedPaths, directory, true)
      if (StorageService.attachmentPathExists(directory, true)) {
        if (!fs.lstatSync(directory).isDirectory()) return ''
        for (const entry of fs.listFileSync(directory)) {
          const path: string = entry.startsWith(directory + '/') ? entry : directory + '/' + entry
          const name: string = path.slice(directory.length + 1)
          if (name === METADATA_FILE) continue
          privateFiles.add(path)
          if (StorageService.reservedPrivateName(reserved, name)) continue
          if (StorageService.pendingMetadataName(name) && fs.lstatSync(path).isFile()) {
            // A partial marker cannot own the directory or block removal of
            // the verified PDF. Only a complete, matching marker is ours.
            if (pending && !expected) {
              const identity: string = StorageService.pendingMetadataIdentity(path, row)
              if (identity) markers.set(path, identity)
            }
            continue
          }
          if (!fs.lstatSync(path).isFile() || (name !== row.fileName && name !== 'original.pdf')) return ''
          found.set(path, fs.statSync(path))
        }
      }
      const reference: fs.Stat | undefined = found.get(trash)
      if (!reference || reference.size <= 0) return ''
      // Hold cooperative locks through the last verification and unlink.
      // Large files cannot be safely walked in one synchronous UI turn.
      if (locks && reference.size > StorageService.cleanupBlockBytes) {
        for (const path of found.keys()) {
          const file: fs.File = fs.openSync(path, fs.OpenMode.READ_ONLY)
          locks.set(path, file)
          if (typeof file.tryLock !== 'function') return ''
          try {
            file.tryLock(false)
          } catch (_busy) {
            // Retry only the original open descriptor. A new snapshot
            // after a writer's save could authorize deleting its new PDF.
            if (expected) throw _busy as Error
            await StorageService.yieldToUi()
            const original: fs.Stat | undefined = found.get(path)
            if (!original || !StorageService.sameCleanupFile(path, original)) return ''
            file.tryLock(false)
          }
          if (reference.size > StorageService.maxPathOnlyCleanupBytes) {
            const opened: fs.Stat = fs.statSync(file.fd)
            if (!opened.ino || !StorageService.sameCleanupFile(path, opened)) return ''
          }
        }
      }
      // Preflight must compare against the original selection, even when
      // the provider reports identical timestamps after a same-size save.
      const digest: string = expected || selectedDigest
      if (!digest) return ''
      if (locks && locks.size > 0 && Array.from(locks.keys()).some((path: string): boolean =>
        StorageService.requiresSinglePurgeReader(path))) {
        if (!await StorageService.verifySinglePurgeReaders(found, locks, reference.size, digest)) return ''
      } else {
        for (const path of found.keys()) {
          if ((expected || path !== trash) && await StorageService.sha256File(path, true) !== digest) return ''
        }
        // Hashing a sibling yields to editors. Reopen earlier files after
        // that yield even if the provider reports identical timestamps.
        for (const path of found.keys()) {
          if (path !== trash && !await StorageService.sameCleanupBytes(path, trash, reference.size)) return ''
        }
        if (await StorageService.sha256File(trash, true) !== digest) return ''
        if (locks && reference.size > StorageService.cleanupBlockBytes) {
          // A shared lock can be advisory. Independently reopen every path
          // after the last parser yield, including a solitary trash file.
          const checks: Promise<string>[] = []
          for (const path of found.keys()) checks.push(StorageService.finalCleanupHash(path))
          const finalDigests: string[] = await Promise.all(checks)
          if (finalDigests.some((value: string): boolean => value !== digest)) return ''
        }
        // Check the reference itself as well as every sibling after the
        // last yield, including the case where trash is the only copy.
        const bounded: boolean = reference.size <= StorageService.cleanupBlockBytes ||
          (locks !== undefined && reference.size <= StorageService.maxPathOnlyCleanupBytes)
        if (bounded &&
          !StorageService.heldBytesMatch(trash, reference.size, digest)) return ''
        for (const path of found.keys()) {
          if (path !== trash && !(bounded ?
            StorageService.equalBoundedCopies(path, trash, reference.size) :
            StorageService.checkCleanupPages(path, trash, reference.size))) return ''
        }
      }
      if (StorageService.attachmentPathExists(directory, true)) {
        if (!fs.lstatSync(directory).isDirectory()) return ''
        for (const entry of fs.listFileSync(directory)) {
          const path: string = entry.startsWith(directory + '/') ? entry : directory + '/' + entry
          if (path !== directory + '/' + METADATA_FILE && !privateFiles.has(path)) return ''
        }
      }
      for (const path of found.keys()) {
        const before: fs.Stat | undefined = found.get(path)
        if (!before || !StorageService.sameCleanupFile(path, before)) return ''
        if (verified) verified.set(path, before)
      }
      for (const path of absent) {
        if (StorageService.attachmentPathExists(path, true)) return ''
      }
      if (pending && markers.size) {
        pending.set('markers:' + row.id, directory)
        pending.set('markerPaths:' + row.id, JSON.stringify(Array.from(markers.keys())))
        markers.forEach((value: string, key: string): void => {
          pending.set('pending:' + key, value)
        })
      }
      if (!external) return StorageService.isExternalStorage() ? '' : digest
      return StorageService.isExternalStorage() && StorageService.externalPermissionHealthy &&
        StorageService.normalizeFolderUri(PreferencesUtil.getStorageUri()) === uri ? digest : ''
    } catch (_unavailable) {
      // A fresh digest read itself throws if the file changed. Never
      // recapture the preflight snapshot after that failure. Post-commit
      // retries remain bound to the original digest and file stamps.
      if (!expected || !retry) return ''
      if (locks && !StorageService.closePurgeReaders(locks)) return ''
      verified?.clear()
      await StorageService.yieldToUi()
      return StorageService.verifiedPurgeCopies(row, uri, expected, context, reservations, locks, verified, pending, false)
    }
  }

  private static pendingMetadataName(name: string): boolean {
    return /^metadata\.json\.citeora-pending-[a-z0-9]+-\d+-\d{1,2}$/.test(name)
  }

  // Metadata is serialized in field order. A crash during notes can leave
  // all ownership fields intact even when the notes differ from the master.
  private static readPendingMetadata(path: string, text: string): ItemMetadataFile | null {
    try {
      return JSON.parse(text) as ItemMetadataFile
    } catch (_partial) {
      const notes: number = text.search(/,\s*"notes"\s*:\s*\[/)
      if (notes > 0) {
        try {
          const header: ItemMetadataFile = JSON.parse(text.slice(0, notes) + '}') as ItemMetadataFile
          if (header.itemKey && Array.isArray(header.attachments)) return header
        } catch (_incomplete) {
          // Fall through to a byte-for-byte comparison with the master.
        }
      }
    }
    try {
      const master: string = path.slice(0, path.lastIndexOf('/')) + '/' + METADATA_FILE
      if (!StorageService.attachmentPathExists(master, true) || !fs.lstatSync(master).isFile()) return null
      const content: string = fs.readTextSync(master)
      if (!text || text.length >= content.length || !content.startsWith(text)) return null
      const record: ItemMetadataFile = JSON.parse(content) as ItemMetadataFile
      const key: string = JSON.stringify(record.itemKey)
      if (!record.itemKey || !text.includes(key) || !/"item"\s*:\s*\{/.test(text)) return null
      return record
    } catch (error) {
      throw new Error('Cannot confirm incomplete marker: ' + (error as Error).message)
    }
  }

  private static pendingMetadataIdentity(path: string, row: Attachment, retry: boolean = true): string {
    try {
      if (!fs.lstatSync(path).isFile()) return ''
      const before: fs.Stat = fs.statSync(path)
      if (before.size <= 0) return ''
      const text: string = fs.readTextSync(path)
      const record: ItemMetadataFile | null = StorageService.readPendingMetadata(path, text)
      if (!record) return ''
      const owner: Attachment | null = record.attachment
      if (record.schemaVersion !== 1 || record.item?.id !== row.itemId || !owner ||
        (record.itemKey && record.itemKey !== row.id) ||
        owner.id !== row.id || owner.itemId !== row.itemId || owner.createdTime !== row.createdTime ||
        owner.fileName !== row.fileName || owner.relativePath !== row.relativePath ||
        !StorageService.sameCleanupFile(path, before)) return ''
      // The durable retry record must not contain a second copy of notes.
      return StorageService.purgeFileStamp(before) + ':' + Sha256Compat.hashSmallStringSync(text)
    } catch (error) {
      if (retry) return StorageService.pendingMetadataIdentity(path, row, false)
      throw error as Error
    }
  }

  private static isolatePurgeFile(path: string, isolated: string, before: fs.Stat,
    current?: () => boolean): void {
    for (let attempt: number = 0; attempt < 2; attempt++) {
      if ((current && !current()) || !StorageService.sameCleanupFile(path, before) ||
        StorageService.attachmentPathExists(isolated, true)) throw new Error('Purge source changed')
      try {
        fs.moveFileSync(path, isolated, 1)
      } catch (error) {
        if (!StorageService.attachmentPathExists(isolated, true)) {
          if (!attempt) continue
          throw error as Error
        }
      }
      // The next step verifies the isolated inode and bytes, including
      // when the provider moved the file but lost the acknowledgement.
      if (StorageService.attachmentPathExists(isolated, true)) return
    }
    throw new Error('Purge move did not complete')
  }

  // Isolate the checked inode before unlink. The old public name is free
  // for another writer as soon as the move succeeds. Never delete it again.
  // Some providers expose only path metadata, yet their readers continue
  // to reference the detached inode. Keep a fresh sequential cursor across
  // unlink and read through EOF: an incremental save can append to the PDF.
  private static async retirePathPurgeReader(path: string, isolated: string, before: fs.Stat,
    digest: string, current: () => boolean): Promise<boolean | undefined> {
    if (StorageService.pendingPurgeEdit || !current() || StorageService.attachmentPathExists(path, true) ||
      !StorageService.heldBytesMatch(isolated, before.size, digest) ||
      !StorageService.sameCleanupFile(isolated, before)) return false
    let reader: fs.File | undefined = undefined
    try {
      reader = fs.openSync(isolated, fs.OpenMode.READ_ONLY)
      if (reader.fd === undefined || reader.fd < 0 || !current() ||
        StorageService.attachmentPathExists(path, true) || !fs.lstatSync(isolated).isFile() ||
        !StorageService.sameCleanupFile(isolated, before)) return false
      return await StorageService.retireSequentialPurgeReader(path, isolated, isolated, reader,
        before.size, digest, current)
    } catch (error) {
      // Propagate the failure to the owner of the isolation record.
      throw error as Error
    } finally {
      try {
        if (reader) fs.closeSync(reader)
      } catch (error) {
        throw error as Error
      }
    }
  }

  private static async purgeBoundedCopy(path: string, before: fs.Stat, digest: string,
    current: () => boolean, planned?: string, locked?: fs.File): Promise<boolean> {
    // On providers supporting descriptor reads use the same post-unlink
    // verification as for large files, even when the PDF fits one block.
    if (planned && typeof fs.mkdirSync === 'function' && typeof fs.copyFile === 'function') {
      let reader: fs.File | undefined = locked
      try {
        if (!reader) {
          reader = fs.openSync(path, fs.OpenMode.READ_ONLY)
          if (before.size > StorageService.cleanupBlockBytes && typeof reader.tryLock === 'function') {
            reader.tryLock(false)
          }
        }
        let held: fs.Stat | undefined = undefined
        try {
          held = fs.statSync(reader.fd)
        } catch (_unsupported) {
          // Path-only providers use synchronous isolation below.
        }
        if (held?.ino && held.size === before.size) {
          if (!current() || !StorageService.sameCleanupFile(path, before) ||
            !StorageService.sameCleanupFile(path, held)) return false
          if (!StorageService.canReadPurgePosition(reader)) {
            const replace: (next: fs.File | undefined) => void = (next: fs.File | undefined): void => { reader = next }
            return await StorageService.retireBoundedReader(path, planned, reader, before, digest,
              current, false, true, true, locked ? undefined : replace)
          }
          return await StorageService.purgeHeldCopy(path, reader, digest, current, planned)
        }
      } catch (_unavailable) {
        return false
      } finally {
        try {
          if (!locked && reader) fs.closeSync(reader)
        } catch (_closeFailed) {
          hilog.warn(DOMAIN, TAG, 'Purge reader close failed')
        }
        if (!locked && StorageService.pendingPurgeEdit) await StorageService.flushPurgeEdit()
      }
    }
    const isolated: string = planned ?? StorageService.uniqueMigrationPath(path, '.citeora-recovery-')
    let moved: boolean = false
    try {
      if (!current() || !StorageService.sameCleanupFile(path, before)) return false
      StorageService.isolatePurgeFile(path, isolated, before, current)
      moved = true
      const after: fs.Stat = fs.statSync(isolated)
      // Rename can update ctime. Compare the inode, modification time and
      // actual bytes instead, then pin the new ctime through unlink.
      if (!fs.lstatSync(isolated).isFile() || !after.ino || after.ino !== before.ino ||
        after.size !== before.size || after.mtime !== before.mtime || after.mtimeNs !== before.mtimeNs ||
        !StorageService.sameCleanupFile(isolated, after)) return false
      for (let attempt: number = 0; attempt < 2; attempt++) {
        // The public-name lookup itself can race a write through an open
        // descriptor. Check bytes and timestamps after that last lookup.
        const retired: boolean | undefined =
          await StorageService.retirePathPurgeReader(path, isolated, after, digest, current)
        if (retired) break
        if (retired === false || !StorageService.attachmentPathExists(isolated, true)) return false
        if (attempt === 1) {
          // Keep the recorded isolation name for retry, without changing
          // ctime again or restoring over a concurrent write.
          if (planned) moved = false
          return false
        }
      }
      moved = false
      StorageService.removeDirectoryIfEmpty(path.slice(0, path.lastIndexOf('/')))
      return !StorageService.attachmentPathExists(path, true)
    } catch (_provider) {
      if (planned) {
        moved = false
        return false
      }
      // Some providers complete the rename before reporting failure.
      // Only claim that name if it is still our original inode.
      try {
        if (!moved && before.ino && StorageService.attachmentPathExists(isolated, true) &&
          fs.lstatSync(isolated).isFile() && fs.statSync(isolated).ino === before.ino) moved = true
      } catch (_offline) {
        // Keep the purge guard and leave any unverified name alone.
      }
      return false
    } finally {
      if (moved && StorageService.attachmentPathExists(isolated, true)) {
        try {
          fs.moveFileSync(isolated, path, 1)
        } catch (_occupied) {
          await DBHelper.retainMigrationFallback(isolated)
        }
      }
    }
  }

  private static purgeFileStamp(file: fs.Stat): string {
    // HarmonyOS exposes inode and nanosecond times as bigint. Preserve
    // every bit, including values outside Number's exact integer range.
    return [String(file.ino), String(file.size), String(file.ctime), String(file.ctimeNs),
      String(file.mtime), String(file.mtimeNs)].join(':')
  }

  // A provider may expose moveFileSync but reject moves, silently ignore
  // them or leave both names behind. Exercise it before losing the trash
  // row, using a disposable marker instead of moving the user's PDF.
  private static canIsolatePurgeFile(directory: string, lockDuringMove: boolean): boolean {
    const token: string = Date.now().toString() + '-' + Math.random().toString(36).slice(2)
    const probe: string = directory + '/.citeora-probe-' + token + '-' + METADATA_FILE
    const moved: string = probe + '.moved'
    let usable: boolean = false
    let created: boolean = false
    try {
      if (StorageService.attachmentPathExists(probe, true) || StorageService.attachmentPathExists(moved, true)) return false
      const file: fs.File = fs.openSync(probe, fs.OpenMode.WRITE_ONLY | fs.OpenMode.CREATE | fs.OpenMode.NOFOLLOW)
      created = true
      try {
        fs.writeSync(file.fd, token)
      } finally {
        fs.closeSync(file)
      }
      const before: fs.Stat = fs.statSync(probe)
      if (!before.ino || fs.readTextSync(probe) !== token) return false
      // A descriptor-backed cleanup renames the original under a shared
      // reader. A path-only cleanup can close it before the rename.
      const source: fs.File = fs.openSync(probe, fs.OpenMode.READ_ONLY)
      let heldMove: boolean = false
      try {
        heldMove = StorageService.sameCleanupFile(source.fd, before, true)
        if (heldMove && lockDuringMove && typeof source.tryLock === 'function') {
          try {
            source.tryLock(false)
          } catch (_unsupported) {
            // The actual document lock is still checked independently.
          }
        }
        if (heldMove) StorageService.isolatePurgeFile(probe, moved, before)
      } finally {
        fs.closeSync(source)
      }
      if (!heldMove) StorageService.isolatePurgeFile(probe, moved, before)
      const after: fs.Stat = fs.statSync(moved)
      if (StorageService.attachmentPathExists(probe, true) || after.ino !== before.ino ||
        !fs.lstatSync(moved).isFile() || fs.readTextSync(moved) !== token) return false
      // Recovery reads the original inode across unlink. A provider that
      // forbids this would strand every isolated PDF after the DB commit.
      const held: fs.File = fs.openSync(moved, fs.OpenMode.READ_ONLY)
      try {
        usable = StorageService.sameCleanupFile(moved, after) && StorageService.unlinkImportFile(moved)
      } finally {
        fs.closeSync(held)
      }
    } catch (_unsupported) {
      usable = false
    } finally {
      if (created) {
        for (const path of [probe, moved]) {
          try {
            if (StorageService.attachmentPathExists(path, true) &&
              (!fs.lstatSync(path).isFile() || fs.readTextSync(path) !== token ||
              !StorageService.unlinkImportFile(path))) usable = false
          } catch (_offline) {
            usable = false
          }
        }
      }
    }
    return usable
  }

  // Keep the shared lock while collecting the independent digest. The
  // yielding PDF parser will subsequently reopen the public name.
  private static async unwatchedPurgeDigest(path: string, reader: fs.File, size: number): Promise<string> {
    try {
      return (await fileHash.hash(path, 'sha256')).toLowerCase()
    } catch (_unsupported) {
      return StorageService.detachedPurgeDigest(reader, size)
    }
  }

  // A short read can yield even on a small PDF. Pin all bounded sources
  // before the first asynchronous read or parser callback.
  private static async selectPurgeDigest(path: string, original?: fs.Stat,
    recordedDigest: string = '', forDeletion: boolean = false): Promise<string> {
    if (!original || original.size <= 0) return ''
    const length: number = Math.min(original.size, StorageService.maxPathOnlyCleanupBytes)
    const offset: number = original.size - length
    let reader: fs.File | undefined = undefined
    let watcher: fs.Watcher | undefined = undefined
    let changed: boolean = false
    let selected: string = ''
    try {
      reader = fs.openSync(path, fs.OpenMode.READ_ONLY)
      let busy: boolean = false
      let unmonitored: boolean = false
      let retryPrefix: string = ''
      let retryTail: string = ''
      if (offset > 0 || (forDeletion && typeof reader.tryLock === 'function')) {
        try {
          const monitor: fs.Watcher = fs.createWatcher(path, 0x002 | 0x008 | 0x400 | 0x800,
            (): void => { changed = true })
          monitor.start()
          watcher = monitor
        } catch (_unsupported) {
          // The independent digest below also covers unmonitored providers.
        }
      }
      if (offset > 0) {
        if (typeof reader.tryLock !== 'function') return ''
        // A candidate can be compared across two bounded windows. A real
        // deletion must never rely on bytes read before locking the file.
        const recorded: boolean = /^[0-9a-f]{64}$/.test(recordedDigest)
        if (!forDeletion && !recorded && offset <= length) {
          retryPrefix = StorageService.boundedPurgeDigest(reader, length)
          retryTail = StorageService.boundedPurgeDigest(reader, length, offset)
          if (!retryPrefix || !retryTail) return ''
        }
        try {
          reader.tryLock(false)
        } catch (_busy) {
          busy = true
          if (!recorded && !retryTail) return ''
          await StorageService.yieldToUi()
          if (changed || !StorageService.sameCleanupFile(path, original)) return ''
          reader.tryLock(false)
        }
      }
      if (forDeletion && offset === 0 && typeof reader.tryLock === 'function') {
        // Even a small PDF can take several reads on a stream provider.
        // Lock before the first byte so a concurrent save cannot replace
        // a not-yet-read block without changing coarse timestamps.
        try {
          reader.tryLock(false)
        } catch (error) {
          const code: number = (error as BusinessError).code
          if (code === 13900031 || code === 13900043) {
            unmonitored = !watcher
          } else {
            if (!StorageService.sameCleanupFile(path, original)) return ''
            if (!/^[0-9a-f]{64}$/.test(recordedDigest)) return ''
            busy = true
            reader.tryLock(false)
          }
        }
      }
      const pinned: string = StorageService.boundedPurgeDigest(reader, length, offset, undefined, true)
      if (!pinned || (offset === 0 && busy && pinned !== recordedDigest) ||
        !StorageService.sameCleanupFile(path, original)) return ''
      let independent: string = pinned
      if (offset > 0) {
        const prefix: string = offset <= length ? StorageService.boundedPurgeDigest(reader, length) : ''
        if (retryTail && (pinned !== retryTail || prefix !== retryPrefix)) return ''
        independent = await StorageService.unwatchedPurgeDigest(path, reader, original.size)
        if (!independent || changed || !StorageService.sameCleanupFile(path, original) ||
          (busy && !retryTail && independent !== recordedDigest) ||
          (prefix && StorageService.boundedPurgeDigest(reader, length) !== prefix) ||
          StorageService.boundedPurgeDigest(reader, length, offset) !== pinned) return ''
      }
      // The next pass opens the public path itself. Release the selection
      // descriptor first for providers that allow a single reader.
      const opened: fs.File = reader
      reader = undefined
      fs.closeSync(opened)
      const digest: string = await StorageService.sha256File(path, true)
      if (watcher) await StorageService.yieldToUi()
      if (!changed && digest === independent && StorageService.sameCleanupFile(path, original)) selected = digest
      // With neither locks nor notifications an earlier edit cannot be
      // distinguished from a save during tryLock. Require another purge
      // request and two fresh matching reads before accepting that revision.
      if (unmonitored && selected && selected !== recordedDigest) {
        const proof: string = StorageService.purgeFileStamp(original) + ':' + selected
        if (StorageService.pendingPurgeSelections.get(path) !== proof) {
          if (StorageService.pendingPurgeSelections.size >= 8192) StorageService.pendingPurgeSelections.clear()
          StorageService.pendingPurgeSelections.set(path, proof)
          return ''
        }
      }
      StorageService.pendingPurgeSelections.delete(path)
    } catch (_busy) {
      return ''
    } finally {
      if (watcher) {
        try {
          watcher.stop()
        } catch (_closed) {
          // A provider can stop its watch when the path disappears.
        }
      }
      try {
        if (reader) fs.closeSync(reader)
      } catch (_busy) {
        selected = ''
      }
    }
    return selected
  }

  /** Keep all PDFs recoverable before an active item leaves the category view. */
  static async ensureRecoverableItemFiles(itemId: number, context: common.UIAbilityContext,
    beforePurge: boolean = false, purgeDigests?: Map<string, string>): Promise<boolean> {
    const attachments: Array<Attachment> = await DBHelper.queryAttachmentsByItemId(itemId)
    if (beforePurge && purgeDigests) {
      if (attachments.length && typeof fs.moveFileSync !== 'function') return false
      purgeDigests.set('count', String(attachments.length))
      for (const row of attachments) purgeDigests.set('row:' + row.id, JSON.stringify(row))
    }
    const originals: Map<string, fs.Stat> = new Map<string, fs.Stat>()
    const targets: RecoveryTarget[] = []
    const external: boolean = StorageService.isExternalStorage()
    const uri: string = external ? StorageService.normalizeFolderUri(PreferencesUtil.getStorageUri()) : ''
    const current: () => boolean = (): boolean => external === StorageService.isExternalStorage() &&
      (!external || (!!uri && StorageService.externalPermissionHealthy &&
        StorageService.normalizeFolderUri(PreferencesUtil.getStorageUri()) === uri))
    for (let i: number = 0; i < attachments.length; i++) {
      const attachment: Attachment = attachments[i]
      const sourcePath: string = StorageService.resolveAttachmentPath(attachment, context)
      if (sourcePath.length === 0) {
        hilog.error(DOMAIN, TAG, `Cannot preserve missing attachment ${attachment.id} during trash move`)
        return false
      }
      let recoveryDir: string = ''
      if (external) {
        recoveryDir = uri.length > 0 ? StorageService.uriToPath(uri) + '/' +
          TRASH_DIR + '/' + attachment.id : ''
        if (recoveryDir.length > 0 && !StorageService.ensureDirectory(recoveryDir)) recoveryDir = ''
      } else {
        recoveryDir = StorageService.ensureHexDirSandbox(attachment.id, context)
      }
      const recoveryPath: string = recoveryDir.length > 0 ?
        recoveryDir + '/' + attachment.fileName : ''
      if (!recoveryPath) return false
      targets.push({ source: sourcePath, path: recoveryPath, directory: recoveryDir })
      if (beforePurge) {
        // Selection precedes the asynchronous copy and ownership lookups.
        // A save during either must invalidate this attempt as well.
        try {
          originals.set(sourcePath, fs.statSync(sourcePath))
          if (recoveryPath !== sourcePath && StorageService.attachmentPathExists(recoveryPath, true)) {
            originals.set(recoveryPath, fs.statSync(recoveryPath))
          }
        } catch (_offline) {
          return false
        }
      }
    }
    // Pin the entire item before the first copy or reservation lookup.
    // A slow copy of one PDF must never select a later save of a sibling.
    let selected: string[] = []
    if (beforePurge) {
      // Only a bounded file can fall back to an unlocked path-only move.
      // Probe the reader handoff before selecting any deletion candidates.
      const recoveryRoot: string = external ? StorageService.uriToPath(uri) + '/' + TRASH_DIR :
        context.filesDir + '/' + STORAGE_DIR
      const boundedLock: boolean = Array.from(originals.values()).some((file: fs.Stat): boolean =>
        file.size > StorageService.cleanupBlockBytes && file.size <= StorageService.maxPathOnlyCleanupBytes)
      if (attachments.length && !StorageService.canIsolatePurgeFile(recoveryRoot, boundedLock)) return false
      try {
        selected = await Promise.all(targets.map((target: RecoveryTarget, index: number): Promise<string> =>
          StorageService.selectPurgeDigest(target.source, originals.get(target.source),
            attachments[index].promotionDigest ?? '', true)))
        if (selected.some((digest: string): boolean => !digest)) return false
      } catch (_changed) {
        return false
      }
    }
    for (let i: number = 0; i < targets.length; i++) {
      const target: RecoveryTarget = targets[i]
      if (!current()) return false
      if (beforePurge) {
        const source: fs.Stat | undefined = originals.get(target.source)
        const destination: fs.Stat | undefined = originals.get(target.path)
        if (!source || !selected[i] || !StorageService.sameCleanupFile(target.source, source)) return false
        try {
          if (target.source !== target.path && (destination ?
            !StorageService.sameCleanupFile(target.path, destination) :
            StorageService.attachmentPathExists(target.path, true))) return false
        } catch (_offline) {
          return false
        }
      }
      if (!await StorageService.copyPdfIfChanged(target.source, target.path, !external, undefined,
        external ? target.directory : '', undefined, beforePurge && target.source !== target.path ? selected[i] : '')) {
        hilog.error(DOMAIN, TAG, `Could not preserve attachment ${attachments[i].id} for trash recovery`)
        return false
      }
    }
    // Compare deferred mirrors while the recovery copy is still available.
    // A locked, divergent or unverified file must leave the trash row retryable.
    if (beforePurge) {
      if (!current()) return false
      for (let i: number = 0; i < attachments.length; i++) {
        const attachment: Attachment = attachments[i]
        const files: Map<string, fs.Stat> = new Map<string, fs.Stat>()
        // If a reader keeps any copy locked, leave its trash row retryable.
        // Reacquire after the DB transaction.
        const readers: Map<string, fs.File> = new Map<string, fs.File>()
        let digest: string = ''
        try {
          digest = await StorageService.verifiedPurgeCopies(attachment, uri, '', context,
            undefined, readers, files, purgeDigests, true, selected[i])
        } finally {
          if (!StorageService.closePurgeReaders(readers)) digest = ''
        }
        if (!digest) return false
        purgeDigests?.set(attachment.id, digest)
        purgeDigests?.set('root:' + attachment.id, uri)
        if (purgeDigests) {
          const keys: string[] = [attachment.id, 'root:' + attachment.id, 'markers:' + attachment.id]
          try {
            files.forEach((file: fs.Stat, path: string): void => {
              purgeDigests.set('file:' + path, StorageService.purgeFileStamp(file))
              purgeDigests.set('isolate:' + path, StorageService.uniqueMigrationPath(path, '.citeora-recovery-'))
              keys.push('file:' + path, 'category:' + path, 'isolate:' + path)
            })
          } catch (_unavailable) {
            return false
          }
          const markers: string[] = JSON.parse(purgeDigests.get('markerPaths:' + attachment.id) ?? '[]') as string[]
          for (const path of markers) keys.push('pending:' + path)
          const proofs: PurgeProof[] = []
          for (const key of keys) {
            const value: string | undefined = purgeDigests.get(key)
            if (value !== undefined) proofs.push({ key: key, value: value })
          }
          const plan: PurgePlan = { row: attachment, proofs: proofs }
          purgeDigests.set('plan:' + attachment.id, JSON.stringify(plan))
        }
      }
      for (const path of originals.keys()) {
        const stat: fs.Stat | undefined = originals.get(path)
        if (!stat || !StorageService.sameCleanupFile(path, stat)) return false
      }
      if (!external) return true
      const root: string = StorageService.uriToPath(uri)
      const pending: string[] = DBHelper.queryExternalManagedPathsSync(uri, 'retired', itemId, true)
      for (let i: number = 0; i < pending.length; i++) {
        if (!await StorageService.removeManagedMirror(root, pending[i], context, 0, itemId, attachments)) return false
      }
    }
    return true
  }

  /**
   * Return a folder URI that the system file manager can browse. Private
   * sandbox paths intentionally return an empty string.
   */
  static getBrowsableAttachmentFolderUri(attachment: Attachment, preferred: string = ''): string {
    if (!StorageService.isExternalStorage() || !StorageService.externalPermissionHealthy) {
      return ''
    }
    const folderUri: string = StorageService.normalizeFolderUri(PreferencesUtil.getStorageUri())
    if (folderUri.length === 0) {
      return ''
    }

    if (PreferencesUtil.getExternalViewRoot() === folderUri) {
      const itemDirs: Array<string> = StorageService.getManagedItemDirectories(folderUri, attachment.itemId)
      const rootPath: string = StorageService.uriToPath(folderUri)
      let fallback: string = ''
      for (let i: number = 0; i < itemDirs.length; i++) {
        const relativePath: string = itemDirs[i]
        if (!StorageService.isSafeManagedRelativePath(relativePath)) {
          continue
        }
        if (!StorageService.matchesManagedAttachment(rootPath, relativePath, attachment)) {
          continue
        }
        const candidateUri: string = folderUri + '/' + relativePath
        try {
          if (fs.accessSync(StorageService.uriToPath(candidateUri + '/' + attachment.fileName))) {
            if (!preferred || relativePath.substring(0, relativePath.lastIndexOf('/')) === preferred) return candidateUri
            if (!fallback) fallback = candidateUri
          }
        } catch (_e) {
          // Continue through category copies.
        }
      }
      if (fallback) return fallback
    }

    // Compatibility with external layouts created before direct category roots.
    const standardFolderUri: string = folderUri + '/' + STORAGE_DIR + '/' + attachment.id
    try {
      if (StorageService.legacyAttachmentExists(
        StorageService.uriToPath(standardFolderUri + '/' + attachment.fileName), attachment)) {
        return standardFolderUri
      }
    } catch (_e) {
      // Try the stored relative path below.
    }
    if (attachment.relativePath.length > 0) {
      const legacyFileUri: string = folderUri + '/' + attachment.relativePath
      try {
        if (StorageService.legacyAttachmentExists(StorageService.uriToPath(legacyFileUri), attachment)) {
          const lastSlash: number = legacyFileUri.lastIndexOf('/')
          return lastSlash > 0 ? legacyFileUri.substring(0, lastSlash) : ''
        }
      } catch (_e) {
        // No browsable external copy.
      }
    }
    return ''
  }

  /**
   * Move all live attachments to a new external root as one transaction:
   * stage and verify authoritative copies privately, commit preferences,
   * publish direct category folders, then clean the old managed view.
   */
  static async migrateStorageLocation(
    selectedFolderUri: string,
    context: common.UIAbilityContext
  ): Promise<StorageMigrationResult> {
    return StorageService.switchLocation(context, selectedFolderUri)
  }

  // Called before publishing database readiness and after a failed switch.
  // Leave the journal intact if either flush fails, so a retry is safe.
  static async recoverInterruptedSwitch(): Promise<void> {
    const pending: string[] = await DBHelper.interruptedStorageSwitch()
    if (!pending.length) return
    const mode: string = pending[0]
    const uri: string = pending[1]
    if (mode !== 'sandbox' && mode !== 'external') throw new Error('Invalid storage recovery mode')
    await PreferencesUtil.setStorageUriAndWait(uri)
    await PreferencesUtil.setStorageModeAndWait(mode)
    if (PreferencesUtil.getStorageMode() !== mode || PreferencesUtil.getStorageUri() !== uri) {
      throw new Error('Storage recovery did not persist')
    }
    await DBHelper.finishStorageRecovery()
  }

  private static async beginLocationSwitch(context: common.UIAbilityContext,
    externalUri?: string): Promise<StorageMigrationResult> {
    await StorageService.recoverInterruptedSwitch()
    return externalUri === undefined ? StorageService.migrateToSandboxOnce(context) :
      StorageService.migrateToExternalOnce(externalUri, context)
  }

  // Serialize switches and reserve the sandbox before the first DB/file
  // read. Already-running cleanup must discard its previous verification.
  private static async switchLocation(context: common.UIAbilityContext,
    externalUri?: string): Promise<StorageMigrationResult> {
    while (StorageService.locationSwitch !== null) {
      await StorageService.locationSwitch
    }
    StorageService.locationRevision++
    StorageService.switchingToSandbox = externalUri === undefined
    try {
      StorageService.locationSwitch = StorageService.beginLocationSwitch(context, externalUri)
      return await StorageService.locationSwitch
    } finally {
      StorageService.locationSwitch = null
      StorageService.switchingToSandbox = false
      StorageService.locationRevision++
    }
  }

  private static migrationIdentity(row: Attachment, size: number = row.fileSize): string {
    return JSON.stringify([row.id, String(row.itemId), row.fileName, row.relativePath,
      row.isPrimary ? '1' : '0', String(size)])
  }

  private static checkMigrationFiles(files: Map<string, fs.Stat>): void {
    for (const path of files.keys()) {
      const expected: fs.Stat | undefined = files.get(path)
      if (!expected || !StorageService.sameCleanupFile(path, expected)) {
        throw new Error('Storage migration file changed')
      }
    }
  }

  // A relative article path without a primary can belong to a trashed
  // document. Give the verified copy a fresh managed path so an unrelated
  // file at the same relative path in the new root is never adopted.
  private static async commitStorageLocation(context: common.UIAbilityContext, targetUri: string,
    expected: Map<string, string>, files: Map<string, fs.Stat>, created: string[],
    origins: Map<string, string>, owners?: Map<number, number>): Promise<number> {
    const oldMode: string = PreferencesUtil.getStorageMode()
    const oldUri: string = PreferencesUtil.getStorageUri()
    const external: boolean = targetUri.length > 0
    const target: string = external ? StorageService.uriToPath(targetUri) + '/' + INCOMING_DIR :
      StorageService.getSandboxStorageDir(context)
    const previous: Map<number, string> = await DBHelper.legacyStoragePaths()
    const next: Map<number, string> = new Map<number, string>()
    const retained: Map<number, string> = new Map<number, string>()
    const stagedLegacy: string[] = []
    const changingRoot: boolean = !external || !StorageService.isExternalStorage() ||
      targetUri !== StorageService.normalizeFolderUri(PreferencesUtil.getStorageUri())
    if (changingRoot && previous.size) {
      await DBHelper.prepareMigrationCopies()
      for (const itemId of previous.keys()) {
        const path: string = previous.get(itemId) ?? ''
        const source: string = StorageService.resolveLegacyFilePath(path, context, '', false, itemId)
        if (!source) throw new Error('Legacy PDF unavailable')
        const name: string = source.substring(source.lastIndexOf('/') + 1)
        if (!StorageService.isSafeManagedRelativePath(name) || name === METADATA_FILE) {
          throw new Error('Invalid legacy PDF name')
        }
        const id: string = await StorageService.generateHexId()
        const folder: string = target + '/' + id
        const destination: string = folder + '/' + name
        if (StorageService.attachmentPathExists(folder, true) || !StorageService.ensureDirectory(folder) ||
          !StorageService.wrapperAvailable(folder) || StorageService.attachmentPathExists(destination, true)) {
          throw new Error('Legacy PDF destination unavailable')
        }
        try {
          files.set(source, fs.statSync(source))
          // There is no attachment row for this fresh ID. Persist the
          // reservation before writing anything the orphan sweep can see.
          await DBHelper.retainMigrationFallback(destination)
          stagedLegacy.push(destination)
          await StorageService.stageNewMigrationFile(source, destination, files)
          origins.set(destination, source)
          created.push(destination)
          files.set(destination, fs.statSync(destination))
        } catch (_copyError) {
          throw new Error('Legacy PDF copy unavailable')
        }
        StorageService.fileHashCache.delete(source)
        StorageService.fileHashCache.delete(destination)
        if (!await StorageService.filesMatchBySha256(source, destination)) throw new Error('Legacy PDF copy changed')
        next.set(itemId, STORAGE_DIR + '/' + id + '/' + name)
        if (oldMode === 'sandbox') retained.set(itemId, source)
      }
    }
    await DBHelper.commitStorageSwitch(previous, next, retained, oldMode, oldUri, async (): Promise<void> => {
      const rows: Attachment[] = await DBHelper.queryAllAttachments()
      if (rows.length !== expected.size) throw new Error('Attachment list changed')
      const states: Map<number, number> | undefined = owners ?
        await DBHelper.queryLiteratureItemDeletionStates() : undefined
      for (const row of rows) {
        if (expected.get(row.id) !== StorageService.migrationIdentity(row) ||
          (owners && states && owners.get(row.itemId) !== states.get(row.itemId))) {
          throw new Error('Attachment changed during migration')
        }
      }
      StorageService.checkMigrationFiles(files)
      if (external) {
        await PreferencesUtil.setStorageUriAndWait(targetUri)
        await PreferencesUtil.setStorageModeAndWait('external')
      } else {
        await PreferencesUtil.setStorageModeAndWait('sandbox')
        await PreferencesUtil.setStorageUriAndWait('')
      }
      if (PreferencesUtil.getStorageMode() !== (external ? 'external' : 'sandbox') ||
        StorageService.normalizeFolderUri(PreferencesUtil.getStorageUri()) !== targetUri) {
        throw new Error('Storage preferences did not persist')
      }
      StorageService.checkMigrationFiles(files)
    }, stagedLegacy)
    return next.size
  }

  private static async migrateToExternalOnce(selectedFolderUri: string,
    context: common.UIAbilityContext): Promise<StorageMigrationResult> {
    const result: StorageMigrationResult = new StorageMigrationResult()
    const newRootUri: string = StorageService.normalizeFolderUri(selectedFolderUri)
    const oldRootUri: string = StorageService.normalizeFolderUri(PreferencesUtil.getStorageUri())
    const oldMode: string = PreferencesUtil.getStorageMode()

    if (newRootUri.length === 0) {
      result.failed = 1
      result.message = ServiceMsg.format('ss_no_target_folder')
      return result
    }
    if (!StorageService.probeExternalRoot(newRootUri)) {
      result.failed = 1
      result.message = ServiceMsg.format('ss_target_permission_unavailable')
      return result
    }
    if (oldMode === 'external' && oldRootUri.length > 0 && newRootUri !== oldRootUri &&
      newRootUri.startsWith(oldRootUri + '/')) {
      result.failed = 1
      result.message = ServiceMsg.format('ss_target_inside_library')
      return result
    }

    const oldManagedRoot: string = PreferencesUtil.getExternalViewRoot()
    const oldManagedCollectionDirs: Array<string> = StorageService.getManagedCollectionDirectories(oldRootUri)
    const oldOwners: Map<string, number> = new Map<string, number>()
    let oldManagedItemDirs: string[] = []
    if (oldMode === 'external' && oldRootUri && oldRootUri !== newRootUri) {
      try {
        oldManagedItemDirs = StorageService.migrationDirectories(oldRootUri, oldOwners)
      } catch (e) {
        result.failed = 1
        result.message = ServiceMsg.format('ss_switch_index_failed', [(e as Error).message])
        return result
      }
    }

    const ownerDeletionStates: Map<number, number> = await DBHelper.queryLiteratureItemDeletionStates()
    const staleAttachmentIds: Array<string> = []
    const createdCanonicalFiles: Array<string> = []
    const origins: Map<string, string> = new Map<string, string>()
    const replacements: Array<MigrationReplacement> = []
    const attachmentSizes: Map<string, number> = new Map<string, number>()
    const originalAttachmentSizes: Map<string, number> = new Map<string, number>()
    const expected: Map<string, string> = new Map<string, string>()
    const verified: Map<string, fs.Stat> = new Map<string, fs.Stat>()
    const newRootPath: string = StorageService.uriToPath(newRootUri)
    const attachmentPageSize: number = 200
    let attachmentAfterId: string = ''
    let processedAttachments: number = 0
    let attachmentPage: Array<Attachment> =
      await DBHelper.queryAllAttachmentsAfterId(attachmentAfterId, attachmentPageSize)
    while (attachmentPage.length > 0) {
      for (let i: number = 0; i < attachmentPage.length; i++) {
      const attachment: Attachment = attachmentPage[i]
      expected.set(attachment.id, StorageService.migrationIdentity(attachment))
      const ownerDeletedAt: number | undefined = ownerDeletionStates.get(attachment.itemId)
      if (ownerDeletedAt === undefined) {
        staleAttachmentIds.push(attachment.id)
        result.skipped++
        processedAttachments++
        continue
      }
      const sourcePath: string = StorageService.resolveAttachmentPathForLocation(
        attachment, oldMode, oldRootUri, context
      )
      if (sourcePath.length === 0) {
        result.failed++
        hilog.error(DOMAIN, TAG, `migrateStorageLocation: source missing for ${attachment.id}`)
        continue
      }

      let sourceSize: number = -1
      try {
        const sourceStat: fs.Stat = fs.statSync(sourcePath)
        verified.set(sourcePath, sourceStat)
        sourceSize = sourceStat.size
      } catch (e) {
        result.failed++
        hilog.error(DOMAIN, TAG, `migrateStorageLocation: stat failed for ${attachment.id}: ${(e as Error).message}`)
        continue
      }
      // External mode must never use the application sandbox as a migration
      // staging area. Active items stage below .citeora-incoming; trashed items
      // stage below .citeora-trash until the category view is verified.
      let canonicalDir: string = newRootPath + '/' +
        (ownerDeletedAt > 0 ? TRASH_DIR : INCOMING_DIR) + '/' + attachment.id
      if (!StorageService.ensureDirectory(canonicalDir)) canonicalDir = ''
      if (canonicalDir.length === 0 || !StorageService.wrapperAvailable(canonicalDir)) {
        result.failed++
        continue
      }
      const destinationPath: string = canonicalDir + '/' + attachment.fileName
      origins.set(destinationPath, sourcePath)
      let destinationExisted: boolean = false
      let installed: boolean = false
      let temporaryPath: string = ''
      let backupPath: string = ''
      try {
        destinationExisted = StorageService.attachmentPathExists(destinationPath, true)
        if (sourcePath !== destinationPath) {
          const needsReplacement: boolean = destinationExisted &&
            !await StorageService.freshCleanupDigest(sourcePath, destinationPath)
          if (!destinationExisted || needsReplacement) {
            if (needsReplacement && await DBHelper.retainedMigrationPath(destinationPath)) {
              throw new Error('The previous migration preserved a different PDF at the target')
            }
            temporaryPath = StorageService.uniqueMigrationPath(destinationPath, '.citeora-migrate-')
            await fs.copyFile(sourcePath, temporaryPath)
            if (!await StorageService.filesMatchBySha256(sourcePath, temporaryPath)) {
              throw new Error(ServiceMsg.format('ss_temp_copy_sha_mismatch'))
            }

            if (!StorageService.wrapperAvailable(canonicalDir)) throw new Error('Storage folder changed')
            if (destinationExisted) {
              backupPath = StorageService.uniqueMigrationPath(destinationPath, '.citeora-backup-')
              fs.moveFileSync(destinationPath, backupPath)
            }
            try {
              fs.moveFileSync(temporaryPath, destinationPath, 1)
              installed = true
              temporaryPath = ''
            } catch (replaceError) {
              if (backupPath.length > 0 && fs.accessSync(backupPath)) {
                fs.moveFileSync(backupPath, destinationPath, 1)
                backupPath = ''
              }
              throw new Error(ServiceMsg.format('ss_replace_target_failed', [(replaceError as Error).message]))
            }
          }
        }
        const copiedStat: fs.Stat = await fs.stat(destinationPath)
        verified.set(destinationPath, copiedStat)
        if (copiedStat.size !== sourceSize || copiedStat.size <= 100 ||
          (copiedStat.size < attachment.fileSize && !StorageService.hasPdfEnvelope(destinationPath)) ||
          !await StorageService.filesMatchBySha256(sourcePath, destinationPath)) {
          throw new Error(ServiceMsg.format('ss_target_file_sha_mismatch'))
        } else {
          if (!destinationExisted) createdCanonicalFiles.push(destinationPath)
          if (backupPath.length > 0) {
            const replacement: MigrationReplacement = new MigrationReplacement()
            replacement.destinationPath = destinationPath
            replacement.backupPath = backupPath
            replacements.push(replacement)
            backupPath = ''
          }
          if (!attachment.isPrimary || copiedStat.size === attachment.fileSize ||
            await StorageService.verifyPdfRevision(attachment, destinationPath, copiedStat.size,
              await StorageService.sha256File(destinationPath, true))) {
            originalAttachmentSizes.set(attachment.id, attachment.fileSize)
            attachmentSizes.set(attachment.id, copiedStat.size)
            expected.set(attachment.id, StorageService.migrationIdentity(attachment, copiedStat.size))
          }
          result.migrated++
        }
      } catch (e) {
        if (temporaryPath && (e as BusinessError).code !== 13900015) {
          await StorageService.discardMigrationCopy(temporaryPath, sourcePath, verified, true)
        }
        if (backupPath.length > 0) {
          try {
            if (fs.accessSync(backupPath) && installed &&
              await StorageService.discardMigrationCopy(destinationPath, sourcePath, verified)) {
              fs.moveFileSync(backupPath, destinationPath, 1)
            }
          } catch (restoreError) {
            hilog.error(DOMAIN, TAG,
              `migrateStorageLocation: immediate restore failed for ${attachment.id}: ${(restoreError as Error).message}`)
          }
        } else if (installed && !destinationExisted) {
          await StorageService.discardMigrationCopy(destinationPath, sourcePath, verified)
        }
        result.failed++
        hilog.error(DOMAIN, TAG, `migrateStorageLocation: copy failed for ${attachment.id}: ${(e as Error).message}`)
      }
      processedAttachments++
      if (processedAttachments % 20 === 0) await StorageService.yieldToUi()
      }
      attachmentAfterId = attachmentPage[attachmentPage.length - 1].id
      attachmentPage = await DBHelper.queryAllAttachmentsAfterId(attachmentAfterId, attachmentPageSize)
    }

    if (result.failed > 0) {
      await StorageService.rollbackMigrationFiles(createdCanonicalFiles, replacements, origins, verified)
      result.migrated = 0
      result.message = ServiceMsg.format('ss_switch_copy_failed', [String(result.failed)])
      return result
    }

    const updatedSizeIds: Array<string> = []
    try {
      const sizeIds: Array<string> = Array.from(attachmentSizes.keys())
      for (let i: number = 0; i < sizeIds.length; i++) {
        const size: number | undefined = attachmentSizes.get(sizeIds[i])
        if (size === undefined) continue
        await DBHelper.updateAttachmentFileSize(sizeIds[i], size)
        updatedSizeIds.push(sizeIds[i])
      }
    } catch (e) {
      for (let i: number = updatedSizeIds.length - 1; i >= 0; i--) {
        const oldSize: number | undefined = originalAttachmentSizes.get(updatedSizeIds[i])
        if (oldSize !== undefined) {
          try {
            await DBHelper.updateAttachmentFileSize(updatedSizeIds[i], oldSize)
          } catch (_restoreError) {
          }
        }
      }
      await StorageService.rollbackMigrationFiles(createdCanonicalFiles, replacements, origins, verified)
      result.migrated = 0
      result.failed = 1
      result.message = ServiceMsg.format('ss_switch_index_failed', [(e as Error).message])
      return result
    }

    // Commit only after every live attachment has been verified at the target.
    // These settings determine which physical copy is authoritative, so wait
    // for Preferences.flush instead of trusting only the in-memory value.
    let preferenceCommitFailed: boolean = false
    let legacyCount: number = 0
    try {
      legacyCount = await StorageService.commitStorageLocation(context, newRootUri,
        expected, verified, createdCanonicalFiles, origins, ownerDeletionStates)
      result.migrated += legacyCount
    } catch (_preferenceError) {
      hilog.warn(DOMAIN, TAG, 'External storage switch cancelled: ' + (_preferenceError as Error).message)
      preferenceCommitFailed = true
    }
    const committedRootUri: string = StorageService.normalizeFolderUri(PreferencesUtil.getStorageUri())
    if (preferenceCommitFailed || committedRootUri !== newRootUri ||
      PreferencesUtil.getStorageMode() !== 'external') {
      for (let i: number = updatedSizeIds.length - 1; i >= 0; i--) {
        const oldSize: number | undefined = originalAttachmentSizes.get(updatedSizeIds[i])
        if (oldSize !== undefined) {
          try {
            await DBHelper.updateAttachmentFileSize(updatedSizeIds[i], oldSize)
          } catch (_restoreError) {
          }
        }
      }
      let restored: boolean = false
      try {
        await StorageService.recoverInterruptedSwitch()
        restored = PreferencesUtil.getStorageMode() === oldMode &&
          StorageService.normalizeFolderUri(PreferencesUtil.getStorageUri()) === oldRootUri
      } catch (restorePreferenceError) {
        hilog.error(DOMAIN, TAG,
          `Storage preference rollback failed: ${(restorePreferenceError as Error).message}`)
      }
      StorageService.externalPermissionHealthy = oldMode === 'external' &&
        StorageService.probeExternalRoot(oldRootUri)
      if (restored) await StorageService.rollbackMigrationFiles(createdCanonicalFiles, replacements, origins, verified)
      result.migrated = 0
      result.failed = 1
      result.message = ServiceMsg.format('ss_switch_persist_failed')
      return result
    }
    StorageService.externalPermissionHealthy = true

    for (let i: number = 0; i < staleAttachmentIds.length; i++) {
      await DBHelper.deleteAttachment(staleAttachmentIds[i])
      if ((i + 1) % 50 === 0) await StorageService.yieldToUi()
    }

    const librarySynced: boolean = await StorageService.syncLibraryStructure(context)
    try {
      await DBHelper.refreshAllHasPrimaryAttachment()
    } catch (refreshError) {
      hilog.warn(DOMAIN, TAG,
        `migrateStorageLocation: hasPrimaryAttachment refresh failed: ${(refreshError as Error).message}`)
    }
    StorageService.discardMigrationBackups(replacements)
    if (!librarySynced) {
      // Every attachment was already copied and verified in the new external
      // incoming/trash area. Do not revert or delete those copies: structure
      // publication may have removed some old private fallbacks already.
      result.success = false
      result.failed = 1
      result.message = ServiceMsg.format('ss_switch_partial_sync')
      return result
    }

    let externalRemoved: boolean = true
    if (oldMode === 'external' && oldRootUri.length > 0 && oldRootUri !== newRootUri) {
      const oldManagedRemoved: boolean = oldManagedRoot === oldRootUri ?
        await StorageService.cleanupManagedExternalView(
          oldRootUri,
          oldManagedItemDirs,
          oldManagedCollectionDirs,
          context,
          oldOwners
        ) : oldManagedItemDirs.length === 0
      // Do not recursively delete generic wrapper names at an old user-chosen
      // root. Those directories can contain unrelated user files. The indexed
      // category copies above are deleted only after their Citeora metadata is
      // verified; legacy wrapper remnants are deliberately retained.
      externalRemoved = oldManagedRemoved
      const oldWrapperPaths: Array<string> = [
        StorageService.uriToPath(oldRootUri + '/' + STORAGE_DIR),
        StorageService.uriToPath(oldRootUri + '/' + INCOMING_DIR),
        StorageService.uriToPath(oldRootUri + '/' + TRASH_DIR),
        StorageService.uriToPath(oldRootUri + '/' + COLLECTIONS_DIR)
      ]
      for (let i: number = 0; i < oldWrapperPaths.length; i++) {
        if (!StorageService.removeDirectoryIfEmpty(oldWrapperPaths[i])) {
          externalRemoved = false
        }
      }
      if (oldManagedRemoved) {
        try {
          await DBHelper.clearExternalManagedPaths(oldRootUri)
        } catch (e) {
          externalRemoved = false
          hilog.warn(DOMAIN, TAG, `Failed to clear old path index: ${(e as Error).message}`)
        }
      }
    }
    // Legacy sources are deliberately retained at the previous root.
    result.oldDataRemoved = externalRemoved && legacyCount === 0
    result.success = true
    result.message = result.oldDataRemoved ?
      ServiceMsg.format('ss_switch_done', [String(result.migrated)]) :
      ServiceMsg.format('ss_switch_old_data_left', [String(result.migrated)])
    hilog.info(DOMAIN, TAG,
      `migrateStorageLocation: success=${result.success}, migrated=${result.migrated}, removed=${result.oldDataRemoved}`)
    return result
  }

  /**
   * Switch back to the application sandbox: copy every attachment from the
   * external library folder into sandbox hex storage, verify each copy with
   * SHA-256, commit storageMode='sandbox', then rewrite the DB relative paths.
   * Copies are staged so a failure before the commit leaves external data
   * untouched; DB path rewrites happen after the mode commit and are best-effort
   * with per-row logging.
   */
  static async migrateToSandbox(context: common.UIAbilityContext): Promise<StorageMigrationResult> {
    return StorageService.switchLocation(context)
  }

  private static async migrateToSandboxOnce(context: common.UIAbilityContext): Promise<StorageMigrationResult> {
    const result: StorageMigrationResult = new StorageMigrationResult()
    if (!StorageService.isExternalStorage()) {
      result.success = true
      return result
    }
    const oldRootUri: string = StorageService.normalizeFolderUri(PreferencesUtil.getStorageUri())
    const oldMode: string = PreferencesUtil.getStorageMode()
    const stagedPaths: Array<string> = []
    const origins: Map<string, string> = new Map<string, string>()
    const verified: Map<string, fs.Stat> = new Map<string, fs.Stat>()
    try {
      const sandboxBase: string = context.filesDir + '/' + STORAGE_DIR
      const attachments: Array<Attachment> = await DBHelper.queryAllAttachments()
      const pathUpdates: Array<Attachment> = []
      const expected: Map<string, string> = new Map<string, string>()
      for (let i: number = 0; i < attachments.length; i++) {
        const attachment: Attachment = attachments[i]
        expected.set(attachment.id, StorageService.migrationIdentity(attachment))
        if (attachment.fileName.length === 0) {
          hilog.warn(DOMAIN, TAG, `migrateToSandbox: skipped attachment ${attachment.id} (empty fileName)`)
          continue
        }
        const sourcePath: string = StorageService.resolveAttachmentPathForLocation(
          attachment, 'external', oldRootUri, context)
        if (sourcePath.length === 0) {
          result.failed++
          hilog.error(DOMAIN, TAG, `migrateToSandbox: source missing for ${attachment.id} (item=${attachment.itemId}, relativePath=${attachment.relativePath})`)
          continue
        }
        const destDir: string = sandboxBase + '/' + attachment.id
        if (!StorageService.ensureDirectory(destDir)) {
          result.failed++
          continue
        }
        const destPath: string = destDir + '/' + attachment.fileName
        try {
          verified.set(sourcePath, fs.statSync(sourcePath))
          if (sourcePath !== destPath) {
            if (!StorageService.attachmentPathExists(destPath, true) ||
              await StorageService.preserveShortFallback(sourcePath, destPath, attachment.fileSize)) {
              await StorageService.stageNewMigrationFile(sourcePath, destPath, verified)
              origins.set(destPath, sourcePath)
              stagedPaths.push(destPath)
            }
            const copied: fs.Stat = fs.statSync(destPath)
            verified.set(destPath, copied)
            const copiedSize: number = copied.size
            StorageService.fileHashCache.delete(sourcePath)
            StorageService.fileHashCache.delete(destPath)
            if (copiedSize <= 100 || (copiedSize < attachment.fileSize && !StorageService.hasPdfEnvelope(destPath)) ||
              !await StorageService.filesMatchBySha256(sourcePath, destPath)) {
              throw new Error(ServiceMsg.format('ss_target_file_sha_mismatch'))
            }
          }
          result.migrated++
          pathUpdates.push(attachment)
        } catch (e) {
          result.failed++
          hilog.error(DOMAIN, TAG,
            `migrateToSandbox: copy failed for ${attachment.id}: ${(e as Error).message}`)
        }
        if ((i + 1) % 20 === 0) await StorageService.yieldToUi()
      }

      if (result.failed > 0) {
        await StorageService.rollbackMigrationFiles(stagedPaths, [], origins, verified)
        result.migrated = 0
        result.message = ServiceMsg.format('ss_switch_copy_failed', [String(result.failed)])
        return result
      }

      // Commit the mode switch. Files are already verified inside the sandbox,
      // so a preference failure here is fatal-safe: rollback the staged copies.
      let preferenceCommitFailed: boolean = false
      let legacyCount: number = 0
      try {
        legacyCount = await StorageService.commitStorageLocation(context, '', expected, verified, stagedPaths, origins)
        result.migrated += legacyCount
      } catch (_preferenceError) {
        hilog.warn(DOMAIN, TAG, 'Sandbox switch cancelled: ' + (_preferenceError as Error).message)
        preferenceCommitFailed = true
      }
      if (preferenceCommitFailed || PreferencesUtil.getStorageMode() !== 'sandbox') {
        let restored: boolean = false
        try {
          await StorageService.recoverInterruptedSwitch()
          restored = PreferencesUtil.getStorageMode() === oldMode &&
            StorageService.normalizeFolderUri(PreferencesUtil.getStorageUri()) === oldRootUri
        } catch (restoreError) {
          hilog.error(DOMAIN, TAG,
            `migrateToSandbox: preference rollback failed: ${(restoreError as Error).message}`)
        }
        if (restored) await StorageService.rollbackMigrationFiles(stagedPaths, [], origins, verified)
        result.migrated = 0
        result.failed = 1
        result.message = ServiceMsg.format('ss_switch_persist_failed')
        return result
      }

      // The copies are now live. Failures during reporting or old-root
      // cleanup must never roll back the committed sandbox files.
      stagedPaths.length = 0
      // Rewrite DB paths to the sandbox layout after the commit.
      for (let i: number = 0; i < pathUpdates.length; i++) {
        const attachment: Attachment = pathUpdates[i]
        const relativePath: string = STORAGE_DIR + '/' + attachment.id + '/' + attachment.fileName
        try {
          await DBHelper.updateAttachmentRelativePath(attachment.id, relativePath)
        } catch (e) {
          hilog.error(DOMAIN, TAG,
            `migrateToSandbox: path update failed for ${attachment.id}: ${(e as Error).message}`)
        }
        try {
          if (attachment.isPrimary) await DBHelper.updateLocalArticleFilePath(attachment.itemId, relativePath, attachment.id)
        } catch (e) {
          hilog.warn(DOMAIN, TAG,
            `migrateToSandbox: article path update failed for item ${attachment.itemId}: ${(e as Error).message}`)
        }
        if ((i + 1) % 50 === 0) await StorageService.yieldToUi()
      }

      // Re-sync the cached hasPrimaryAttachment flag from the attachments
      // table so the library list reflects the migrated PDFs immediately.
      try {
        await DBHelper.refreshAllHasPrimaryAttachment()
      } catch (refreshError) {
        hilog.warn(DOMAIN, TAG,
          `migrateToSandbox: hasPrimaryAttachment refresh failed: ${(refreshError as Error).message}`)
      }

      // Best-effort cleanup of the external managed view. Generic user files
      // are never deleted; leftovers are reported by oldDataRemoved=false.
      let externalRemoved: boolean = legacyCount === 0
      try {
        const oldOwners: Map<string, number> = new Map<string, number>()
        const managedItemDirs: string[] = StorageService.migrationDirectories(oldRootUri, oldOwners)
        const managedCollectionDirs: Array<string> =
          StorageService.getManagedCollectionDirectories(oldRootUri)
        const managedRemoved: boolean = PreferencesUtil.getExternalViewRoot() === oldRootUri ?
          await StorageService.cleanupManagedExternalView(oldRootUri, managedItemDirs, managedCollectionDirs,
            context, oldOwners) : managedItemDirs.length === 0
        const oldWrapperPaths: Array<string> = [
          StorageService.uriToPath(oldRootUri + '/' + STORAGE_DIR),
          StorageService.uriToPath(oldRootUri + '/' + INCOMING_DIR),
          StorageService.uriToPath(oldRootUri + '/' + TRASH_DIR),
          StorageService.uriToPath(oldRootUri + '/' + COLLECTIONS_DIR)
        ]
        for (let i: number = 0; i < oldWrapperPaths.length; i++) {
          if (!StorageService.removeDirectoryIfEmpty(oldWrapperPaths[i])) {
            externalRemoved = false
          }
        }
        if (!managedRemoved) externalRemoved = false
        else await DBHelper.clearExternalManagedPaths(oldRootUri)
      } catch (cleanupError) {
        hilog.warn(DOMAIN, TAG,
          `migrateToSandbox: external cleanup skipped: ${(cleanupError as Error).message}`)
        externalRemoved = false
      }

      PreferencesUtil.setStorageNoPersist(false)
      // Old mirror cleanup is asynchronous. If a target was removed in
      // the meantime, keep the old copy and never report a complete move.
      for (const path of verified.keys()) {
        if (!path.startsWith(sandboxBase + '/')) continue
        const snapshot: fs.Stat | undefined = verified.get(path)
        if (!snapshot || !StorageService.sameCleanupFile(path, snapshot)) result.failed++
      }
      if (result.failed > 0) {
        result.oldDataRemoved = false
        result.migrated = Math.max(0, result.migrated - result.failed)
        result.message = ServiceMsg.format('ss_target_file_sha_mismatch')
        return result
      }
      result.oldDataRemoved = externalRemoved
      result.success = true
      result.message = ServiceMsg.format(externalRemoved ? 'ss_switch_done' : 'ss_switch_old_data_left',
        [String(result.migrated)])
      hilog.info(DOMAIN, TAG,
        `migrateToSandbox: success, migrated=${result.migrated}, removed=${externalRemoved}`)
      return result
    } catch (e) {
      await StorageService.rollbackMigrationFiles(stagedPaths, [], origins, verified)
      result.failed = 1
      result.message = ServiceMsg.format('ss_switch_persist_failed')
      hilog.error(DOMAIN, TAG, `migrateToSandbox failed: ${(e as Error).message}`)
      return result
    }
  }

  private static resolveAttachmentPathForLocation(
    attachment: Attachment,
    oldMode: string,
    oldRootUri: string,
    context: common.UIAbilityContext
  ): string {
    const candidates: Array<string> = []
    if (oldMode === 'external' && oldRootUri.length > 0) {
      if (PreferencesUtil.getExternalViewRoot() === oldRootUri) {
        const managedItemDirs: Array<string> =
          StorageService.getManagedItemDirectories(oldRootUri, attachment.itemId)
        const oldRootPath: string = StorageService.uriToPath(oldRootUri)
        for (let i: number = 0; i < managedItemDirs.length; i++) {
          const relativePath: string = managedItemDirs[i]
          if (StorageService.isSafeManagedRelativePath(relativePath) &&
            StorageService.matchesManagedAttachment(oldRootPath, relativePath, attachment)) {
            candidates.push(StorageService.uriToPath(
              oldRootUri + '/' + relativePath + '/' + attachment.fileName
            ))
          }
        }
      }
      for (const wrapper of [INCOMING_DIR, TRASH_DIR]) {
        const path: string = StorageService.uriToPath(
          oldRootUri + '/' + wrapper + '/' + attachment.id + '/' + attachment.fileName)
        if (StorageService.legacyAttachmentExists(path, attachment)) candidates.push(path)
      }
      const standard: string = StorageService.uriToPath(
        oldRootUri + '/' + STORAGE_DIR + '/' + attachment.id + '/' + attachment.fileName
      )
      if (StorageService.legacyAttachmentExists(standard, attachment)) candidates.push(standard)
      if (attachment.relativePath.length > 0) {
        const legacy: string = StorageService.uriToPath(oldRootUri + '/' + attachment.relativePath)
        if (StorageService.legacyAttachmentExists(legacy, attachment)) candidates.push(legacy)
      }
    }
    if (oldMode !== 'external') {
      candidates.push(context.filesDir + '/' + STORAGE_DIR + '/' + attachment.id + '/' + attachment.fileName)
      if (attachment.relativePath.length > 0) {
        candidates.push(context.filesDir + '/' + attachment.relativePath)
      }
    }

    for (let i: number = 0; i < candidates.length; i++) {
      try {
        if (fs.accessSync(candidates[i])) {
          const size: number = fs.statSync(candidates[i]).size
          if (size > 100 && (!(size < attachment.fileSize) || StorageService.hasPdfEnvelope(candidates[i]))) return candidates[i]
        }
      } catch (_e) {
        // Continue searching the fallback locations.
      }
    }
    return ''
  }

  // Providers limit each path component in bytes, not UTF-16 characters.
  // Leave room for the timestamp and retry counter. A compact, stable
  // sibling name still lets the rollback journal verify its exact owner.
  private static migrationTempBase(path: string, marker: string): string {
    const start: number = path.lastIndexOf('/') + 1
    const name: string = path.substring(start)
    if (name.length * 3 + marker.length + 20 <= 255) return path
    // Measure a conservative UTF-8 upper bound. Hash the original UTF-16
    // units so even a truncated surrogate cannot cause a URI encoding error.
    let length: number = 0
    const bytes: Uint8Array = new Uint8Array(name.length * 2)
    for (let i: number = 0; i < name.length; i++) {
      const code: number = name.charCodeAt(i)
      length += code < 128 ? 1 : (code < 2048 ? 2 : 3)
      bytes[2 * i] = code & 255
      bytes[2 * i + 1] = code >>> 8
    }
    if (length + marker.length + 20 <= 255) return path
    const hash: SyncHasher = Sha256Compat.createSyncHasher()
    hash.updateSync(bytes)
    return path.substring(0, start) + '.' + hash.digestHexSync()
  }

  private static uniqueMigrationPath(destinationPath: string, marker: string): string {
    const base: string = StorageService.migrationTempBase(destinationPath, marker)
    for (let i: number = 0; i < 100; i++) {
      const candidate: string = base + marker + Date.now().toString() + '-' + i.toString()
      try {
        if (!fs.accessSync(candidate)) return candidate
      } catch (_e) {
        return candidate
      }
    }
    throw new Error(ServiceMsg.format('ss_unique_temp_failed'))
  }

  // An older version could leave an interrupted write at the canonical
  // sandbox path while its source was offline. Move only a recorded,
  // matching prefix aside, retaining the original bytes for recovery.
  private static async preserveShortFallback(source: string, destination: string,
    expectedSize: number): Promise<boolean> {
    let reserved: string = ''
    try {
      const copy: fs.Stat = fs.lstatSync(destination)
      if (!copy.isFile() || copy.size >= expectedSize || !await DBHelper.retainedMigrationPath(destination, true)) {
        return false
      }
      const original: fs.Stat = fs.statSync(source)
      if (original.size <= copy.size || (copy.size > 0 &&
        !await StorageService.sameCleanupBytes(source, destination, copy.size, true))) return false
      const backup: string = StorageService.uniqueMigrationPath(destination, '.citeora-recovery-')
      await DBHelper.retainMigrationFallback(backup)
      reserved = backup
      if (!StorageService.sameCleanupFile(destination, copy) ||
        !StorageService.sameCleanupFile(source, original)) {
        throw new Error('Storage migration file changed')
      }
      fs.moveFileSync(destination, backup, 1)
      reserved = ''
      await DBHelper.releaseMigrationFallback(destination)
      return true
    } catch (e) {
      // Discard unused reservations only when the backup is certainly absent.
      if (reserved && !StorageService.attachmentPathExists(reserved, true)) {
        await DBHelper.releaseMigrationFallback(reserved)
      }
      throw e as Error
    }
  }

  // Keep failed writes off the canonical path. Installation mode 1
  // rejects a competing file created while the asynchronous copy ran.
  private static async stageNewMigrationFile(source: string, destination: string,
    snapshots: Map<string, fs.Stat>): Promise<void> {
    const temporary: string = StorageService.uniqueMigrationPath(destination, '.citeora-migrate-')
    try {
      await fs.copyFile(source, temporary)
      if (!await StorageService.freshCleanupDigest(source, temporary)) throw new Error('Incomplete staged PDF')
      if (StorageService.attachmentPathExists(destination, true)) throw new Error('Migration target already exists')
      fs.moveFileSync(temporary, destination, 1)
    } catch (e) {
      if ((e as BusinessError).code !== 13900015) {
        await StorageService.discardMigrationCopy(temporary, source, snapshots, true)
      }
      throw e as Error
    }
  }

  // A verified target may have become the only copy since the preflight.
  // Remove a failed short write only while the original is still intact.
  private static async discardMigrationCopy(path: string, source: string,
    snapshots: Map<string, fs.Stat>, temporary: boolean = false): Promise<boolean> {
    try {
      if (!StorageService.attachmentPathExists(path, true)) return true
      const original: fs.Stat | undefined = snapshots.get(source)
      const copy: fs.Stat = fs.statSync(path)
      const staged: fs.Stat | undefined = snapshots.get(path)
      if (original && path !== source && StorageService.sameCleanupFile(source, original) &&
        (!staged || StorageService.sameCleanupFile(path, staged)) &&
        ((temporary && copy.size < original.size &&
          (copy.size === 0 || await StorageService.sameCleanupBytes(source, path, copy.size, true))) ||
          (copy.size === original.size && await StorageService.sameCleanupBytes(source, path, original.size))) &&
        StorageService.sameCleanupFile(source, original) && StorageService.sameCleanupFile(path, copy)) {
        if (copy.size === original.size && copy.size > StorageService.cleanupBlockBytes) {
          if (await StorageService.retireLargeDuplicate(path, source, original, (): boolean => true)) return true
        } else return StorageService.removeFileIfExists(path)
      }
    } catch (_offline) {
      // A lookup denial cannot authorize deletion.
    }
    try {
      // A legacy target may have no attachment row after SQLite rolled
      // back. Keep the orphan sweep from dropping the remaining bytes.
      await DBHelper.retainMigrationFallback(path)
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'Failed to register migration fallback: ' + (e as Error).message)
    }
    return false
  }

  private static async rollbackMigrationFiles(
    createdPaths: Array<string>,
    replacements: Array<MigrationReplacement>,
    origins: Map<string, string>,
    snapshots: Map<string, fs.Stat>
  ): Promise<void> {
    for (let i: number = replacements.length - 1; i >= 0; i--) {
      try {
        const path: string = replacements[i].destinationPath
        if (fs.accessSync(replacements[i].backupPath) &&
          await StorageService.discardMigrationCopy(path, origins.get(path) ?? '', snapshots)) {
          fs.moveFileSync(replacements[i].backupPath, replacements[i].destinationPath, 1)
        }
      } catch (e) {
        hilog.error(DOMAIN, TAG,
          `Could not restore migration backup ${replacements[i].backupPath}: ${(e as Error).message}`)
      }
    }
    for (let i: number = createdPaths.length - 1; i >= 0; i--) {
      const path: string = createdPaths[i]
      await StorageService.discardMigrationCopy(path, origins.get(path) ?? '', snapshots)
    }
  }

  private static discardMigrationBackups(replacements: Array<MigrationReplacement>): void {
    for (let i: number = 0; i < replacements.length; i++) {
      if (!StorageService.removeFileIfExists(replacements[i].backupPath)) {
        hilog.warn(DOMAIN, TAG, `Could not remove migration backup ${replacements[i].backupPath}`)
      }
    }
  }

  /** Remove a wrapper only when it has no content; never traverse user data. */
  private static removeDirectoryIfEmpty(directoryPath: string): boolean {
    try {
      if (!fs.accessSync(directoryPath)) return true
      if (fs.listFileSync(directoryPath).length > 0) return false
      fs.rmdirSync(directoryPath)
      return !fs.accessSync(directoryPath)
    } catch (_e) {
      return false
    }
  }

  /** Remove one app-owned Storage tree. The selected root itself is untouched. */
  private static removeDirectoryTree(directoryPath: string, protectedPaths?: Set<string>): boolean {
    return StorageService.removeDirectoryTreeAtDepth(directoryPath, 0, protectedPaths)
  }

  private static removeDirectoryTreeAtDepth(directoryPath: string, depth: number, protectedPaths?: Set<string>): boolean {
    try {
      if (depth > 64) {
        hilog.warn(DOMAIN, TAG, `removeDirectoryTree refused excessive depth at ${directoryPath}`)
        return false
      }
      if (!fs.accessSync(directoryPath)) {
        return true
      }
      const rootStat: fs.Stat = fs.lstatSync(directoryPath)
      if (rootStat.isSymbolicLink()) {
        hilog.warn(DOMAIN, TAG, `removeDirectoryTree refused symbolic link ${directoryPath}`)
        return false
      }
      const entries: string[] = fs.listFileSync(directoryPath)
      for (let i: number = 0; i < entries.length; i++) {
        const entryPath: string = entries[i].startsWith(directoryPath) ? entries[i] : directoryPath + '/' + entries[i]
        const stat: fs.Stat = fs.lstatSync(entryPath)
        if (protectedPaths?.has(entryPath.toLowerCase()) && !stat.isDirectory()) continue
        if (stat.isSymbolicLink()) {
          hilog.warn(DOMAIN, TAG, `removeDirectoryTree refused linked entry ${entryPath}`)
          return false
        }
        if (stat.isDirectory()) {
          if (!StorageService.removeDirectoryTreeAtDepth(entryPath, depth + 1, protectedPaths)) {
            return false
          }
        } else {
          fs.unlinkSync(entryPath)
        }
      }
      if (protectedPaths && protectedPaths.size > 0 && fs.listFileSync(directoryPath).length > 0) return true
      fs.rmdirSync(directoryPath)
      return !fs.accessSync(directoryPath)
    } catch (e) {
      hilog.warn(DOMAIN, TAG, `removeDirectoryTree failed for ${directoryPath}: ${(e as Error).message}`)
      return false
    }
  }

  /** Remove only one known attachment file, then prune empty wrapper folders. */
  private static removeWrapperAttachment(
    rootPath: string,
    wrapperName: string,
    attachment: Attachment,
    reservedPaths: Set<string>
  ): boolean {
    if (!StorageService.isValidHexId(attachment.id) || attachment.fileName.length === 0 ||
      attachment.fileName.indexOf('/') >= 0 || attachment.fileName.indexOf('\\') >= 0) return false
    const wrapperRoot: string = rootPath + '/' + wrapperName
    const attachmentDir: string = wrapperRoot + '/' + attachment.id
    const reserved: Set<string> = StorageService.reservedMigrationNames(reservedPaths, attachmentDir)
    const attachmentPath: string = attachmentDir + '/' + attachment.fileName
    if (!reserved.has(attachment.fileName.toLowerCase()) && !StorageService.removeFileIfExists(attachmentPath)) return false
    // Compatibility: old download staging used original.pdf before the final
    // readable name was known. Delete that exact app-owned name only.
    if (attachment.fileName !== 'original.pdf' && !reserved.has('original.pdf') &&
      !StorageService.removeFileIfExists(attachmentDir + '/original.pdf')) return false
    StorageService.removeDirectoryIfEmpty(attachmentDir)
    StorageService.removeDirectoryIfEmpty(wrapperRoot)
    return true
  }

  /**
   * Remove only app-generated private storage directories that no longer have
   * a database owner. This repairs interrupted imports/deletions without ever
   * touching the user-selected library root or unrelated directory names.
   */
  static async cleanupOrphanedPrivateStorage(context: common.UIAbilityContext): Promise<number> {
    if (StorageService.pendingPurgeEdit) await StorageService.flushPurgeEdit()
    const revision: number = StorageService.locationRevision
    const allowedNames: Set<string> = new Set<string>()
    const attachmentPageSize: number = 200
    let attachmentAfterId: string = ''
    let attachmentPage: Array<Attachment> =
      await DBHelper.queryAllAttachmentsAfterId(attachmentAfterId, attachmentPageSize)
    while (attachmentPage.length > 0) {
      for (let i: number = 0; i < attachmentPage.length; i++) {
        allowedNames.add(attachmentPage[i].id)
        if (StorageService.isExternalStorage()) {
          const externalPath: string = StorageService.resolveExternalAttachmentPath(attachmentPage[i])
          if (externalPath.length > 0) {
            try {
              const externalSize: number = fs.statSync(externalPath).size
              if (externalSize > 0 &&
                (attachmentPage[i].fileSize <= 0 || externalSize === attachmentPage[i].fileSize)) {
                await StorageService.removePrivateAttachmentCopy(attachmentPage[i], context)
              }
            } catch (_e) {
              // Preserve the private fallback unless the external copy is verified.
            }
          }
        }
      }
      attachmentAfterId = attachmentPage[attachmentPage.length - 1].id
      attachmentPage = await DBHelper.queryAllAttachmentsAfterId(attachmentAfterId, attachmentPageSize)
      await StorageService.yieldToUi()
    }
    // A failed attachment registration can leave only the article's legacy
    // filePath. Keep its file through restart and while in the trash.
    const itemIds: Array<number> = await DBHelper.queryAllLiteratureItemIds()
    for (let i: number = 0; i < itemIds.length; i++) {
      allowedNames.add('item-' + itemIds[i].toString().padStart(8, '0'))
    }

    const storageDir: string = StorageService.getSandboxStorageDir(context)
    let removed: number = 0
    try {
      const pending: Map<string, string> = await DBHelper.pendingPrivatePurges()
      const names: Array<string> = fs.accessSync(storageDir) ? fs.listFileSync(storageDir) : []
      // Include interrupted releases even when their directory no longer exists.
      const scanned: Set<string> = new Set<string>()
      for (const id of pending.keys()) names.push(id)
      for (let i: number = 0; i < names.length; i++) {
        const name: string = names[i].startsWith(storageDir) ?
          names[i].substring(storageDir.length + 1) : names[i]
        if (scanned.has(name)) continue
        scanned.add(name)
        const isGeneratedName: boolean = /^[0-9a-fA-F]{8}$/.test(name) ||
          /^item-[0-9]{8}$/.test(name) || name.startsWith('temp_')
        if (!isGeneratedName || allowedNames.has(name) || StorageService.busyDirectories.has(name.toLowerCase())) continue
        // A pending or archived migration may be the only remaining copy.
        // Recheck the attachment row too in case it committed after paging.
        const unchanged: () => boolean = await DBHelper.migrationWriteGuard()
        const reservations: Set<string> = await DBHelper.migrationReservedPaths(name, 0, true)
        if (StorageService.reservedMigrationNames(reservations, storageDir + '/' + name).size > 0) continue
        const dir: string = storageDir + '/' + name
        if (/^[0-9a-fA-F]{8}$/.test(name)) {
          const guarded: boolean = await DBHelper.hasPrivatePurge(name)
          const owner: string = pending.get(name) ?? ''
          const receipt: string = guarded ? '' : await DBHelper.archiveHint('pdfVacated:' + name)
          const plan: string = guarded && owner ? await DBHelper.archiveHint('pdfCleanup:' + name + ':' + owner) : ''
          // An import may have released its lock and left a journal while
          // the database checks (or a previous directory) were in flight.
          if (StorageService.busyDirectories.has(name.toLowerCase()) ||
            StorageService.privateRollbackDirectories(context).has(name.toLowerCase())) continue
          if (guarded || receipt || pending.has(name)) {
            if (!owner || !unchanged() || StorageService.locationSwitch !== null ||
              revision !== StorageService.locationRevision) continue
            try {
              const clear: () => boolean = (): boolean => StorageService.confirmDirectoryAbsent(dir)
              if (!guarded) {
                if (receipt === owner && clear()) await DBHelper.finishPdfIntent('pdfVacated:' + name, owner)
              } else {
                const existed: boolean = !clear()
                if (plan) {
                  const current: () => boolean = (): boolean => unchanged() &&
                    !StorageService.busyDirectories.has(name.toLowerCase()) &&
                    StorageService.locationSwitch === null && revision === StorageService.locationRevision
                  if (!await StorageService.resumePrivatePurge(plan, name, owner, context, reservations, current) ||
                    !current()) continue
                }
                if (!StorageService.removePurgeMetadata(dir, Number(owner.split(':')[0]), reservations)) continue
                if (clear() && await DBHelper.releasePrivatePurge(name, owner, clear) && existed) removed++
              }
            } catch (_offline) {
              hilog.warn(DOMAIN, TAG, 'Deferred private attachment cleanup after storage failure')
            }
            continue
          }
        }
        if (!unchanged()) continue
        if (StorageService.locationSwitch !== null || revision !== StorageService.locationRevision) return removed
        if (name.startsWith('item-')) {
          if (StorageService.removePurgeMetadata(dir, Number(name.substring(5)), reservations) &&
            StorageService.confirmDirectoryAbsent(dir)) removed++
        } else if (StorageService.removeDirectoryTree(dir)) {
          removed++
        }
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, `cleanupOrphanedPrivateStorage failed: ${(e as Error).message}`)
    }
    if (removed > 0) {
      hilog.info(DOMAIN, TAG, `Removed ${removed} orphaned private storage directories`)
    }
    return removed
  }

  /**
   * Resolve file path using hexId — queries DB for the primary attachment.
   * Returns the file path string, or '' on failure.
   */
  static async resolvePathByHexId(hexId: string, context: common.UIAbilityContext): Promise<string> {
    const attachment: Attachment | null = await DBHelper.queryAttachmentById(hexId)
    if (attachment === null) {
      return ''
    }
    return StorageService.resolveAttachmentPath(attachment, context)
  }

  /**
   * Resolve file path for an item's primary PDF attachment.
   * Returns the file path string, or '' if no attachment found.
   */
  static async resolvePathByItemId(itemId: number, context: common.UIAbilityContext): Promise<string> {
    const attachment: Attachment | null = await DBHelper.queryPrimaryAttachment(itemId)
    if (attachment === null) {
      return ''
    }
    return StorageService.resolveAttachmentPath(attachment, context)
  }

  /**
   * Delete all files for an item's attachments from storage.
   * Called before deleting the item from DB.
   */
  static async deleteItemFiles(itemId: number, context: common.UIAbilityContext, afterPurge: boolean = false): Promise<boolean> {
    if (StorageService.isExternalStorage() && !StorageService.externalPermissionHealthy) {
      hilog.warn(DOMAIN, TAG, `deleteItemFiles refused while external permission is unavailable: ${itemId}`)
      return false
    }
    const attachments: Array<Attachment> = await DBHelper.queryAttachmentsByItemId(itemId)
    if (afterPurge && attachments.length) return false
    let success: boolean = true
    for (let i: number = 0; i < attachments.length; i++) {
      const attachment: Attachment = attachments[i]
      if (!await StorageService.deleteAttachmentFiles(attachment, context)) success = false
    }
    if (success && StorageService.isExternalStorage() &&
      !await StorageService.deleteManagedExternalItemDirectories(itemId, context)) success = false
    const metadataOnlyDir: string = context.filesDir + '/' + STORAGE_DIR +
      '/item-' + itemId.toString().padStart(8, '0')
    if (!StorageService.removePurgeMetadata(metadataOnlyDir, itemId, new Set<string>())) success = false
    return success
  }

  private static privateRollbackDirectories(context: common.UIAbilityContext): Set<string> {
    const protectedIds: Set<string> = new Set<string>()
    const directory: string = context.filesDir + '/.citeora-recovery'
    let entries: string[]
    try {
      entries = fs.listFileSync(directory)
    } catch (e) {
      if ((e as BusinessError).code === 13900002) return protectedIds
      throw e as Error
    }
    for (const entry of entries) {
      const name: string = entry.startsWith(directory + '/') ? entry.substring(directory.length + 1) : entry
      // Identify the private directory without parsing every journal. A
      // damaged or locked record must not stop cleanup of unrelated IDs.
      const match: RegExpMatchArray | null = name.match(/^\d+-[a-z0-9]*-([a-fA-F0-9]{8})\.(?:json(?:\.proof2?)?|pending)$/)
      if (match) protectedIds.add(match[1].toLowerCase())
    }
    return protectedIds
  }

  // A copy-only move can be retried safely only when both original files
  // and their directory still match the journal. Never delete the last PDF.
  private static removeHeldProviderCopy(intent: HeldFile, allowPublished: boolean = false): boolean {
    try {
      let path: string = intent.path
      const temporary: string = intent.temporary
      const directory: string = path.substring(0, path.lastIndexOf('/'))
      // A sync can publish the still-registered attachment and retire its
      // incoming file while the rollback copy is locked. Verify the new owner
      // and its bytes in that case. A missing source alone is never enough.
      if (allowPublished && path === intent.root + '/' + INCOMING_DIR + '/' + intent.row.id + '/' + intent.row.fileName &&
        !StorageService.attachmentPathExists(path, true)) {
        path = StorageService.findManagedExternalAttachmentPath(intent.row, true)
        if (!path.startsWith(intent.root + '/') || path === intent.path || path === temporary) return false
        const relative: string = path.substring(intent.root.length + 1, path.lastIndexOf('/'))
        if (!StorageService.matchesManagedAttachment(intent.root, relative, intent.row, true, true)) return false
      }
      const copy: fs.Stat = fs.statSync(temporary)
      const source: fs.Stat = fs.statSync(path)
      return fs.lstatSync(temporary).isFile() && fs.lstatSync(path).isFile() &&
        StorageService.purgeFileStamp(copy) === intent.copiedStamp &&
        (path !== intent.path || StorageService.purgeFileStamp(source) === intent.deferredStamp) &&
        (StorageService.ownsAttachmentDirectory(directory, intent.row) ||
          (intent.unpublished === true && StorageService.publicationDigest(directory, intent.row) === intent.digest)) &&
        StorageService.heldBytesMatch(path, source.size, intent.digest) &&
        StorageService.heldBytesMatch(temporary, copy.size, intent.digest) &&
        StorageService.sameCleanupFile(path, source) && StorageService.sameCleanupFile(temporary, copy) &&
        StorageService.unlinkImportFile(temporary)
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'Provider copy cleanup deferred: ' + (e as Error).message)
      return false
    }
  }

  // If a journal replacement and its retry both fail, the original intent
  // is still intact. Keep the newer proof separately until settlement.
  private static pendingHoldProofs: Map<string, string> = new Map<string, string>()

  private static writeHoldProof(journal: string, intent: HeldFile): boolean {
    const split: number = journal.lastIndexOf('/')
    intent.proofRevision = (intent.proofRevision ?? 0) + 1
    const content: string = JSON.stringify(intent)
    try {
      StorageService.publishMetadata(journal.substring(0, split), content, journal.substring(split + 1))
      if (fs.readTextSync(journal) !== content) return false
      StorageService.pendingHoldProofs.delete(journal)
      return true
    } catch (_unavailable) {
      return false
    }
  }

  private static saveHoldProofFallback(journal: string, intent: HeldFile): boolean {
    // A backup must identify its own journal if the main file goes missing.
    // Escaping non-ASCII text keeps byte counts and substring offsets equal.
    intent.proofJournal = journal
    const content: string = JSON.stringify(intent).replace(/[^\x00-\x7f]/g, (unit: string): string =>
      '\\u' + unit.charCodeAt(0).toString(16).padStart(4, '0'))
    // A provider may throw after a short write or lock only one name.
    // Retry one transient failure, then use the independent second slot.
    for (const suffix of ['.proof', '.proof', '.proof2']) {
      const path: string = journal + suffix
      try {
        const file: fs.File = fs.openSync(path,
          fs.OpenMode.WRITE_ONLY | fs.OpenMode.CREATE | fs.OpenMode.TRUNC | fs.OpenMode.NOFOLLOW)
        try {
          let offset: number = 0
          while (offset < content.length) {
            const n: number = fs.writeSync(file.fd, content.slice(offset))
            if (!Number.isSafeInteger(n) || n <= 0 || n > content.length - offset) break
            offset += n
          }
        } finally {
          fs.closeSync(file)
        }
        if (fs.readTextSync(path) === content) {
          StorageService.pendingHoldProofs.delete(journal)
          return true
        }
      } catch (_offline) {
        // Retry the next slot before relying on in-memory recovery.
      }
    }
    StorageService.pendingHoldProofs.set(journal, content)
    return false
  }

  private static loadHoldRecord(path: string, pending?: string): HeldFile | null {
    try {
      if (!pending && !fs.lstatSync(path).isFile()) return null
      const intent: HeldFile = JSON.parse(pending ?? fs.readTextSync(path)) as HeldFile
      if (!intent.row || !intent.root || !intent.path || !intent.temporary ||
        !/^[a-f0-9]{64}$/.test(intent.digest)) return null
      return intent
    } catch (_unavailable) {
      return null
    }
  }

  private static readHoldProof(journal: string): HeldFile {
    let latest: HeldFile | null = StorageService.loadHoldRecord(journal)
    const pending: string | undefined = StorageService.pendingHoldProofs.get(journal)
    for (const suffix of ['.proof', '.proof2', '']) {
      if (!suffix && !pending) continue
      const next: HeldFile | null = StorageService.loadHoldRecord(journal + suffix, suffix ? undefined : pending)
      if (!next || next.proofJournal !== journal || (next.proofRevision ?? 0) <= (latest?.proofRevision ?? 0)) continue
      if (latest && (next.temporary !== latest.temporary || next.path !== latest.path || next.root !== latest.root ||
        next.digest !== latest.digest || JSON.stringify(next.row) !== JSON.stringify(latest.row))) continue
      if (!suffix && !StorageService.writeHoldProof(journal, next)) StorageService.saveHoldProofFallback(journal, next)
      latest = next
    }
    if (!latest) throw new Error('No verified rollback proof available')
    return latest
  }

  private static finishHoldJournal(journal: string): boolean {
    for (const suffix of ['', '.proof', '.proof2']) {
      const path: string = journal + suffix
      if (StorageService.attachmentPathExists(path, true) && !StorageService.unlinkImportFile(path)) return false
    }
    StorageService.pendingHoldProofs.delete(journal)
    return true
  }

  // A SQLite rollback cannot undo a file move. Save the intent privately
  // before moving anything, then determine the outcome from the owning rows.
  private static removeOrHoldFile(path: string, row: Attachment, digest: string,
    context: common.UIAbilityContext, held?: Map<string, string>, unpublished: boolean = false): boolean {
    if (!held) {
      // An unpublished copy without an attachment row needs no journal.
      try {
        const stat: fs.Stat = fs.lstatSync(path)
        if (!stat.isFile() || !StorageService.heldBytesMatch(path, stat.size, digest)) return false
        const after: fs.Stat = fs.lstatSync(path)
        return after.isFile() && after.size === stat.size && after.ino === stat.ino &&
          StorageService.unlinkImportFile(path)
      } catch (_unavailable) {
        return false
      }
    }
    try {
      const directory: string = context.filesDir + '/.citeora-recovery'
      const root: string = StorageService.getActiveRootPath(context)
      const privateId: string = root === context.filesDir && StorageService.isValidHexId(row.id) ? '-' + row.id : ''
      const name: string = Date.now().toString() + '-' + Math.random().toString(36).slice(2) + privateId + '.json'
      const journal: string = directory + '/' + name
      const temporary: string = StorageService.uniqueMigrationPath(path, '.citeora-rollback-')
      const intent: HeldFile = { path: path, temporary: temporary, root: root, digest: digest, row: row, unpublished: unpublished }
      const before: fs.Stat = fs.statSync(path)
      if (!root || !path.startsWith(root + '/') || !/^[a-f0-9]{64}$/.test(digest) ||
        !fs.lstatSync(path).isFile() ||
        !StorageService.ensureDirectory(directory) || StorageService.attachmentPathExists(journal, true) ||
        StorageService.attachmentPathExists(temporary, true) ||
        !StorageService.publishMetadata(directory, JSON.stringify(intent), name) ||
        fs.readTextSync(journal) !== JSON.stringify(intent)) return false
      held.set(path, journal)
      StorageService.activeHolds.add(journal)
      if (!StorageService.sameCleanupFile(path, before)) return false
      try {
        fs.moveFileSync(path, temporary, 1)
      } catch (e) {
        const code: number = (e as BusinessError).code
        if (code === 13900015) {
          // The temporary name belongs to a competing writer.
          StorageService.unlinkImportFile(journal)
          held.delete(path)
          StorageService.activeHolds.delete(journal)
          return false
        }
        // Some providers complete the move before reporting failure.
        if (code !== 13900031 && code !== 13900016 && StorageService.attachmentPathExists(path, true) &&
          !StorageService.attachmentPathExists(temporary, true)) return false
      }
      const staged: boolean = StorageService.attachmentPathExists(temporary, true)
      if (!StorageService.attachmentPathExists(path, true)) {
        return staged && fs.lstatSync(temporary).isFile() && fs.statSync(temporary).size === before.size &&
          StorageService.heldBytesMatch(temporary, before.size, digest)
      }
      // A provider can ignore move or only copy the bytes. Keep the original
      // in place until the database commits, including across process exit.
      if (!fs.lstatSync(path).isFile() || !StorageService.sameCleanupFile(path, before)) return false
      intent.deferredStamp = StorageService.purgeFileStamp(before)
      if (staged) {
        const copy: fs.Stat = fs.statSync(temporary)
        if (!fs.lstatSync(temporary).isFile() || copy.size !== before.size) return false
        // Record both identities before unlink. A transient refusal (or a
        // restart here) must not leave an indistinguishable pair of files.
        intent.copiedStamp = StorageService.purgeFileStamp(copy)
        const recorded: boolean = StorageService.writeHoldProof(journal, intent)
        // Even if updating the journal failed, we still witnessed this copy.
        // Revalidate both files now, before losing that proof on restart.
        if (!StorageService.removeHeldProviderCopy(intent)) {
          if (!recorded && !StorageService.writeHoldProof(journal, intent)) {
            StorageService.saveHoldProofFallback(journal, intent)
          }
          return false
        }
        if (!recorded) return false
        intent.copiedStamp = undefined
      } else if (!StorageService.heldBytesMatch(path, before.size, digest)) return false
      if (!StorageService.sameCleanupFile(path, before)) return false
      return StorageService.writeHoldProof(journal, intent)
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'Cannot stage import rollback: ' + (e as Error).message)
      return false
    }
  }

  // A file open in an editor can change even after it was moved aside.
  // Do the last byte check and removal together, without an async gap.
  static unlinkVerifiedRepair(path: string, size: number, digest: string): void {
    try {
      const before: fs.Stat = fs.lstatSync(path)
      if (!before.isFile() || before.size !== size ||
        (size > 0 && !StorageService.heldBytesMatch(path, size, digest))) {
        throw new Error('Concurrent PDF edit retained at rollback path')
      }
      const after: fs.Stat = fs.lstatSync(path)
      if (after.ino !== before.ino || after.size !== size || after.mtime !== before.mtime ||
        after.ctime !== before.ctime || !after.isFile()) throw new Error('Rollback file changed')
      fs.unlinkSync(path)
    } catch (e) {
      throw new Error('Cannot remove staged PDF: ' + (e as Error).message)
    }
  }

  // Only used for a staged rollback. Do not yield after reading the final
  // block: a provider may not reflect a same-size write in its timestamps.
  private static heldBytesMatch(path: string, length: number, digest: string): boolean {
    return digest.length === 64 && StorageService.heldFileDigest(path, length) === digest
  }

  private static heldFileDigest(path: string, length: number, mode: string = '',
    witness: fs.File | null = null): string {
    const hash: SyncHasher = Sha256Compat.createSyncHasher()
    if (!StorageService.appendHeldBytes(hash, path, length, mode, witness)) return ''
    return hash.digestHexSync()
  }

  private static appendHeldBytes(hash: SyncHasher, path: string, length: number, mode: string,
    witness: fs.File | null = null, skip: number = 0): boolean {
    const measure: boolean = mode === 'measure'
    // Stream-only providers may not support lseek or full-window reads.
    // Inspect the same sequential bytes that will authorize removal.
    const trailer: PdfRevisionScanner | null = mode === 'partial' ? new PdfRevisionScanner() : null
    if (trailer) trailer.tailOnly = true
    let buffer: ArrayBuffer = new ArrayBuffer(Math.min(length, 256 * 1024))
    let file: fs.File | null = null
    try {
      file = witness ?? fs.openSync(path, measure ? fs.OpenMode.READ_ONLY | fs.OpenMode.NOFOLLOW : fs.OpenMode.READ_ONLY)
      let total: number = 0
      while (total < length) {
        // A short restore must match exactly this prefix of the complete PDF.
        if (mode === 'prefix' && length - total < buffer.byteLength) {
          // Bound allocations even on providers returning one byte per read.
          buffer = new ArrayBuffer(Math.min(length - total, Math.ceil(buffer.byteLength / 2)))
        }
        const count: number = measure ? StorageService.readPathPurgeBlock(file, buffer) : fs.readSync(file.fd, buffer)
        if (measure && count === 0) break
        // A valid shorter PDF and a failed prefix read need different
        // outcomes. Only the former proves there is another document.
        if (count <= 0 || count > buffer.byteLength || count > length - total) {
          if (trailer) throw new Error('Interrupted PDF prefix read')
          return false
        }
        const bytes: Uint8Array = new Uint8Array(buffer, 0, count)
        if (total + count > skip) hash.updateSync(total < skip ? bytes.subarray(skip - total) : bytes)
        if (trailer) trailer.consume(bytes, total)
        total += count
      }
      if (trailer) {
        trailer.endLine()
        if (trailer.ends.length > 0 && !trailer.incomplete()) return false
      }
      return true
    } catch (e) {
      throw new Error('Cannot verify staged PDF: ' + (e as Error).message)
    } finally {
      try {
        if (file && !witness) fs.closeSync(file.fd)
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'Staged PDF close failed: ' + (e as Error).message)
      }
    }
  }

  // An editor can change bytes that the provider already copied before
  // failing. Verify the old whole-file digest by streaming the incomplete
  // public prefix and the unchanged staged suffix, without requiring seek.
  private static previousRestorePrefix(intent: HeldFile, length: number, size: number): boolean {
    const digest: string = intent.restoreBeforeDigest ?? ''
    if (!digest || digest === intent.restoreDigest || size !== intent.restoreBeforeSize || length >= size) return false
    const hash: SyncHasher = Sha256Compat.createSyncHasher()
    return StorageService.appendHeldBytes(hash, intent.path, length, 'partial') &&
      StorageService.appendHeldBytes(hash, intent.temporary, size, '', null, length) && hash.digestHexSync() === digest
  }

  // The original name was vacant immediately before this no-replace move.
  // Capture its identity even if normal stat is temporarily unavailable.
  // Do not require another read of the edited PDF to persist the evidence.
  private static recordHeldRestore(journal: string, intent: HeldFile, source: fs.Stat,
    witness: fs.File | null): boolean {
    for (let read: number = 0; read < 2; read++) {
      try {
        const restored: fs.Stat = fs.statSync(intent.path)
        if (!StorageService.attachmentPathExists(intent.temporary, true)) return restored.size === source.size
        intent.restoreStamp = StorageService.purgeFileStamp(restored)
        break
      } catch (_unavailable) {
        if (read === 0) continue
        try {
          const direct: fs.Stat = fs.lstatSync(intent.path)
          if (!direct.isFile()) return false
          intent.restoreStamp = 'lstat:' + StorageService.purgeFileStamp(direct)
        } catch (_locked) {
          // If both metadata calls are locked, bind this exact output by
          // bytes. Still require ordinary file and owner checks on retry.
          // A premature EOF can look like a valid short move. Require
          // independent readers to agree before persisting that evidence.
          let observed: string = StorageService.heldFileDigest(intent.path, source.size, 'measure')
          const next: string = StorageService.heldFileDigest(intent.path, source.size, 'measure')
          if (!next) return false
          if (observed !== next) {
            observed = StorageService.heldFileDigest(intent.path, source.size, 'measure')
            if (observed !== next) return false
          }
          intent.restoreStamp = 'bytes:' + observed
        }
      }
    }
    // A locked descriptor cannot prove unchanged bytes, even when the
    // provider still reports the original (coarse) modification time.
    intent.restoreSourceStamp = StorageService.purgeFileStamp(source)
    intent.restoreDigestPending = true
    try {
      // Providers can block either metadata API independently. A failed
      // direct lookup still allows recording the identity through stat.
      // Restoration itself always requires an ordinary non-link file.
      let direct: fs.Stat | null = null
      try {
        direct = fs.lstatSync(intent.temporary)
        if (!direct.isFile()) return false
      } catch (_locked) {
        direct = null
      }
      let after: fs.Stat
      try {
        after = fs.statSync(intent.temporary)
      } catch (e) {
        if (!direct) throw e as Error
        after = direct
      }
      if (source.ino !== after.ino) return false
      intent.restoreSourceStamp = StorageService.purgeFileStamp(after)
      const digest: string = StorageService.heldFileDigest(intent.temporary, after.size, '', witness)
      if (digest && (StorageService.sameCleanupFile(intent.temporary, after) ||
        StorageService.purgeFileStamp(fs.lstatSync(intent.temporary)) === intent.restoreSourceStamp)) {
        intent.restoreDigest = digest
        intent.restoreDigestPending = false
      }
    } catch (_locked) {
      // Retry the digest only after rechecking the recorded file identity.
    }
    if (!StorageService.writeHoldProof(journal, intent) && !StorageService.writeHoldProof(journal, intent)) {
      StorageService.saveHoldProofFallback(journal, intent)
    }
    return true
  }

  private static attemptHeldRestore(journal: string, intent: HeldFile, source: fs.Stat): boolean {
    let witness: fs.File | null = null
    const initial: boolean = !intent.restoreSourceStamp
    let recorded: boolean = false
    try {
      intent.restoreBeforeDigest = intent.restoreDigest
      intent.restoreBeforeSize = source.size
      for (let attempt: number = 0; attempt < 2; attempt++) {
        // A retry can follow a blocking backup, unlink or handle close.
        // Finish its digest read before opening the witness. Some providers
        // allow only one open descriptor for the staged file.
        if (!fs.lstatSync(intent.temporary).isFile() ||
          ((attempt > 0 || intent.restoreStamp) &&
            !StorageService.heldBytesMatch(intent.temporary, source.size, intent.restoreDigest ?? ''))) return false
        if (attempt === 0) {
          try {
            witness = fs.openSync(intent.temporary, fs.OpenMode.READ_ONLY)
          } catch (_busy) {
            // A path-only provider may still complete a no-replace move.
          }
        }
        if (!StorageService.sameCleanupFile(intent.temporary, source)) return false
        try {
          fs.moveFileSync(intent.temporary, intent.path, 1)
          break
        } catch (e) {
          if ((e as BusinessError).code === 13900015) return false
          if (!witness || StorageService.attachmentPathExists(intent.path, true)) break
          // Retry without the witness if the open descriptor prevented moving.
          fs.closeSync(witness.fd)
          witness = null
        }
      }
      recorded = StorageService.recordHeldRestore(journal, intent, source, witness)
      return recorded
    } catch (_unavailable) {
      return false
    } finally {
      try {
        if (witness) fs.closeSync(witness.fd)
      } catch (_ignored) {
        hilog.warn(DOMAIN, TAG, 'Cannot close rollback witness')
      }
      // A silent failure, collision or refusal to open a witness can leave
      // no destination to journal. Preserve the original source identity
      // on every failed exit so a restart cannot adopt a replacement.
      if (initial && !recorded) {
        intent.restoreSourceStamp = StorageService.purgeFileStamp(source)
        intent.restoreDigest = intent.restoreBeforeDigest
        intent.restoreDigestPending = false
        if (!StorageService.writeHoldProof(journal, intent)) StorageService.saveHoldProofFallback(journal, intent)
      }
    }
  }

  // If the provider copied the old version before an in-place edit, keep
  // that complete revision intact under a separate recovery name. Never
  // move a public file that differs from the verified pre-move bytes.
  private static keepPreviousRestore(journal: string, intent: HeldFile, restored: fs.Stat): boolean {
    const digest: string = intent.restoreBeforeDigest ?? ''
    if (!digest || digest === intent.restoreDigest || restored.size !== intent.restoreBeforeSize) return false
    const path: string = intent.path
    try {
      // The validated temporary name already has a unique token in the
      // journal. Reuse it across restarts if copying succeeded but removing
      // the public name failed. A changed backup must never be overwritten.
      const marker: string = '.citeora-rollback-'
      const token: string = intent.temporary.slice(intent.temporary.lastIndexOf(marker) + marker.length)
      const backup: string = StorageService.migrationTempBase(path, '.citeora-recovery-') + '.citeora-recovery-' + token
      if (!StorageService.heldBytesMatch(path, restored.size, digest) ||
        !StorageService.sameCleanupFile(path, restored)) return false
      let create: boolean = !StorageService.attachmentPathExists(backup, true)
      if (!create && intent.restoreShortBackupStamp) {
        const fragment: fs.Stat = fs.statSync(backup)
        if (fragment.size < restored.size) {
          // Remove only an interrupted copy we actually observed creating.
          // A complete earlier PDF revision can also be a matching prefix.
          if (!fs.lstatSync(backup).isFile() ||
            StorageService.purgeFileStamp(fragment) !== intent.restoreShortBackupStamp) return false
          const prefix: string = StorageService.heldFileDigest(path, fragment.size, 'prefix')
          if (!prefix || StorageService.heldFileDigest(backup, fragment.size, 'partial') !== prefix ||
            !StorageService.sameCleanupFile(path, restored) || !StorageService.sameCleanupFile(backup, fragment) ||
            !StorageService.unlinkImportFile(backup)) return false
          create = true
        }
      }
      if (create) {
        try {
          fs.moveFileSync(path, backup, 1)
        } catch (e) {
          if ((e as BusinessError).code === 13900015) return false
        }
      }
      let copy: fs.Stat
      try {
        copy = fs.statSync(backup)
      } catch (_locked) {
        copy = fs.lstatSync(backup)
        if (!copy.isFile()) return false
      }
      // Preserve the observed stamp even if the second metadata API is
      // blocked. Retry must verify the ordinary file and its exact prefix.
      if (create && copy.size < restored.size) {
        intent.restoreShortBackupStamp = StorageService.purgeFileStamp(copy)
        if (!StorageService.writeHoldProof(journal, intent)) StorageService.saveHoldProofFallback(journal, intent)
        return false
      }
      if (!fs.lstatSync(backup).isFile() || copy.size !== restored.size ||
        !StorageService.heldBytesMatch(backup, copy.size, digest)) return false
      if (!StorageService.attachmentPathExists(path, true)) return true
      return StorageService.heldBytesMatch(path, restored.size, digest) &&
        StorageService.sameCleanupFile(path, restored) && StorageService.sameCleanupFile(backup, copy) &&
        StorageService.unlinkImportFile(path)
    } catch (_offline) {
      return false
    }
  }

  // Never infer ownership from a matching prefix or two names alone.
  private static restoreHeldFile(journal: string, intent: HeldFile, directory: string): boolean {
    const path: string = intent.path
    const temporary: string = intent.temporary
    try {
      let source: fs.Stat = fs.statSync(temporary)
      let stamp: string = StorageService.purgeFileStamp(source)
      if (intent.restoreSourceStamp && intent.restoreSourceStamp !== stamp) return false
      for (let attempt: number = 0; attempt < 2; attempt++) {
        if (!StorageService.attachmentPathExists(path, true)) {
          if (!StorageService.attemptHeldRestore(journal, intent, source)) return false
          if (!StorageService.attachmentPathExists(temporary, true)) {
            return fs.lstatSync(path).isFile() && fs.statSync(path).size === source.size
          }
          source = fs.statSync(temporary)
          stamp = StorageService.purgeFileStamp(source)
        }
        const restored: fs.Stat = fs.statSync(path)
        if (!fs.lstatSync(path).isFile() || !fs.lstatSync(temporary).isFile() ||
          !StorageService.sameCleanupFile(temporary, source)) return false
        let restoredStamp: string = StorageService.purgeFileStamp(restored)
        if (intent.restoreStamp?.startsWith('lstat:')) {
          restoredStamp = 'lstat:' + StorageService.purgeFileStamp(fs.lstatSync(path))
        } else if (intent.restoreStamp?.startsWith('bytes:')) {
          restoredStamp = 'bytes:' + StorageService.heldFileDigest(path, restored.size)
        }
        if (intent.restoreStamp !== restoredStamp ||
          intent.restoreSourceStamp !== stamp || !intent.restoreDigest ||
          (!StorageService.ownsAttachmentDirectory(directory, intent.row) &&
            !(intent.unpublished && StorageService.publicationDigest(directory, intent.row) === intent.digest))) return false
        // Read the file we intend to unlink last, even on providers whose
        // timestamps do not reflect a same-size edit.
        const complete: boolean = restored.size === source.size &&
          StorageService.heldBytesMatch(path, restored.size, intent.restoreDigest)
        for (let read: number = 0; read < 2; read++) {
          try {
            if (!StorageService.heldBytesMatch(temporary, source.size, intent.restoreDigest)) return false
            break
          } catch (_locked) {
            if (read > 0) return false
          }
        }
        if (!complete) {
          if (attempt === 0 && StorageService.keepPreviousRestore(journal, intent, restored)) continue
          if (restored.size >= source.size) return false
          // A complete earlier revision can also be a matching prefix.
          const expected: string = StorageService.heldFileDigest(temporary, restored.size, 'prefix')
          const partial: string = StorageService.heldFileDigest(path, restored.size, 'partial')
          if (!expected || !partial) return false
          if (partial !== expected && (!StorageService.previousRestorePrefix(intent, restored.size, source.size) ||
            !StorageService.heldBytesMatch(path, restored.size, partial))) return false
        }
        if (!StorageService.sameCleanupFile(path, restored) || !StorageService.sameCleanupFile(temporary, source)) return false
        if (complete) return StorageService.unlinkImportFile(temporary)
        // Limit immediate retries. If storage is still full the next sync
        // can recheck the recorded prefix without trusting a replacement.
        if (attempt > 0 || !StorageService.unlinkImportFile(path)) return false
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'Staged PDF restore deferred: ' + (e as Error).message)
    }
    return false
  }

  private static async finishCommittedHold(journal: string, intent: HeldFile, directory: string): Promise<boolean> {
    try {
      let retained: boolean = false
      if (journal.startsWith(intent.root + '/.citeora-recovery/') &&
        directory === intent.root + '/' + STORAGE_DIR + '/' + intent.row.id &&
        StorageService.attachmentPathExists(directory, true)) {
        if (!fs.lstatSync(directory).isDirectory()) return false
        for (const entry of fs.listFileSync(directory)) {
          const path: string = entry.startsWith(directory + '/') ? entry : directory + '/' + entry
          if (path === directory + '/' + METADATA_FILE) continue
          // The database row is gone. Keep restored edits and new arrivals
          // across startup sweeps before giving up the journal's protection.
          await DBHelper.retainMigrationFallback(path)
          retained = true
        }
      }
      return StorageService.finishHoldJournal(journal) && !retained
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'Rollback reservation deferred: ' + (e as Error).message)
      return false
    }
  }

  private static async settleHeldFile(journal: string, root: string, committed?: boolean): Promise<boolean> {
    try {
      const intent: HeldFile = StorageService.readHoldProof(journal)
      if (intent.root !== root) return committed === undefined
      const path: string = intent.path
      const temporary: string = intent.temporary
      const directory: string = path.substring(0, path.lastIndexOf('/'))
      // Accept outstanding journals created before compact names were used.
      const base: string = temporary.startsWith(path + '.citeora-rollback-') ? path :
        StorageService.migrationTempBase(path, '.citeora-rollback-')
      if (!root || !path.startsWith(root + '/') || !StorageService.isSafeManagedRelativePath(path.slice(root.length + 1)) ||
        !temporary.startsWith(base + '.citeora-rollback-') || !/^\.citeora-rollback-\d+-\d+$/.test(temporary.slice(base.length)) ||
        path !== directory + '/' + intent.row.fileName) return false
      if (committed === undefined) {
        const rows: Attachment[] = await DBHelper.queryAttachmentsByItemId(intent.row.itemId, true)
        const owner: Attachment | undefined = rows.find((a: Attachment): boolean => a.id === intent.row.id)
        committed = !owner
        if (owner && (owner.fileName !== intent.row.fileName || owner.relativePath !== intent.row.relativePath ||
          owner.createdTime !== intent.row.createdTime)) return false
      }
      if (intent.deferredStamp) {
        if (intent.copiedStamp && StorageService.attachmentPathExists(temporary, true) &&
          !StorageService.removeHeldProviderCopy(intent, !committed)) return false
        if (!committed) return StorageService.finishHoldJournal(journal)
        if (await DBHelper.queryAttachmentById(intent.row.id, true)) return false
        if (StorageService.attachmentPathExists(path, true)) {
          const original: fs.Stat = fs.statSync(path)
          if (!fs.lstatSync(path).isFile() ||
            (!StorageService.ownsAttachmentDirectory(directory, intent.row) &&
              !(intent.unpublished && StorageService.publicationDigest(directory, intent.row) === intent.digest))) return false
          if (StorageService.purgeFileStamp(original) !== intent.deferredStamp ||
            !StorageService.heldBytesMatch(path, original.size, intent.digest)) {
            if (journal.startsWith(root + '/.citeora-recovery/')) {
              await StorageService.finishCommittedHold(journal, intent, directory)
            }
            return false
          }
          if (!StorageService.sameCleanupFile(path, original) || !StorageService.unlinkImportFile(path)) return false
          StorageService.removeDirectoryIfEmpty(directory)
        }
        return await StorageService.finishCommittedHold(journal, intent, directory)
      }
      if (!StorageService.attachmentPathExists(temporary, true)) {
        if (committed && journal.startsWith(root + '/.citeora-recovery/')) {
          return await StorageService.finishCommittedHold(journal, intent, directory)
        }
        // A missing staged file cannot establish that the public name was removed.
        if (StorageService.attachmentPathExists(path, true) === committed) return false
        return StorageService.finishHoldJournal(journal)
      }
      const before: fs.Stat = fs.lstatSync(temporary)
      if (!before.isFile()) return false
      // An editor may have updated the staged PDF. Bind restoration to
      // those bytes before the move can leave the staged name locked.
      const stagedDigest: string = await StorageService.sha256File(temporary, true)
      const changed: boolean = committed && (stagedDigest !== intent.digest ||
        !StorageService.heldBytesMatch(temporary, before.size, intent.digest))
      const after: fs.Stat = fs.lstatSync(temporary)
      if (!after.isFile() || after.size !== before.size || after.ino !== before.ino ||
        after.mtime !== before.mtime || after.ctime !== before.ctime ||
        fs.lstatSync(directory).isSymbolicLink()) return false
      if (!StorageService.ownsAttachmentDirectory(directory, intent.row) &&
        !(intent.unpublished && StorageService.publicationDigest(directory, intent.row) === intent.digest)) return false
      if (!committed || changed) {
        if (intent.restoreDigestPending) {
          if (intent.restoreSourceStamp !== StorageService.purgeFileStamp(fs.statSync(temporary))) return false
          intent.restoreDigestPending = false
          intent.restoreDigest = stagedDigest
          if (!StorageService.writeHoldProof(journal, intent)) StorageService.saveHoldProofFallback(journal, intent)
        } else if (intent.restoreDigest && intent.restoreDigest !== stagedDigest) return false
        intent.restoreDigest = stagedDigest
        if (!StorageService.restoreHeldFile(journal, intent, directory)) return false
      } else {
        if (!StorageService.unlinkImportFile(temporary)) return false
        StorageService.removeDirectoryIfEmpty(directory)
      }
      if (!committed) return StorageService.finishHoldJournal(journal)
      return await StorageService.finishCommittedHold(journal, intent, directory) && !changed
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'Import rollback deferred: ' + (e as Error).message)
      return false
    }
  }

  static async finishHeldFiles(held: Map<string, string>, committed: boolean | undefined,
    context: common.UIAbilityContext): Promise<boolean> {
    let ok: boolean = true
    const journals: string[] = Array.from(held.values())
    for (let i: number = 0; i < journals.length; i++) {
      try {
        if (!await StorageService.settleHeldFile(journals[i], StorageService.getActiveRootPath(context), committed)) ok = false
      } catch (_busy) {
        ok = false
      } finally {
        StorageService.activeHolds.delete(journals[i])
      }
    }
    return ok
  }

  private static async recoverHeldFiles(context: common.UIAbilityContext, root: string): Promise<boolean> {
    const seen: Set<string> = new Set<string>()
    const directory: string = context.filesDir + '/.citeora-recovery'
    let names: string[]
    try {
      if (!StorageService.attachmentPathExists(directory, true)) return true
      names = fs.listFileSync(directory)
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'Cannot read rollback journal: ' + (e as Error).message)
      return false
    }
    let ok: boolean = true
    for (let i: number = 0; i < names.length; i++) {
      const entry: string = names[i].startsWith(directory + '/') ? names[i].substring(directory.length + 1) : names[i]
      const name: string = entry.replace(/\.json\.proof2?$/, '.json')
      const journal: string = directory + '/' + name
      if (seen.has(journal) || StorageService.activeHolds.has(journal)) continue
      seen.add(journal)
      try {
        if (/^\d+-[a-z0-9]*-[a-fA-F0-9]{8}\.pending$/.test(name)) {
          if (!await StorageService.recoverImportMarker(journal, context)) ok = false
        } else if (/^\d+-[a-z0-9]*(?:-[a-fA-F0-9]{8})?\.json$/.test(name) &&
          !await StorageService.settleHeldFile(journal, root)) ok = false
      } catch (_busy) {
        ok = false
      }
    }
    return ok
  }

  static privatePurgeClear(attachment: Attachment, context: common.UIAbilityContext, reservedPaths: Set<string>): boolean {
    try {
      const dir: string = context.filesDir + '/' + STORAGE_DIR + '/' + attachment.id
      if (!StorageService.attachmentPathExists(dir, true)) return true
      if (!fs.lstatSync(dir).isDirectory()) return false
      const reserved: Set<string> = StorageService.reservedMigrationNames(reservedPaths, dir, true)
      for (const entry of fs.listFileSync(dir)) {
        const name: string = entry.slice(entry.lastIndexOf('/') + 1)
        if (!StorageService.reservedPrivateName(reserved, name)) return false
      }
      return true
    } catch (_offline) {
      return false
    }
  }

  private static confirmDirectoryAbsent(directory: string): boolean {
    try {
      return !StorageService.attachmentPathExists(directory, true)
    } catch (_offline) {
      return false
    }
  }

  // Rename advances ctime. Ignore only that field on the exact isolation
  // name committed before the move, never on a public replacement.
  private static async retirePurgeIsolation(original: string, isolated: string, stamp: string,
    digest: string, reserved: Set<string>, current: () => boolean): Promise<boolean> {
    const base: string = StorageService.migrationTempBase(original, '.citeora-recovery-')
    if (!isolated.startsWith(base) || !/^\.citeora-recovery-\d+-\d{1,2}$/.test(isolated.slice(base.length))) return false
    if (StorageService.pendingPurgeEdit?.path === original) return false
    if (!StorageService.attachmentPathExists(isolated, true)) return true
    const parent: string = original.slice(0, original.lastIndexOf('/'))
    const names: Set<string> = StorageService.reservedMigrationNames(reserved, parent)
    if (names.has(isolated.slice(parent.length + 1).toLowerCase()) ||
      names.has(original.slice(parent.length + 1).toLowerCase())) return false
    const fields: string[] = stamp.split(':')
    if (fields.length !== 6 || !current()) return false
    try {
      const withReserve: boolean = fs.lstatSync(isolated).isDirectory()
      if (!withReserve && Number(fields[1]) > StorageService.maxPathOnlyCleanupBytes) return false
      const detached: string = withReserve ? isolated + '/detached.pdf' : isolated
      const copies: string[] = withReserve ? [detached, isolated + '/reserve.pdf'] : [detached]
      for (const path of copies) {
        if (!StorageService.attachmentPathExists(path, true)) continue
        if (!fs.lstatSync(path).isFile()) return false
        const before: fs.Stat = fs.statSync(path)
        if (!before.ino) return false
        if (path === detached) {
          if (String(before.ino) !== fields[0] || String(before.size) !== fields[1] ||
            String(before.mtime) !== fields[4] || String(before.mtimeNs) !== fields[5] ||
            StorageService.attachmentPathExists(original, true)) return false
          if (withReserve) {
            if (await StorageService.finalCleanupHash(path) !== digest || !current() ||
              !StorageService.sameCleanupFile(path, before)) return false
            const reader: fs.File = fs.openSync(path, fs.OpenMode.READ_ONLY)
            try {
              if (typeof reader.tryLock === 'function') reader.tryLock(false)
              if (!StorageService.sameCleanupFile(reader.fd, before)) return false
              if (StorageService.attachmentPathExists(isolated + '/reserve.pdf', true)) {
                // Replay the same post-unlink descriptor checks as the first attempt.
                if (!await StorageService.purgeHeldCopy(original, reader, digest, current, isolated, before)) return false
              } else if (!await StorageService.retireBoundedReader(original, isolated, reader, before, digest,
                current, true)) return false
            } finally {
              fs.closeSync(reader)
              if (StorageService.pendingPurgeEdit) await StorageService.flushPurgeEdit()
            }
            continue
          }
          if (typeof fs.mkdirSync === 'function' && typeof fs.copyFile === 'function') {
            let reader: fs.File | undefined = fs.openSync(path, fs.OpenMode.READ_ONLY)
            try {
              if (StorageService.sameCleanupFile(reader.fd, before)) {
                if (typeof reader.tryLock === 'function') reader.tryLock(false)
                const replace: (next: fs.File | undefined) => void = (next: fs.File | undefined): void => { reader = next }
                if (!await StorageService.retireBoundedReader(original, isolated, reader, before, digest,
                  current, true, true, !StorageService.canReadPurgePosition(reader), replace)) return false
                continue
              }
            } finally {
              if (reader) fs.closeSync(reader)
              if (StorageService.pendingPurgeEdit) await StorageService.flushPurgeEdit()
            }
          }
          try {
            if (!await StorageService.retirePathPurgeReader(original, path, before, digest, current)) return false
          } finally {
            if (StorageService.pendingPurgeEdit) await StorageService.flushPurgeEdit()
          }
          continue
        } else if (before.size < Number(fields[1])) {
          // Interrupted reserve creation precedes the move. Only discard
          // a matching prefix while the complete, selected original exists.
          if (!fs.lstatSync(original).isFile() || StorageService.purgeFileStamp(fs.statSync(original)) !== stamp ||
            await StorageService.finalCleanupHash(original) !== digest ||
            (before.size > 0 && !await StorageService.readCleanupBytes(original, path, before.size)) ||
            StorageService.purgeFileStamp(fs.statSync(original)) !== stamp) return false
        } else if (String(before.size) !== fields[1] ||
          await StorageService.finalCleanupHash(path) !== digest) return false
        if (!current() || !StorageService.sameCleanupFile(path, before) ||
          !StorageService.unlinkImportFile(path)) return false
      }
      if (withReserve) StorageService.removeDirectoryIfEmpty(isolated)
      return !StorageService.attachmentPathExists(isolated, true)
    } catch (_offline) {
      return false
    }
  }

  // Only retry the exact snapshot committed with the original deletion.
  // New registrations, imports, file edits or a changed storage root veto it.
  private static async resumePrivatePurge(json: string, id: string, owner: string,
    context: common.UIAbilityContext, reserved: Set<string>, current: () => boolean): Promise<boolean> {
    const plan: PurgePlan = JSON.parse(json) as PurgePlan
    const row: Attachment = plan.row
    if (row.id !== id || row.itemId !== Number(owner.split(':')[0]) ||
      !row.fileName || row.fileName === '.' || row.fileName === '..' || /[\\/]/.test(row.fileName) ||
      await DBHelper.queryAttachmentById(id, true) || !current()) return false
    const proofs: Map<string, string> = new Map<string, string>()
    for (const proof of plan.proofs) proofs.set(proof.key, proof.value)
    const uri: string | undefined = proofs.get('root:' + id)
    if (uri === undefined || !/^[0-9a-f]{64}$/.test(proofs.get(id) ?? '')) return false
    const directory: string = context.filesDir + '/' + STORAGE_DIR + '/' + id
    if (uri && (!StorageService.isExternalStorage() || !StorageService.externalPermissionHealthy ||
      StorageService.normalizeFolderUri(PreferencesUtil.getStorageUri()) !== uri)) return false
    const path: string = (uri ? StorageService.uriToPath(uri) + '/' + TRASH_DIR + '/' + id : directory) +
      '/' + row.fileName
    // The provider may have disconnected after a successful move and
    // before the first lookup of the isolated name. Never forget that copy.
    for (const proof of plan.proofs) {
      if (!proof.key.startsWith('isolate:')) continue
      const original: string = proof.key.slice(8)
      if (!await StorageService.resumePurgeEdit(original, proof.value, current) || !current()) return false
      if (!await StorageService.retirePurgeIsolation(original, proof.value, proofs.get('file:' + original) ?? '',
        proofs.get(id) ?? '', reserved, current) || !current()) return false
    }
    if (StorageService.attachmentPathExists(path, true)) {
      try {
        if (proofs.get('file:' + path) !== StorageService.purgeFileStamp(fs.statSync(path))) return false
      } catch (_unavailable) {
        return false
      }
      return StorageService.deleteAttachmentFiles(row, context, '', undefined, proofs, owner, current)
    }
    // The reference is removed last. A missing reference is never proof
    // that any other PDF still at a recorded path can safely be unlinked.
    for (const proof of plan.proofs) {
      if (proof.key.startsWith('file:') && StorageService.attachmentPathExists(proof.key.slice(5), true)) return false
    }
    return StorageService.removePendingPurgeMarkers(directory, row, reserved, proofs)
  }

  private static removePendingPurgeMarkers(directory: string, row: Attachment, reserved: Set<string>,
    proofs: Map<string, string>): boolean {
    if (proofs.get('markers:' + row.id) !== directory) return true
    const names: Set<string> = StorageService.reservedMigrationNames(reserved, directory, true)
    for (let attempt: number = 0; attempt < 2; attempt++) {
      try {
        if (!StorageService.attachmentPathExists(directory, true)) return true
        if (!fs.lstatSync(directory).isDirectory()) return false
        let complete: boolean = true
        for (const entry of fs.listFileSync(directory)) {
          const name: string = entry.slice(entry.lastIndexOf('/') + 1)
          if (!StorageService.pendingMetadataName(name) || StorageService.reservedPrivateName(names, name)) continue
          const path: string = directory + '/' + name
          const identity: string | undefined = proofs.get('pending:' + path)
          // Skip unknown fragments here. removePurgeMetadata separately
          // checks every remaining name before retiring the master marker.
          if (!identity) continue
          if (identity !== StorageService.pendingMetadataIdentity(path, row)) return false
          if (!StorageService.unlinkImportFile(path)) complete = false
        }
        if (complete) return true
      } catch (_offline) {
        // Recheck identity before retrying an interrupted operation.
      }
    }
    return false
  }

  // This directory may now belong to a different writer. Remove only an
  // unchanged marker of the deleted item, never a PDF or a whole subtree.
  private static removePurgeMetadata(directory: string, itemId: number, reservedPaths: Set<string>): boolean {
    const metadata: string = directory + '/' + METADATA_FILE
    const reserved: Set<string> = StorageService.reservedMigrationNames(reservedPaths, directory, true)
    const folder: string = directory.substring(directory.lastIndexOf('/') + 1)
    const itemOnly: boolean = folder === 'item-' + itemId.toString().padStart(8, '0')
    for (let attempt: number = 0; attempt < 2; attempt++) {
      try {
        if (!StorageService.attachmentPathExists(directory, true)) return true
        if (!fs.lstatSync(directory).isDirectory()) return false
        let unidentified: boolean = false
        for (const entry of fs.listFileSync(directory)) {
          const name: string = entry.slice(entry.lastIndexOf('/') + 1)
          if (name === METADATA_FILE || StorageService.reservedPrivateName(reserved, name)) continue
          if (!StorageService.pendingMetadataName(name)) return false
          const path: string = directory + '/' + name
          if (!fs.lstatSync(path).isFile()) return false
          const before: fs.Stat = fs.statSync(path)
          const record: ItemMetadataFile | null = StorageService.readPendingMetadata(path, fs.readTextSync(path))
          if (!record) {
            // Keep an unidentifiable fragment and the guard. Its presence
            // must not retain a verified master containing private notes.
            unidentified = true
            continue
          }
          if (!itemOnly || record.schemaVersion !== 1 || record.itemKey !== folder ||
            record.item?.id !== itemId || record.attachment || record.attachments?.length > 0 ||
            !StorageService.sameCleanupFile(path, before)) return false
          if (!StorageService.unlinkImportFile(path)) throw new Error('Pending metadata still present')
        }
        if (!StorageService.reservedPrivateName(reserved, METADATA_FILE) &&
          StorageService.attachmentPathExists(metadata, true)) {
          if (!fs.lstatSync(metadata).isFile()) return false
          const before: fs.Stat = fs.statSync(metadata)
          const record: ItemMetadataFile = JSON.parse(fs.readTextSync(metadata)) as ItemMetadataFile
          if (record.item?.id !== itemId || (record.itemKey && record.itemKey !== folder) ||
            (record.attachment && (record.attachment.id !== folder || record.attachment.itemId !== itemId)) ||
            (record.attachments?.length > 0 && !record.attachments.some((file: Attachment): boolean =>
              file.id === folder && file.itemId === itemId)) || !fs.lstatSync(metadata).isFile() ||
            !StorageService.sameCleanupFile(metadata, before)) return false
          fs.unlinkSync(metadata)
          if (StorageService.attachmentPathExists(metadata, true)) {
            if (!StorageService.sameCleanupFile(metadata, before)) return false
            continue
          }
        }
        if (unidentified) return false
        StorageService.removeDirectoryIfEmpty(directory)
        return true
      } catch (_offline) {
        // A provider can fail once. Revalidate the directory on each retry.
      }
    }
    return false
  }

  static async resumeImportFiles(context: common.UIAbilityContext): Promise<void> {
    // An immediate retry must see the outcome of the previous attempt before
    // it chooses an ID, looks for an existing file or deduplicates its bytes.
    await StorageService.recoverHeldFiles(context, StorageService.getActiveRootPath(context))
  }

  // Reserve the private directory on disk before publishing even the first
  // byte. Until the final file is known, recovery must retain every arrival.
  static beginImportFile(id: string, fileName: string, itemId: number, digest: string,
    context: common.UIAbilityContext): string | null {
    if (StorageService.isExternalStorage()) return ''
    if (!StorageService.isValidHexId(id) || !/^[a-f0-9]{64}$/.test(digest)) return null
    const row: Attachment = new Attachment()
    row.id = id
    row.fileName = fileName
    row.itemId = itemId
    row.relativePath = STORAGE_DIR + '/' + id + '/' + fileName
    const intent: PendingImport = { row: row, digest: digest, stamp: 'unpublished' }
    const text: string = JSON.stringify(intent)
    const directory: string = context.filesDir + '/.citeora-recovery'
    const name: string = Date.now().toString() + '-' + Math.random().toString(36).slice(2) + '-' + id + '.pending'
    const journal: string = directory + '/' + name
    try {
      if (!StorageService.ensureDirectory(directory) || StorageService.attachmentPathExists(journal, true) ||
        !StorageService.publishMetadata(directory, text, name) || fs.readTextSync(journal) !== text) return null
      StorageService.activeHolds.add(journal)
      return journal
    } catch (_offline) {
      return null
    }
  }

  static finishImportFile(journal: string, keep: boolean): void {
    if (!journal) return
    try {
      if (!keep) StorageService.unlinkImportFile(journal)
    } finally {
      StorageService.activeHolds.delete(journal)
    }
  }

  static privateImportStamp(row: Attachment, context: common.UIAbilityContext): string {
    if (StorageService.isExternalStorage()) return ''
    try {
      return StorageService.purgeFileStamp(fs.statSync(context.filesDir + '/' + row.relativePath))
    } catch (_offline) {
      return 'unavailable'
    }
  }

  static async protectFailedImport(row: Attachment, context: common.UIAbilityContext,
    digest: string, stamp: string, journal: string): Promise<boolean> {
    if (!journal || !stamp) return !journal
    const intent: PendingImport = { row: row, digest: digest, stamp: stamp }
    try {
      if (await StorageService.reconcileImportFile(intent, context)) return true
    } catch (_unavailable) {
      // The store can remain unavailable until the next application start.
    }
    // A verified stamp permits cleanup of the original copy on retry. The
    // initial marker still protects the whole directory if replacement fails.
    const index: number = journal.lastIndexOf('/')
    StorageService.publishMetadata(journal.slice(0, index), JSON.stringify(intent), journal.slice(index + 1))
    return false
  }

  private static async recoverImportMarker(journal: string, context: common.UIAbilityContext): Promise<boolean> {
    // A concurrent writer may be awaiting this very projection. Leave the
    // marker intact instead of enqueuing a read behind the blocked writer.
    const idle: () => boolean = await DBHelper.migrationWriteGuard()
    if (!idle()) return false
    let intent: PendingImport
    try {
      intent = JSON.parse(fs.readTextSync(journal)) as PendingImport
      if (!StorageService.isValidHexId(intent.row.id) || !journal.endsWith('-' + intent.row.id + '.pending') ||
        StorageService.busyDirectories.has(intent.row.id.toLowerCase())) return false
    } catch (_offline) {
      return false
    }
    StorageService.activeHolds.add(journal)
    const release: () => void = StorageService.reserveImportDirectory(intent.row.id)
    try {
      return await StorageService.reconcileImportFile(intent, context) && StorageService.unlinkImportFile(journal)
    } finally {
      release()
      StorageService.activeHolds.delete(journal)
    }
  }

  private static async reconcileImportFile(intent: PendingImport, context: common.UIAbilityContext): Promise<boolean> {
    const row: Attachment = intent.row
    if (!StorageService.isValidHexId(row.id) || !row.fileName || /[\\/]/.test(row.fileName) ||
      !StorageService.isSafeManagedRelativePath(row.relativePath) ||
      row.relativePath !== STORAGE_DIR + '/' + row.id + '/' + row.fileName ||
      !/^[a-f0-9]{64}$/.test(intent.digest)) return false
    const directory: string = context.filesDir + '/' + STORAGE_DIR + '/' + row.id
    const path: string = directory + '/' + row.fileName
    const resolved: boolean = await DBHelper.readCommittedImport<boolean>(async (): Promise<boolean> => {
      const owner: Attachment | null = await DBHelper.queryAttachmentById(row.id, true)
      if (owner && owner.relativePath === row.relativePath) return true
      if (!StorageService.attachmentPathExists(directory, true)) return true
      if (!fs.lstatSync(directory).isDirectory()) throw new Error('Invalid private import directory')
      if (!owner && StorageService.attachmentPathExists(path, true) && fs.lstatSync(path).isFile() &&
        StorageService.purgeFileStamp(fs.statSync(path)) === intent.stamp &&
        !(await DBHelper.migrationIdReserved(row.id)) &&
        StorageService.purgeFileStamp(fs.statSync(path)) === intent.stamp) {
        // A failed commit may leave the original, unchanged import copy.
        // Only remove that exact file, never a replacement or a reserved PDF.
        StorageService.removeOrHoldFile(path, row, intent.digest, context)
      }
      return false
    })
    if (resolved) return true
    try {
      for (const entry of fs.listFileSync(directory)) {
        const file: string = entry.startsWith(directory + '/') ? entry : directory + '/' + entry
        if (file !== directory + '/' + METADATA_FILE) await DBHelper.retainMigrationFallback(file)
      }
      StorageService.removeDirectoryIfEmpty(directory)
      return true
    } catch (_offline) {
      return false
    }
  }

  static async deleteAttachmentFiles(attachment: Attachment, context: common.UIAbilityContext,
    importedDigest: string = '', held?: Map<string, string>, purgeDigests?: Map<string, string>,
    purgeOwner: string = '', retryCurrent?: () => boolean): Promise<boolean> {
    if (StorageService.isExternalStorage() && !StorageService.externalPermissionHealthy) {
      hilog.warn(DOMAIN, TAG,
        `deleteAttachmentFiles refused while external permission is unavailable: ${attachment.id}`)
      return false
    }
    let success: boolean = true
    const locks: Map<string, fs.File> = new Map<string, fs.File>()
    try {
      const purgeRoot: string = StorageService.isExternalStorage() ?
        StorageService.normalizeFolderUri(PreferencesUtil.getStorageUri()) : ''
      if (purgeDigests && purgeDigests.get('root:' + attachment.id) !== purgeRoot) return false
      const siblingAttachments: Array<Attachment> = await DBHelper.queryAttachmentsByItemId(attachment.itemId)
      let sharesManagedFile: boolean = false
      for (let i: number = 0; i < siblingAttachments.length; i++) {
        const sibling: Attachment = siblingAttachments[i]
        if (sibling.id !== attachment.id && sibling.fileName === attachment.fileName) {
          sharesManagedFile = true
          break
        }
      }
      if (!purgeDigests && StorageService.isExternalStorage() && !sharesManagedFile &&
        !await StorageService.removePublishedCopies(attachment, context, importedDigest, held)) return false
      if (importedDigest) {
        // Undo only the import's own staged or sandbox file. Do not extend
        // rollback to other wrapper names, unrelated files or later edits.
        const path: string = StorageService.resolveIncomingFilePath(attachment.relativePath, context, true)
        if (!path) return true
        const directory: string = path.substring(0, path.lastIndexOf('/'))
        if (path !== directory + '/' + attachment.fileName || !directory.endsWith('/' + attachment.id) ||
          (StorageService.isExternalStorage() && !StorageService.wrapperAvailable(directory))) return false
        const matches: boolean = await StorageService.sha256File(path, true) === importedDigest
        if (!matches || !StorageService.removeOrHoldFile(path, attachment, importedDigest, context, held)) {
          // Unregistered files use the importer's pending marker. This path
          // can also be running inside the writer for a registered rollback.
          return false
        }
        StorageService.removeDirectoryIfEmpty(directory)
        return true
      }
      const reservedPaths: Set<string> = await DBHelper.migrationReservedPaths(attachment.id, attachment.itemId,
        false, '', purgeDigests !== undefined)
      const folderUri: string = PreferencesUtil.getStorageUri()
      if (purgeDigests) {
        const expected: string = purgeDigests.get(attachment.id) ?? ''
        const verified: Map<string, fs.Stat> = new Map<string, fs.Stat>()
        if (!expected || !await StorageService.verifiedPurgeCopies(attachment, purgeRoot,
            expected, context, reservedPaths, locks, verified, purgeDigests)) {
          // A private file arriving during the SQLite commit must also
          // survive the next sweep of directories without a database row.
          const dir: string = context.filesDir + '/' + STORAGE_DIR + '/' + attachment.id
          if (StorageService.attachmentPathExists(dir, true) && fs.lstatSync(dir).isDirectory()) {
            for (const entry of fs.listFileSync(dir)) {
              const path: string = entry.startsWith(dir + '/') ? entry : dir + '/' + entry
              if (path === dir + '/' + METADATA_FILE) continue
              if (purgeDigests.get('file:' + path) === StorageService.purgeFileStamp(fs.statSync(path))) continue
              await DBHelper.retainMigrationFallback(path)
            }
          }
          return false
        }
        // Decide from the verified snapshot, never the size of a possibly
        // substituted file. Do not sweep additional names after an await.
        const current: () => boolean = (): boolean => (!retryCurrent || retryCurrent()) &&
          (purgeRoot ? StorageService.isExternalStorage() &&
          StorageService.externalPermissionHealthy && folderUri === PreferencesUtil.getStorageUri() :
          !StorageService.isExternalStorage())
        if (!current() || !verified.size) return false
        // Keep the reference available until all secondary files are
        // removed. An interrupted purge can still verify a later retry.
        const reference: string = (purgeRoot ? StorageService.uriToPath(purgeRoot) + '/' + TRASH_DIR :
          context.filesDir + '/' + STORAGE_DIR) + '/' + attachment.id + '/' + attachment.fileName
        if (!verified.has(reference)) return false
        const ordered: string[] = Array.from(verified.keys()).filter((path: string): boolean => path !== reference)
        ordered.push(reference)
        for (const path of ordered) {
          const relative: string | undefined = purgeDigests.get('category:' + path)
          const owned: () => boolean = (): boolean => current() &&
            (!relative || (!sharesManagedFile && StorageService.ownsPurgeCategory(purgeRoot, relative, attachment)))
          const before: fs.Stat | undefined = verified.get(path)
          if (!before || !owned() || purgeDigests.get('file:' + path) !== StorageService.purgeFileStamp(before) ||
            !StorageService.sameCleanupFile(path, before) || !fs.lstatSync(path).isFile()) return false
          if (before.size > StorageService.maxPathOnlyCleanupBytes) {
            const file: fs.File | undefined = locks.get(path)
            if (!file || !await StorageService.purgeHeldCopy(path, file, expected, owned,
              purgeDigests.get('isolate:' + path)) || !current()) return false
          } else if (!await StorageService.purgeBoundedCopy(path, before, expected, owned,
            purgeDigests.get('isolate:' + path), locks.get(path))) return false
        }
        // The private mirror may contain only its own metadata after the
        // verified PDFs have gone. Do not sweep unrelated arrivals here.
        const directory: string = context.filesDir + '/' + STORAGE_DIR + '/' + attachment.id
        if (!current() ||
          !StorageService.removePendingPurgeMarkers(directory, attachment, reservedPaths, purgeDigests)) return false
        if (!StorageService.removePurgeMetadata(directory, attachment.itemId, reservedPaths)) {
          if (purgeOwner) await DBHelper.deferPrivateMetadata(attachment.id, purgeOwner)
          return false
        }
        return StorageService.privatePurgeClear(attachment, context, reservedPaths)
      }
      // Only operate on the configured external root while its permission is
      // known healthy. In sandbox mode a stale remembered URI must never make
      // an ordinary delete reach outside application-private storage.
      if (StorageService.isExternalStorage() && StorageService.externalPermissionHealthy &&
        folderUri.length > 0) {
        const externalRootPath: string = StorageService.uriToPath(
          StorageService.normalizeFolderUri(folderUri))
        if (!StorageService.externalWrapperCollidesWithManagedItem(
          folderUri, INCOMING_DIR, attachment) &&
          !StorageService.removeWrapperAttachment(externalRootPath, INCOMING_DIR, attachment, reservedPaths)) success = false
        if (!StorageService.externalWrapperCollidesWithManagedItem(
          folderUri, TRASH_DIR, attachment) &&
          !StorageService.removeWrapperAttachment(externalRootPath, TRASH_DIR, attachment, reservedPaths)) success = false
        // Compatibility cleanup for the previous external wrapper layout.
        const hexDirUri: string = folderUri + '/' + STORAGE_DIR + '/' + attachment.id
        const legacyWrapperCollidesWithCategory: boolean =
          StorageService.externalWrapperCollidesWithManagedItem(folderUri, STORAGE_DIR, attachment)
        if (!legacyWrapperCollidesWithCategory) {
          if (StorageService.removeWrapperAttachment(externalRootPath, STORAGE_DIR, attachment, reservedPaths)) {
            hilog.info(DOMAIN, TAG, `deleteAttachmentFiles: removed external dir ${hexDirUri}`)
          } else {
            success = false
          }
        }
      }

      const hexDir: string = context.filesDir + '/' + STORAGE_DIR + '/' + attachment.id
      try {
        if (fs.accessSync(hexDir)) {
          const reserved: Set<string> = StorageService.reservedMigrationNames(reservedPaths, hexDir, true)
          const files: string[] = fs.listFileSync(hexDir)
          for (let i: number = 0; i < files.length; i++) {
            const entryPath: string = files[i].indexOf(hexDir) === 0 ? files[i] : hexDir + '/' + files[i]
            if (StorageService.reservedPrivateName(reserved, entryPath.substring(entryPath.lastIndexOf('/') + 1))) continue
            fs.unlinkSync(entryPath)
          }
          if (reserved.size > 0 && fs.listFileSync(hexDir).length > 0) return success
          fs.rmdirSync(hexDir)
          hilog.info(DOMAIN, TAG, `deleteAttachmentFiles: removed sandbox dir ${hexDir}`)
        }
      } catch (_e) {
        success = false
      }
    } catch (e) {
      hilog.error(DOMAIN, TAG, `deleteAttachmentFiles failed: ${(e as BusinessError).message}`)
      return false
    } finally {
      StorageService.closePurgeReaders(locks)
      if (purgeDigests && StorageService.pendingPurgeEdit) await StorageService.flushPurgeEdit()
    }
    return success
  }

  /**
   * Open the containing folder of a file in system file manager.
   * If using external storage, opens the folder in system file manager.
   * If using sandbox, opens the file with system viewer.
   */
  static async openContainingFolder(filePath: string, context: common.UIAbilityContext): Promise<void> {
    const lastSlash: number = filePath.lastIndexOf('/')
    if (lastSlash > 0) {
      const parentUri: string = filePath.substring(0, lastSlash)
      StorageService.openFolderInFileManager(parentUri, context)
    }
  }

  /**
   * Open a folder URI through the system file manager's directory deep link.
   * Passing a bare file URI to startAbility is ambiguous and can be matched by
   * unrelated apps (for example Calendar).
   */
  static openFolderInFileManager(folderUri: string, context: common.UIAbilityContext): void {
    try {
      context.openLink('filemanager://openDirectory', {
        parameters: {
          'fileUri': folderUri
        }
      }).then(() => {
        hilog.info(DOMAIN, TAG, 'openFolderInFileManager: started')
      }).catch((err: BusinessError) => {
        hilog.error(DOMAIN, TAG, `openFolderInFileManager failed: ${err.message}`)
      })
    } catch (e) {
      hilog.error(DOMAIN, TAG, `openFolderInFileManager exception: ${(e as Error).message}`)
    }
  }

  /** Open a relative, absolute, or URI PDF path with the system viewer. */
  static openFileWithSystem(pathOrUri: string, context: common.UIAbilityContext): void {
    try {
      let uri: string = pathOrUri
      if (pathOrUri.indexOf('://') < 0) {
        const isAbsolute: boolean = pathOrUri.startsWith('/') ||
          (pathOrUri.length > 2 && pathOrUri.substring(1, 2) === ':')
        const fullPath: string = isAbsolute ? pathOrUri : context.filesDir + '/' + pathOrUri
        uri = fileUri.getUriFromPath(fullPath)
      }
      const want: Want = {
        uri: uri,
        type: 'application/pdf',
        flags: wantConstant.Flags.FLAG_AUTH_READ_URI_PERMISSION | wantConstant.Flags.FLAG_AUTH_WRITE_URI_PERMISSION
      }
      context.startAbility(want).then(() => {
        hilog.info(DOMAIN, TAG, 'openFileWithSystem: started')
      }).catch((err: BusinessError) => {
        hilog.error(DOMAIN, TAG, `openFileWithSystem failed: ${err.message}`)
      })
    } catch (e) {
      hilog.error(DOMAIN, TAG, `openFileWithSystem exception: ${(e as Error).message}`)
    }
  }

  /**
   * Extract file name from a URI path
   */
  static getFileNameFromUri(uri: string): string {
    const lastSlash: number = uri.lastIndexOf('/')
    if (lastSlash >= 0 && lastSlash < uri.length - 1) {
      return uri.substring(lastSlash + 1)
    }
    return uri
  }
}
