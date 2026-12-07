import fs from '@ohos.file.fs'
import { zlib } from '@kit.BasicServicesKit'
import { util } from '@kit.ArkTS'
import common from '@ohos.app.ability.common'
import { hilog } from '@kit.PerformanceAnalysisKit'
import { EndnoteXmlAttachment, EndnoteXmlCollection, EndnoteXmlItem, EndnoteXmlLibrary } from './EndnoteXmlParser'
import { SqliteMiniReader, MiniSqliteTable } from './SqliteMiniReader'
import { LiteratureItem } from '../model/LiteratureItem'
import { Tag } from '../model/Tag'
import { Note } from '../model/Note'

const TAG: string = 'EndnoteEnlReader'
const DOMAIN: number = 0xA000

/**
 * Reads an EndNote library and maps it onto the same structures as the
 * EndNote XML importer, so one pipeline serves every input shape.
 *
 * EndNote 20/21 (format verified against a real EndNote 21 library):
 *   - The `.enl` file is a ZIP archive whose entries are a MySQL MyISAM
 *     table pair: `refs.MYD` (rows) and `refs.frm` (schema). The same
 *     `refs.MYD` also lives at `<name>.Data/rdb/refs.MYD` on disk.
 *   - `refs` row layout (dynamic MyISAM): `03 01` + u16 (ignored) +
 *     7-byte NULL bitmap (LSB-first, bit=1 means NULL) + u32 LE id +
 *     per non-NULL column in schema order: 3-byte LE length + UTF-8 data.
 *     Deleted rows leave blocks behind; rows are found by a validated
 *     forward scan, exactly like a MyISAM full scan.
 *   - Author/year cells split on CR; DOI in electronic_resource_number;
 *     PDF attachments in link_to_pdf as `internal-pdf://<folder>/<file>.pdf`
 *     resolving to `<name>.Data/PDF/<folder>/<file>.pdf` next to the .enl.
 *
 * Legacy fallback: a plain SQLite database (refs + optional file_res
 * tables) is still accepted for older library variants.
 *
 * EndNote X9 (format verified against a real X9 library):
 *   - The `.enl` itself is a plain SQLite database whose `enl_refs` table
 *     mirrors the ACTIVE records only — no attachment links inside.
 *   - `<name>.Data/sdb/sdb.eni` (also SQLite) is authoritative: its `refs`
 *     table carries every record plus `trash_state` (1 = EndNote trash),
 *     and `file_res(refs_id, file_path, file_type, file_pos)` maps records
 *     to attachments. file_type 1 = PDF with file_path relative to
 *     `<name>.Data/PDF/` as `<folder-id>/<file>.pdf`; other types (e.g. 4 =
 *     figures stored in .Data/) are skipped.
 *   - When the sdb sibling exists next to the picked .enl it is preferred
 *     for both records and attachment links.
 */
export class EndnoteEnlReader {
  /** 54-column schema of the EndNote 20/21 `refs` MyISAM table. */
  private static readonly REFS_COLUMNS: Array<string> = [
    'id', 'reference_type', 'text_styles', 'author', 'year', 'title', 'pages',
    'secondary_title', 'volume', 'number', 'number_of_volumes', 'secondary_author',
    'place_published', 'publisher', 'subsidiary_author', 'edition', 'keywords',
    'type_of_work', 'date', 'abstract', 'label', 'url', 'tertiary_title',
    'tertiary_author', 'notes', 'isbn', 'custom_1', 'custom_2', 'custom_3',
    'custom_4', 'alternate_title', 'accession_number', 'call_number', 'short_title',
    'custom_5', 'custom_6', 'section', 'original_publication', 'reprint_edition',
    'reviewed_item', 'author_address', 'image', 'caption', 'custom_7',
    'electronic_resource_number', 'link_to_pdf', 'translated_author', 'translated_title',
    'name_of_database', 'database_provider', 'research_notes', 'language',
    'access_date', 'last_modified_date'
  ]
  private static readonly REFS_BITMAP_BYTES: number = 7
  private static readonly MAX_ROW_ID: number = 100000000

  static async readLibrary(context: common.UIAbilityContext, dbPath: string,
    pdfRoot: string, libraryNameFallback: string): Promise<EndnoteXmlLibrary> {
    const bytes: Uint8Array = EndnoteEnlReader.readFileBytes(dbPath)
    // EndNote 20/21: .enl is a ZIP holding the MyISAM refs table.
    if (bytes.length >= 4 && bytes[0] === 0x50 && bytes[1] === 0x4B &&
      bytes[2] === 0x03 && bytes[3] === 0x04) {
      const myd: Uint8Array | null = await EndnoteEnlReader.extractRefsMyd(context, bytes)
      if (myd === null) {
        throw new Error('EndNote 库中未找到 refs.MYD 数据文件（可能是不受支持的 EndNote 版本）')
      }
      const rows: Array<MyisamRefsRow> = EndnoteEnlReader.parseMyisamRefs(myd)
      if (rows.length === 0) {
        throw new Error('EndNote 库中没有可导入的文献记录')
      }
      return EndnoteEnlReader.buildMyisamLibrary(rows, pdfRoot, libraryNameFallback)
    }
    // EndNote X9 / legacy: a plain SQLite database. X9 keeps trash state and
    // attachment links only in the sibling <name>.Data/sdb/sdb.eni, so open
    // it too and prefer it inside buildSqliteLibrary.
    if (bytes.length >= 4 && bytes[0] === 0x53 && bytes[1] === 0x51 &&
      bytes[2] === 0x4C && bytes[3] === 0x69) {
      const enlDb: SqliteMiniReader = SqliteMiniReader.open(bytes)
      let sdbDb: SqliteMiniReader | null = null
      const sdbPath: string = EndnoteEnlReader.findSiblingSdbPath(dbPath)
      if (sdbPath.length > 0) {
        try {
          sdbDb = SqliteMiniReader.open(EndnoteEnlReader.readFileBytes(sdbPath))
          hilog.info(DOMAIN, TAG, `using X9 sdb sibling: ${sdbPath}`)
        } catch (e) {
          hilog.warn(DOMAIN, TAG, `sdb.eni sibling unusable: ${(e as Error).message}`)
        }
      }
      return EndnoteEnlReader.buildSqliteLibrary(enlDb, sdbDb, pdfRoot, libraryNameFallback)
    }
    // Raw refs.MYD (e.g. read straight from <name>.Data/rdb/).
    const lowerPath: string = dbPath.toLowerCase()
    if (lowerPath.endsWith('.myd') ||
      (bytes.length >= 2 && bytes[0] === 0x03 && bytes[1] === 0x01)) {
      const rows: Array<MyisamRefsRow> = EndnoteEnlReader.parseMyisamRefs(bytes)
      if (rows.length === 0) {
        throw new Error('EndNote 库中没有可导入的文献记录')
      }
      return EndnoteEnlReader.buildMyisamLibrary(rows, pdfRoot, libraryNameFallback)
    }
    throw new Error('无法识别的 EndNote 库文件格式（不是 ZIP 压缩库或受支持的数据库文件）')
  }

  // =========================================================================
  // MyISAM refs parsing (EndNote 20/21)
  // =========================================================================

  /**
   * Full scan over the packed MyISAM rows: live rows start with `03 01`;
   * deleted-row blocks and pad bytes are skipped by the validated forward
   * scan (a candidate must yield a sane bitmap, id and field bounds).
   */
  private static parseMyisamRefs(data: Uint8Array): Array<MyisamRefsRow> {
    const rows: Array<MyisamRefsRow> = []
    let off: number = 0
    while (off < data.length) {
      const row: MyisamRefsRow | null = EndnoteEnlReader.tryParseMyisamRow(data, off)
      if (row !== null) {
        rows.push(row)
        off = row.end
      } else {
        off++
      }
    }
    return rows
  }

  private static tryParseMyisamRow(data: Uint8Array, off: number): MyisamRefsRow | null {
    if (off + 4 > data.length) return null
    if (data[off] !== 0x03 || data[off + 1] !== 0x01) return null
    let p: number = off + 4
    if (p + EndnoteEnlReader.REFS_BITMAP_BYTES + 4 > data.length) return null
    const bitmap: Uint8Array = data.subarray(p, p + EndnoteEnlReader.REFS_BITMAP_BYTES)
    // Columns 54/55 do not exist: those padding bits must be clear, which
    // rejects most `03 01` byte pairs found inside field data.
    if ((bitmap[EndnoteEnlReader.REFS_BITMAP_BYTES - 1] & 0xC0) !== 0) return null
    p += EndnoteEnlReader.REFS_BITMAP_BYTES
    const id: number = EndnoteEnlReader.u32(data, p)
    if (id === 0 || id >= EndnoteEnlReader.MAX_ROW_ID) return null
    p += 4
    const row: MyisamRefsRow = new MyisamRefsRow()
    row.id = id
    for (let c: number = 1; c < EndnoteEnlReader.REFS_COLUMNS.length; c++) {
      // NULL bitmap: bit set means the column is absent.
      const present: boolean = ((bitmap[c >> 3] >> (c & 7)) & 1) === 0
      if (!present) continue
      if (p + 3 > data.length) return null
      const len: number = data[p] | (data[p + 1] << 8) | (data[p + 2] << 16)
      p += 3
      if (p + len > data.length) return null
      row.values.set(EndnoteEnlReader.REFS_COLUMNS[c], EndnoteEnlReader.utf8(data, p, len))
      p += len
    }
    row.end = p
    return row
  }

  private static buildMyisamLibrary(rows: Array<MyisamRefsRow>, pdfRoot: string,
    libraryNameFallback: string): EndnoteXmlLibrary {
    const library: EndnoteXmlLibrary = new EndnoteXmlLibrary()
    library.libraryName = libraryNameFallback
    for (let i: number = 0; i < rows.length; i++) {
      const row: MyisamRefsRow = rows[i]
      const value = (name: string): string => row.values.get(name) ?? ''
      const item: LiteratureItem = new LiteratureItem()
      item.title = value('title')
      item.author = EndnoteEnlReader.splitList(value('author')).join('; ')
      item.year = parseInt(value('year'), 10) || 0
      item.publication = value('secondary_title')
      item.volume = value('volume')
      item.issue = value('number')
      item.pages = value('pages')
      item.publisher = value('publisher')
      const urlField: string = value('url').trim()
      const urlIsInternalPdf: boolean = urlField.toLowerCase().startsWith('internal-pdf')
      if (!urlIsInternalPdf) item.link = urlField
      item.doi = value('electronic_resource_number').trim()
      item.summary = value('abstract')
      item.itemType = EndnoteEnlReader.itemTypeOf(parseInt(value('reference_type'), 10) || 0)
      item.dateAdded = Date.now()
      item.dateModified = Date.now()
      hilog.info(DOMAIN, TAG, `refs row: id=${row.id} title=${item.title.substring(0, 40)}`)

      const imported: EndnoteXmlItem = new EndnoteXmlItem()
      imported.sourceRecordKey = 'enl-' + row.id.toString()
      imported.item = item

      const keywordNames: Array<string> =
        EndnoteEnlReader.splitList(value('keywords'))
      for (let k: number = 0; k < keywordNames.length; k++) {
        const tag: Tag = new Tag()
        tag.name = keywordNames[k]
        imported.tags.push(tag)
      }
      item.keywords = keywordNames.join(', ')

      const noteFields: Array<string> = ['notes', 'research_notes']
      for (let k: number = 0; k < noteFields.length; k++) {
        const content: string = value(noteFields[k])
        if (content.length === 0) continue
        const note: Note = new Note()
        note.content = content
        note.dateAdded = item.dateAdded
        note.dateModified = item.dateModified
        imported.notes.push(note)
      }

      const rawPdfs: Array<string> = []
      const linkToPdf: string = value('link_to_pdf')
      if (linkToPdf.length > 0) rawPdfs.push(linkToPdf)
      if (urlIsInternalPdf) rawPdfs.push(urlField)
      for (let k: number = 0; k < rawPdfs.length; k++) {
        const rel: string = EndnoteEnlReader.stripInternalPdfScheme(rawPdfs[k])
        if (rel.length === 0) continue
        library.pdfAttachmentReferences++
        const resolved: ResolvedAttachment | null =
          EndnoteEnlReader.resolveAttachment(pdfRoot, rel, libraryNameFallback)
        if (resolved === null) {
          library.missingAttachments++
          library.missingPortableAttachments++
          continue
        }
        const attachment: EndnoteXmlAttachment = new EndnoteXmlAttachment()
        attachment.relativePath = resolved.relative
        attachment.attachment.fileName = resolved.fileName
        attachment.attachment.fileSize = resolved.size
        attachment.attachment.mimeType = 'application/pdf'
        attachment.attachment.isPrimary = imported.attachments.length === 0
        attachment.attachment.createdTime = item.dateAdded
        imported.attachments.push(attachment)
      }
      library.items.push(imported)
    }
    return library
  }

  /** `internal-pdf://2926525856/file.pdf` -> `2926525856/file.pdf` */
  private static stripInternalPdfScheme(raw: string): string {
    let value: string = raw.trim().replace(new RegExp('\\\\', 'g'), '/')
    const lower: string = value.toLowerCase()
    if (lower.startsWith('internal-pdf://')) {
      value = value.substring('internal-pdf://'.length)
    } else if (lower.startsWith('internal-pdf:')) {
      value = value.substring('internal-pdf:'.length)
    }
    while (value.startsWith('/')) value = value.substring(1)
    return value
  }

  // =========================================================================
  // SQLite library (EndNote X9 .enl + .Data/sdb/sdb.eni, older variants)
  // =========================================================================

  /**
   * EndNote X9 layout: the picked .enl holds `enl_refs` (active records
   * only, no attachment links); `<name>.Data/sdb/sdb.eni` holds the full
   * `refs` table (including trash, gated by trash_state) plus `file_res`
   * attachment links. When the sdb sibling exists it is authoritative for
   * both; the picked database remains the fallback.
   */
  private static buildSqliteLibrary(primaryDb: SqliteMiniReader, sdbDb: SqliteMiniReader | null,
    pdfRoot: string, dataDirName: string): EndnoteXmlLibrary {
    const library: EndnoteXmlLibrary = new EndnoteXmlLibrary()
    library.libraryName = dataDirName
    let refs: MiniSqliteTable | null = null
    if (sdbDb !== null) {
      refs = sdbDb.readTable('refs')
      if (refs === null) refs = sdbDb.readTable('enl_refs')
    }
    if (refs === null) refs = primaryDb.readTable('refs')
    if (refs === null) refs = primaryDb.readTable('enl_refs')
    if (refs === null) {
      throw new Error('库中缺少 refs/enl_refs 表（可能不是受支持的 EndNote 版本）')
    }
    const colIndex: Map<string, number> = new Map<string, number>()
    for (let i: number = 0; i < refs.columns.length; i++) {
      colIndex.set(refs.columns[i], i)
    }
    const cell = (row: Array<string>, name: string): string => {
      const idx: number | undefined = colIndex.get(name)
      return idx !== undefined && idx < row.length ? row[idx] : ''
    }
    const trashIdx: number | undefined = colIndex.get('trash_state')
    const addedIdx: number | undefined = colIndex.get('added_to_library')
    const updatedIdx: number | undefined = colIndex.get('record_last_updated')

    const idByItemIndex: Array<number> = []
    for (let i: number = 0; i < refs.rows.length; i++) {
      const row: Array<string> = refs.rows[i]
      // X9 keeps trashed records in sdb.eni with trash_state != 0.
      if (trashIdx !== undefined && row[trashIdx] !== '' && row[trashIdx] !== '0') {
        continue
      }
      const item: LiteratureItem = new LiteratureItem()
      let recordId: number = refs.rowIds[i]
      if (recordId <= 0) recordId = parseInt(cell(row, 'id'), 10) || 0
      item.title = cell(row, 'title')
      item.author = EndnoteEnlReader.splitList(cell(row, 'author')).join('; ')
      item.year = parseInt(cell(row, 'year'), 10) || 0
      item.publication = cell(row, 'secondary_title')
      item.volume = cell(row, 'volume')
      item.issue = cell(row, 'number')
      item.pages = cell(row, 'pages')
      item.publisher = cell(row, 'publisher')
      const urlField: string = cell(row, 'url').trim()
      const urlIsInternalPdf: boolean = urlField.toLowerCase().startsWith('internal-pdf')
      if (!urlIsInternalPdf) item.link = urlField
      item.doi = cell(row, 'electronic_resource_number').trim()
      item.summary = cell(row, 'abstract')
      item.itemType = EndnoteEnlReader.itemTypeOf(parseInt(cell(row, 'reference_type'), 10) || 0)
      let addedSecs: number = 0
      if (addedIdx !== undefined) addedSecs = parseInt(row[addedIdx], 10) || 0
      item.dateAdded = EndnoteEnlReader.epochSecondsToMs(addedSecs)
      let updatedSecs: number = 0
      if (updatedIdx !== undefined) updatedSecs = parseInt(row[updatedIdx], 10) || 0
      item.dateModified = updatedSecs > 0 ?
        EndnoteEnlReader.epochSecondsToMs(updatedSecs) : item.dateAdded
      hilog.info(DOMAIN, TAG, `refs row: id=${recordId} title=${item.title.substring(0, 40)}`)

      const imported: EndnoteXmlItem = new EndnoteXmlItem()
      imported.sourceRecordKey = 'enl-' + (recordId > 0 ? recordId.toString() : (i + 1).toString())
      imported.item = item

      const keywordNames: Array<string> =
        EndnoteEnlReader.splitList(cell(row, 'keywords'))
      for (let k: number = 0; k < keywordNames.length; k++) {
        const tag: Tag = new Tag()
        tag.name = keywordNames[k]
        imported.tags.push(tag)
      }
      item.keywords = keywordNames.join(', ')

      const noteFields: Array<string> = ['notes', 'research_notes']
      for (let k: number = 0; k < noteFields.length; k++) {
        const content: string = cell(row, noteFields[k])
        if (content.length === 0) continue
        const note: Note = new Note()
        note.content = content
        note.dateAdded = item.dateAdded
        note.dateModified = item.dateModified
        imported.notes.push(note)
      }

      // An internal-pdf:// url doubles as an attachment link when the
      // record has no file_res row (same convention as EndNote 20/21).
      if (urlIsInternalPdf) {
        const rel: string = EndnoteEnlReader.stripInternalPdfScheme(urlField)
        if (rel.length > 0) {
          library.pdfAttachmentReferences++
          const resolved: ResolvedAttachment | null =
            EndnoteEnlReader.resolveAttachment(pdfRoot, rel, dataDirName)
          if (resolved === null) {
            library.missingAttachments++
            library.missingPortableAttachments++
          } else {
            const attachment: EndnoteXmlAttachment = new EndnoteXmlAttachment()
            attachment.relativePath = resolved.relative
            attachment.attachment.fileName = resolved.fileName
            attachment.attachment.fileSize = resolved.size
            attachment.attachment.mimeType = 'application/pdf'
            attachment.attachment.isPrimary = imported.attachments.length === 0
            attachment.attachment.createdTime = item.dateAdded
            imported.attachments.push(attachment)
          }
        }
      }
      library.items.push(imported)
      idByItemIndex.push(recordId)
    }

    // Attachment links: sdb.eni's file_res is authoritative; fall back to
    // the picked database (older variants embed file_res next to refs).
    let files: MiniSqliteTable | null =
      sdbDb !== null ? sdbDb.readTable('file_res') : null
    if (files === null) files = primaryDb.readTable('file_res')
    if (files !== null) {
      const fIdx: Map<string, number> = new Map<string, number>()
      for (let i: number = 0; i < files.columns.length; i++) {
        fIdx.set(files.columns[i], i)
      }
      const fCell = (row: Array<string>, name: string): string => {
        const idx: number | undefined = fIdx.get(name)
        return idx !== undefined && idx < row.length ? row[idx] : ''
      }
      const attachmentsByRef: Map<number, Array<string>> = new Map<number, Array<string>>()
      for (let i: number = 0; i < files.rows.length; i++) {
        const row: Array<string> = files.rows[i]
        // file_type 1 = PDF; other codes (figures, non-PDF files) are not
        // part of the PDF import pipeline.
        if (fCell(row, 'file_type') !== '1') continue
        const refsId: number = parseInt(fCell(row, 'refs_id'), 10) || 0
        const filePath: string = fCell(row, 'file_path')
        if (refsId <= 0 || filePath.length === 0) continue
        library.pdfAttachmentReferences++
        const list: Array<string> | undefined = attachmentsByRef.get(refsId)
        if (list === undefined) {
          attachmentsByRef.set(refsId, [filePath])
        } else {
          list.push(filePath)
        }
      }
      for (let i: number = 0; i < library.items.length; i++) {
        const imported: EndnoteXmlItem = library.items[i]
        const paths: Array<string> | undefined = attachmentsByRef.get(idByItemIndex[i])
        if (paths === undefined) continue
        for (let k: number = 0; k < paths.length; k++) {
          const rel: string = EndnoteEnlReader.stripInternalPdfScheme(paths[k])
          if (rel.length === 0) continue
          const resolved: ResolvedAttachment | null =
            EndnoteEnlReader.resolveAttachment(pdfRoot, rel, dataDirName)
          if (resolved === null) {
            library.missingAttachments++
            library.missingPortableAttachments++
            continue
          }
          const attachment: EndnoteXmlAttachment = new EndnoteXmlAttachment()
          attachment.relativePath = resolved.relative
          attachment.attachment.fileName = resolved.fileName
          attachment.attachment.fileSize = resolved.size
          attachment.attachment.mimeType = 'application/pdf'
          attachment.attachment.isPrimary = imported.attachments.length === 0
          attachment.attachment.createdTime = imported.item.dateAdded
          imported.attachments.push(attachment)
        }
      }
    }
    hilog.info(DOMAIN, TAG, `readLibrary(sqlite): items=${library.items.length} ` +
      `pdfRefs=${library.pdfAttachmentReferences} missing=${library.missingAttachments}`)

    // EndNote X9 groups -> flat categories. The sdb.eni `groups` table keeps
    // each group's spec (XML with the name) and members (packed ref ids).
    if (sdbDb !== null) {
      EndnoteEnlReader.attachX9Groups(sdbDb, library, idByItemIndex)
    }
    return library
  }

  /**
   * groups columns: group_id, recs_stamp, spec BLOB, members BLOB.
   * spec = `<?xml..?><group version="1"><ids><id>GUID</id><name>NAME</name>...`
   * members = BE-u32(2) + LE-u32 count + count x LE-u32 ref ids.
   * Empty groups and online-search groups (no members) add no value.
   */
  private static attachX9Groups(db: SqliteMiniReader, library: EndnoteXmlLibrary,
    idByItemIndex: Array<number>): void {
    let groups: MiniSqliteTable | null = null
    try {
      groups = db.readTable('groups', true)
    } catch (e) {
      hilog.warn(DOMAIN, TAG, `groups table unreadable: ${(e as Error).message}`)
      return
    }
    if (groups === null) return
    const specIdx: number = groups.columns.indexOf('spec')
    const membersIdx: number = groups.columns.indexOf('members')
    if (specIdx < 0 || membersIdx < 0) return
    const indexByRefId: Map<number, number> = new Map<number, number>()
    for (let i: number = 0; i < idByItemIndex.length; i++) {
      if (idByItemIndex[i] > 0 && !indexByRefId.has(idByItemIndex[i])) {
        indexByRefId.set(idByItemIndex[i], i)
      }
    }
    let linked: number = 0
    for (let r: number = 0; r < groups.rows.length; r++) {
      const spec: Uint8Array | null =
        groups.blobs.length > r ? groups.blobs[r][specIdx] : null
      const members: Uint8Array | null =
        groups.blobs.length > r ? groups.blobs[r][membersIdx] : null
      if (spec === null || members === null) continue
      const name: string = EndnoteEnlReader.x9GroupName(EndnoteEnlReader.utf8(spec, 0, spec.length))
      if (name.length === 0) continue
      const memberIds: Array<number> = EndnoteEnlReader.x9GroupMemberIds(members)
      if (memberIds.length === 0) continue
      const collection: EndnoteXmlCollection = new EndnoteXmlCollection()
      collection.name = name
      library.collections.push(collection)
      for (let k: number = 0; k < memberIds.length; k++) {
        const itemIndex: number | undefined = indexByRefId.get(memberIds[k])
        if (itemIndex === undefined) continue
        library.items[itemIndex].collectionNames.push(name)
        linked++
      }
    }
    hilog.info(DOMAIN, TAG, `X9 groups: ${library.collections.length} categories, ` +
      `${linked} item links`)
  }

  /** `<name>..</name>` inside the group spec XML, entities decoded. */
  private static x9GroupName(xml: string): string {
    const open: number = xml.indexOf('<name>')
    if (open < 0) return ''
    const close: number = xml.indexOf('</name>', open)
    if (close <= open) return ''
    const raw: string = xml.substring(open + '<name>'.length, close).trim()
    return raw.replace(/&(amp|lt|gt|quot|apos);/g, (m: string): string => {
      if (m === '&amp;') return '&'
      if (m === '&lt;') return '<'
      if (m === '&gt;') return '>'
      if (m === '&quot;') return '"'
      return '\''
    })
  }

  /** members blob: BE-u32(2) + LE-u32 count + count x LE-u32 ref ids. */
  private static x9GroupMemberIds(members: Uint8Array): Array<number> {
    if (members.length < 8) return []
    const count: number =
      members[4] | (members[5] << 8) | (members[6] << 16) | (members[7] << 24)
    if (count <= 0 || count > 200000) return []
    const available: number = Math.floor((members.length - 8) / 4)
    const n: number = Math.min(count, available)
    const ids: Array<number> = []
    for (let k: number = 0; k < n; k++) {
      const off: number = 8 + k * 4
      ids.push((members[off] | (members[off + 1] << 8) |
        (members[off + 2] << 16) | (members[off + 3] << 24)) >>> 0)
    }
    return ids
  }

  /** `<name>.Data/sdb/sdb.eni` living next to an X9 `.enl`, or ''. */
  private static findSiblingSdbPath(dbPath: string): string {
    if (!dbPath.toLowerCase().endsWith('.enl')) return ''
    const slash: number = dbPath.lastIndexOf('/')
    const dir: string = slash >= 0 ? dbPath.substring(0, slash) : ''
    const name: string = slash >= 0 ? dbPath.substring(slash + 1) : dbPath
    const stem: string = name.substring(0, name.length - '.enl'.length)
    if (stem.length === 0) return ''
    const candidate: string =
      (dir.length > 0 ? dir + '/' : '') + stem + '.Data/sdb/sdb.eni'
    try {
      if (fs.accessSync(candidate)) return candidate
    } catch (_e) {
    }
    return ''
  }

  /** Epoch seconds (X9 columns) -> ms; implausible values become "now". */
  private static epochSecondsToMs(secs: number): number {
    if (secs > 946684800 && secs < 4102444800) return secs * 1000
    return Date.now()
  }

  // =========================================================================
  // ZIP container handling (.enl of EndNote 20/21)
  // =========================================================================

  /** Extract the `refs.MYD` member out of the zipped .enl, or null. */
  private static async extractRefsMyd(context: common.UIAbilityContext,
    enlBytes: Uint8Array): Promise<Uint8Array | null> {
    const entries: Array<ZipEntryInfo> = EndnoteEnlReader.readZipEntries(enlBytes)
    for (let i: number = 0; i < entries.length; i++) {
      const entry: ZipEntryInfo = entries[i]
      if (entry.name.toLowerCase() !== 'refs.myd') continue
      if (entry.method === 0) {
        const stored: Uint8Array | null = EndnoteEnlReader.zipStoredEntry(enlBytes, entry)
        if (stored !== null) return stored
      }
      // Deflated member (or stored slicing failed): decompress via zlib.
      return await EndnoteEnlReader.extractMydViaZlib(context, enlBytes)
    }
    if (entries.length === 0) {
      // No central directory found — let zlib try the exotic layouts too.
      return await EndnoteEnlReader.extractMydViaZlib(context, enlBytes)
    }
    return null
  }

  /** Read the ZIP central directory (EOCD -> entries with exact sizes). */
  private static readZipEntries(data: Uint8Array): Array<ZipEntryInfo> {
    const entries: Array<ZipEntryInfo> = []
    const eocdMin: number = 22
    const maxBack: number = Math.min(data.length, 66000)
    let eocd: number = -1
    let i: number = data.length - eocdMin
    while (i >= 0 && i >= data.length - maxBack) {
      if (data[i] === 0x50 && data[i + 1] === 0x4B && data[i + 2] === 0x05 && data[i + 3] === 0x06) {
        eocd = i
        break
      }
      i--
    }
    if (eocd < 0) return entries
    const count: number = EndnoteEnlReader.u16(data, eocd + 10)
    let p: number = EndnoteEnlReader.u32(data, eocd + 16)
    for (let e: number = 0; e < count; e++) {
      if (p + 46 > data.length) break
      if (!(data[p] === 0x50 && data[p + 1] === 0x4B && data[p + 2] === 0x01 && data[p + 3] === 0x02)) {
        break
      }
      const entry: ZipEntryInfo = new ZipEntryInfo()
      entry.method = EndnoteEnlReader.u16(data, p + 10)
      entry.compressedSize = EndnoteEnlReader.u32(data, p + 20)
      entry.uncompressedSize = EndnoteEnlReader.u32(data, p + 24)
      const nameLen: number = EndnoteEnlReader.u16(data, p + 28)
      const extraLen: number = EndnoteEnlReader.u16(data, p + 30)
      const commentLen: number = EndnoteEnlReader.u16(data, p + 32)
      entry.localHeaderOffset = EndnoteEnlReader.u32(data, p + 42)
      if (p + 46 + nameLen > data.length) break
      entry.name = EndnoteEnlReader.utf8(data, p + 46, nameLen)
      entries.push(entry)
      p += 46 + nameLen + extraLen + commentLen
    }
    return entries
  }

  /** Slice the raw bytes of a STORED member out of the archive. */
  private static zipStoredEntry(data: Uint8Array, entry: ZipEntryInfo): Uint8Array | null {
    const lo: number = entry.localHeaderOffset
    if (lo < 0 || lo + 30 > data.length) return null
    if (!(data[lo] === 0x50 && data[lo + 1] === 0x4B && data[lo + 2] === 0x03 && data[lo + 3] === 0x04)) {
      return null
    }
    const nameLen: number = EndnoteEnlReader.u16(data, lo + 26)
    const extraLen: number = EndnoteEnlReader.u16(data, lo + 28)
    const start: number = lo + 30 + nameLen + extraLen
    const size: number = entry.compressedSize
    if (size <= 0 || start + size > data.length) return null
    return data.subarray(start, start + size)
  }

  /**
   * Fallback for deflated members: stage the archive into the cache, let
   * zlib.decompressFile unpack it, then read back refs.MYD.
   */
  private static async extractMydViaZlib(context: common.UIAbilityContext,
    enlBytes: Uint8Array): Promise<Uint8Array | null> {
    const workDir: string = context.cacheDir + '/citeora-enl-unzip-' + Date.now().toString()
    const zipPath: string = workDir + '/library.zip'
    const extractDir: string = workDir + '/extracted'
    try {
      fs.mkdirSync(workDir, true)
      fs.mkdirSync(extractDir, true)
      // enlBytes always wraps the whole archive, so .buffer is exact here.
      let staged: fs.File | undefined = undefined
      try {
        staged = fs.openSync(zipPath, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC)
        fs.writeSync(staged.fd, enlBytes.buffer as ArrayBuffer)
      } finally {
        if (staged !== undefined) {
          try {
            fs.closeSync(staged)
          } catch (_e) {
          }
        }
      }
      await zlib.decompressFile(zipPath, extractDir)
      return EndnoteEnlReader.readFileBytes(extractDir + '/refs.MYD')
    } catch (e) {
      hilog.warn(DOMAIN, TAG, `enl zlib fallback failed: ${(e as Error).message}`)
      return null
    } finally {
      EndnoteEnlReader.removeTreeBestEffort(workDir)
    }
  }

  private static removeTreeBestEffort(root: string): void {
    try {
      if (!fs.accessSync(root)) return
      const names: Array<string> = fs.listFileSync(root)
      for (let i: number = 0; i < names.length; i++) {
        const child: string = names[i].startsWith(root) ? names[i] : root + '/' + names[i]
        try {
          if (fs.statSync(child).isDirectory()) {
            EndnoteEnlReader.removeTreeBestEffort(child)
          } else {
            fs.unlinkSync(child)
          }
        } catch (_e) {
        }
      }
      fs.rmdirSync(root)
    } catch (_e) {
    }
  }

  // =========================================================================
  // Attachment resolution
  // =========================================================================

  /**
   * Locate an attachment on disk next to the library. EndNote writes UTF-8
   * file names while zip extraction of .enlx may keep them byte-identical or
   * mojibake them, so exact-name matching is backed by several tolerant
   * strategies: any `*.Data/PDF` directory under the root (EndNote 20/21
   * layout), same-directory listing (ASCII folder ids are stable) and a
   * bounded filename index over the PDF root.
   * Returns the root-relative path, or null when nothing matches.
   */
  private static resolveAttachment(pdfRoot: string,
    rawPath: string, dataDirName: string = ''): ResolvedAttachment | null {
    let relative: string = rawPath.replace(new RegExp('\\\\', 'g'), '/')
    while (relative.startsWith('/')) relative = relative.substring(1)
    if (relative.length === 0 || relative.indexOf('../') >= 0) return null
    if (!relative.toLowerCase().endsWith('.pdf')) return null

    const candidates: Array<string> = []
    if (dataDirName.length > 0) {
      candidates.push(dataDirName + '.Data/PDF/' + relative)
    }
    candidates.push('PDF/' + relative)
    candidates.push('.Data/PDF/' + relative)
    candidates.push(relative)
    for (let i: number = 0; i < candidates.length; i++) {
      const absolute: string = pdfRoot + '/' + candidates[i]
      if (EndnoteEnlReader.regularFileOfSize(absolute)) {
        return EndnoteEnlReader.makeResolved(candidates[i], absolute)
      }
    }
    // Renamed or mismatched library folder: any `*.Data` directory that
    // still sits next to the .enl and carries the PDF.
    if (dataDirName.length > 0) {
      let rootNames: Array<string> = []
      try {
        rootNames = fs.listFileSync(pdfRoot)
      } catch (_e) {
        rootNames = []
      }
      for (let i: number = 0; i < rootNames.length; i++) {
        const name: string = rootNames[i]
        if (!name.toLowerCase().endsWith('.data')) continue
        const candidateRelative: string = name + '/PDF/' + relative
        const absolute: string = pdfRoot + '/' + candidateRelative
        if (EndnoteEnlReader.regularFileOfSize(absolute)) {
          return EndnoteEnlReader.makeResolved(candidateRelative, absolute)
        }
      }
    }
    // Same-directory listing: the folder segment of file_path is a stable
    // ASCII id in real libraries, only the file name may vary by encoding.
    const slash: number = relative.lastIndexOf('/')
    if (slash > 0) {
      const dirRelative: string = relative.substring(0, slash)
      const baseName: string = relative.substring(slash + 1)
      const dirCandidates: Array<string> = []
      if (dataDirName.length > 0) {
        dirCandidates.push(dataDirName + '.Data/PDF/' + dirRelative)
      }
      dirCandidates.push('PDF/' + dirRelative)
      dirCandidates.push('.Data/PDF/' + dirRelative)
      for (let i: number = 0; i < dirCandidates.length; i++) {
        const dir: string = pdfRoot + '/' + dirCandidates[i]
        try {
          const names: Array<string> = fs.listFileSync(dir)
          for (let j: number = 0; j < names.length; j++) {
            if (!names[j].toLowerCase().endsWith('.pdf')) continue
            const candidateRelative: string = dirCandidates[i] + '/' + names[j]
            const absolute: string = pdfRoot + '/' + candidateRelative
            if (EndnoteEnlReader.regularFileOfSize(absolute)) {
              hilog.info(DOMAIN, TAG, `attachment encoding-fallback: ${baseName} -> ${names[j]}`)
              return EndnoteEnlReader.makeResolved(candidateRelative, absolute)
            }
          }
        } catch (_e) {
        }
      }
    }
    // Last resort: bounded filename index over the whole PDF root.
    EndnoteEnlReader.buildIndexIfNeeded(pdfRoot)
    const hit: string | undefined = EndnoteEnlReader.nameIndex.get(baseNameOf(relative).toLowerCase())
    if (hit !== undefined) {
      const relativeHit: string = hit.substring(pdfRoot.length + 1)
      if (EndnoteEnlReader.regularFileOfSize(hit)) {
        hilog.info(DOMAIN, TAG, `attachment index-fallback: ${relative} -> ${relativeHit}`)
        return EndnoteEnlReader.makeResolved(relativeHit, hit)
      }
    }
    return null
  }

  private static nameIndex: Map<string, string> = new Map<string, string>()
  private static nameIndexRoot: string = ''
  private static readonly NAME_INDEX_MAX: number = 5000
  private static readonly NAME_INDEX_MAX_DEPTH: number = 6

  private static buildIndexIfNeeded(pdfRoot: string): void {
    if (EndnoteEnlReader.nameIndexRoot === pdfRoot) return
    EndnoteEnlReader.nameIndexRoot = pdfRoot
    EndnoteEnlReader.nameIndex.clear()
    EndnoteEnlReader.buildNameIndex(pdfRoot, 0)
  }

  private static buildNameIndex(dir: string, depth: number): void {
    if (depth > EndnoteEnlReader.NAME_INDEX_MAX_DEPTH) return
    if (EndnoteEnlReader.nameIndex.size >= EndnoteEnlReader.NAME_INDEX_MAX) return
    let names: Array<string> = []
    try {
      names = fs.listFileSync(dir)
    } catch (_e) {
      return
    }
    for (let i: number = 0; i < names.length; i++) {
      if (EndnoteEnlReader.nameIndex.size >= EndnoteEnlReader.NAME_INDEX_MAX) return
      const child: string = dir + '/' + names[i]
      let isDir: boolean = false
      try {
        isDir = fs.statSync(child).isDirectory()
      } catch (_e) {
        continue
      }
      if (isDir) {
        EndnoteEnlReader.buildNameIndex(child, depth + 1)
        continue
      }
      const lower: string = names[i].toLowerCase()
      if (!EndnoteEnlReader.nameIndex.has(lower)) {
        EndnoteEnlReader.nameIndex.set(lower, child)
      }
    }
  }

  private static makeResolved(relative: string, absolute: string): ResolvedAttachment {
    const resolved: ResolvedAttachment = new ResolvedAttachment()
    resolved.relative = relative
    resolved.absolute = absolute
    const slash: number = relative.lastIndexOf('/')
    resolved.fileName = slash >= 0 ? relative.substring(slash + 1) : relative
    try {
      resolved.size = fs.statSync(absolute).size
    } catch (_e) {
      resolved.size = 0
    }
    return resolved
  }

  // =========================================================================
  // Small helpers
  // =========================================================================

  private static readFileBytes(path: string): Uint8Array {
    let size: number = 0
    try {
      size = fs.statSync(path).size
    } catch (se) {
      throw new Error('无法读取 EndNote 库文件: ' + (se as Error).message)
    }
    const bytes: Uint8Array = new Uint8Array(size)
    let file: fs.File | undefined = undefined
    try {
      file = fs.openSync(path, fs.OpenMode.READ_ONLY)
      // X9 databases reach 25 MB: read sequentially in chunks so a short
      // read never truncates the SQLite image (same idiom as
      // ManualPdfImportService.sha256File).
      let total: number = 0
      const chunk: ArrayBuffer = new ArrayBuffer(1024 * 1024)
      while (total < size) {
        const readCount: number = fs.readSync(file.fd, chunk)
        if (readCount <= 0) break
        const take: number = Math.min(readCount, size - total)
        bytes.set(new Uint8Array(chunk, 0, take), total)
        total += take
      }
      if (total < size) {
        return bytes.subarray(0, total)
      }
    } catch (re) {
      throw new Error('无法读取 EndNote 库文件: ' + (re as Error).message)
    } finally {
      if (file !== undefined) {
        try {
          fs.closeSync(file)
        } catch (_e) {
        }
      }
    }
    return bytes
  }

  private static u16(data: Uint8Array, off: number): number {
    return data[off] | (data[off + 1] << 8)
  }

  private static u32(data: Uint8Array, off: number): number {
    return (data[off] | (data[off + 1] << 8) | (data[off + 2] << 16) |
      (data[off + 3] << 24)) >>> 0
  }

  private static utf8Decoder: util.TextDecoder | null = null

  /** Legacy databases carry NUL/control bytes in TEXT values; strip C0
   * controls except tab/LF/CR plus DEL — a NUL would terminate any
   * concatenated native SQL string downstream. */
  private static readonly CTRL_CHARS: RegExp = /[\u0000-\u0008\u000B\u000C\u000E-\u001F\u007F]/g

  private static utf8(bytes: Uint8Array, off: number, len: number): string {
    if (len <= 0) return ''
    let decoder: util.TextDecoder | null = EndnoteEnlReader.utf8Decoder
    if (decoder === null) {
      try {
        EndnoteEnlReader.utf8Decoder = util.TextDecoder.create('utf-8')
        decoder = EndnoteEnlReader.utf8Decoder
      } catch (_e) {
        decoder = null
      }
    }
    let out: string = ''
    if (decoder !== null) {
      try {
        out = decoder.decodeToString(bytes.subarray(off, off + len))
      } catch (_e) {
      }
    }
    if (out.length === 0) {
      // Latin-1 style fallback: at least keep the bytes visible.
      for (let i: number = 0; i < len; i++) {
        out += String.fromCharCode(bytes[off + i])
      }
    }
    if (out.length > 0) {
      out = out.replace(EndnoteEnlReader.CTRL_CHARS, '')
    }
    return out
  }

  private static regularFileOfSize(path: string): boolean {
    try {
      if (!fs.accessSync(path)) return false
      return fs.statSync(path).size > 0
    } catch (_e) {
      return false
    }
  }

  private static splitList(raw: string): Array<string> {
    const out: Array<string> = []
    const parts: Array<string> = raw.split('\r').join('\n').split('\n')
    for (let i: number = 0; i < parts.length; i++) {
      const value: string = parts[i].trim()
      if (value.length > 0) out.push(value)
    }
    return out
  }

  private static itemTypeOf(code: number): string {
    if (code === 1 || code === 2) return 'book'
    if (code === 3) return 'bookSection'
    return 'journalArticle'
  }
}

class MyisamRefsRow {
  id: number = 0
  end: number = 0
  values: Map<string, string> = new Map<string, string>()
}

class ZipEntryInfo {
  name: string = ''
  method: number = 0
  compressedSize: number = 0
  uncompressedSize: number = 0
  localHeaderOffset: number = 0
}

class ResolvedAttachment {
  relative: string = ''
  absolute: string = ''
  fileName: string = ''
  size: number = 0
}

function baseNameOf(path: string): string {
  const slash: number = path.lastIndexOf('/')
  return slash >= 0 ? path.substring(slash + 1) : path
}
