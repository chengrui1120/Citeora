import { util } from '@kit.ArkTS'
import { hilog } from '@kit.PerformanceAnalysisKit'

const TAG: string = 'SqliteMiniReader'
const DOMAIN: number = 0xA000

/** One table read from a SQLite file: column names plus every row as strings. */
export class MiniSqliteTable {
  columns: Array<string> = []
  rows: Array<Array<string>> = []
  /** SQLite rowid per row — INTEGER PRIMARY KEY columns are stored as NULL
   * in the record; their real value IS the rowid. */
  rowIds: Array<number> = []
  /** BLOB cells aligned to rows/columns (null where the cell is not a
   * blob); only populated when requested via readTable(name, true). */
  blobs: Array<Array<Uint8Array | null>> = []
}

/**
 * Minimal read-only parser for the SQLite file format.
 *
 * Why it exists: HarmonyOS relationalStore DELETES AND RECREATES any foreign
 * SQLite file passed to it (verified on emulator: a copied database opens
 * empty), and no public native SQLite API exists — so EndNote's .enl/
 * sdb.eni libraries cannot be read through system APIs. This reader parses
 * the file bytes directly: file header, table b-tree traversal, record
 * format with overflow pages, and sqlite_master lookups.
 *
 * Scope (deliberately narrow): whole-table scans by table name, UTF-8 text
 * databases, no WHERE/ORDER/INDEX — exactly what the EndNote importer needs.
 */
export class SqliteMiniReader {
  private data: Uint8Array
  private pageSize: number = 0
  private usableSize: number = 0

  private constructor(data: Uint8Array, pageSize: number, usableSize: number) {
    this.data = data
    this.pageSize = pageSize
    this.usableSize = usableSize
  }

  static isSqlite(bytes: Uint8Array): boolean {
    if (bytes.length < 100) return false
    const magic: string = 'SQLite format 3\u0000'
    for (let i: number = 0; i < magic.length; i++) {
      if (bytes[i] !== magic.charCodeAt(i)) return false
    }
    return true
  }

  static open(bytes: Uint8Array): SqliteMiniReader {
    if (!SqliteMiniReader.isSqlite(bytes)) {
      throw new Error('不是 SQLite 数据库文件')
    }
    let pageSize: number = (bytes[16] << 8) | bytes[17]
    if (pageSize === 1) pageSize = 65536
    const reserved: number = bytes[20]
    const encoding: number = SqliteMiniReader.beU32(bytes, 56)
    if (encoding !== 1) {
      throw new Error('仅支持 UTF-8 编码的 SQLite 数据库')
    }
    hilog.info(DOMAIN, TAG, `open: pageSize=${pageSize} reserved=${reserved}`)
    return new SqliteMiniReader(bytes, pageSize, pageSize - reserved)
  }

  /** All rows of one table; null when the table does not exist. */
  readTable(tableName: string, withBlobs: boolean = false): MiniSqliteTable | null {
    const master: MiniSqliteTable = this.readMaster()
    let rootPage: number = 0
    let createSql: string = ''
    for (let i: number = 0; i < master.rows.length; i++) {
      // master columns: type, name, tbl_name, rootpage, sql
      if (master.rows[i][0] === 'table' && master.rows[i][1] === tableName) {
        rootPage = parseInt(master.rows[i][3], 10)
        createSql = master.rows[i][4] ?? ''
        break
      }
    }
    if (rootPage <= 0) return null
    const out: MiniSqliteTable = new MiniSqliteTable()
    out.columns = SqliteMiniReader.parseCreateColumns(createSql)
    hilog.info(DOMAIN, TAG, `readTable ${tableName}: rootPage=${rootPage} ` +
      `cols=${out.columns.length} sqlLen=${createSql.length}`)
    const rawRows: Array<Array<string>> = []
    const rawBlobs: Array<Array<Uint8Array | null>> = []
    this.walkTable(rootPage, rawRows, withBlobs ? rawBlobs : undefined)
    for (let i: number = 0; i < rawRows.length; i++) {
      const row: Array<string> = rawRows[i]
      out.rowIds.push(row.length > 0 ? parseInt(row[0], 10) || 0 : 0)
      const aligned: Array<string> = []
      for (let c: number = 0; c < out.columns.length; c++) {
        aligned.push(c + 1 < row.length ? row[c + 1] : '')
      }
      out.rows.push(aligned)
      if (withBlobs) {
        const blobRow: Array<Uint8Array | null> = rawBlobs[i]
        const alignedBlobs: Array<Uint8Array | null> = []
        for (let c: number = 0; c < out.columns.length; c++) {
          alignedBlobs.push(c + 1 < blobRow.length ? blobRow[c + 1] : null)
        }
        out.blobs.push(alignedBlobs)
      }
    }
    return out
  }

  /** sqlite_master rows via the b-tree rooted at page 1. */
  private readMaster(): MiniSqliteTable {
    const out: MiniSqliteTable = new MiniSqliteTable()
    out.columns = ['rowid', 'type', 'name', 'tbl_name', 'rootpage', 'sql']
    const rawRows: Array<Array<string>> = []
    this.walkTable(1, rawRows)
    // walkTable prepends the rowid at position 0 — drop it for callers.
    for (let i: number = 0; i < rawRows.length; i++) {
      rawRows[i].shift()
    }
    out.rows = rawRows
    return out
  }

  /** Depth-first walk of a table b-tree; leaf cells appended in key order. */
  private walkTable(pageNo: number, rows: Array<Array<string>>,
    blobsRows?: Array<Array<Uint8Array | null>>): void {
    if (pageNo <= 0 || rows.length > 200000) return
    const base: number = (pageNo - 1) * this.pageSize
    const headerOff: number = pageNo === 1 ? 100 : 0
    const type: number = this.data[base + headerOff]
    const nCells: number = (this.data[base + headerOff + 3] << 8) | this.data[base + headerOff + 4]
    if (type === 5) {
      // interior table page: cells hold (u32 left-child, varint key)
      const ptrArray: number = base + headerOff + 12
      for (let i: number = 0; i < nCells; i++) {
        const cellOff: number =
          (this.data[ptrArray + i * 2] << 8) | this.data[ptrArray + i * 2 + 1]
        // cellOff is page-relative: the left-child pointer lives at the
        // page base + cell offset, not at the file offset cellOff.
        const child: number = SqliteMiniReader.beU32(this.data, base + cellOff)
        this.walkTable(child, rows, blobsRows)
      }
      const rightMost: number = SqliteMiniReader.beU32(this.data, base + headerOff + 8)
      this.walkTable(rightMost, rows, blobsRows)
      return
    }
    if (type !== 13) {
      hilog.warn(DOMAIN, TAG, `walkTable: unexpected page type ${type} on page ${pageNo}`)
      return
    }
    const ptrArray: number = base + headerOff + 8
    for (let i: number = 0; i < nCells; i++) {
      const cellOff: number =
        (this.data[ptrArray + i * 2] << 8) | this.data[ptrArray + i * 2 + 1]
      const cell: SqliteCell = this.readLeafCell(base, cellOff)
      const wantBlobs: boolean = blobsRows !== undefined
      const blobsOut: Array<Uint8Array | null> = []
      const values: Array<string> =
        this.decodeRecord(cell.payload, 0, cell.payload.length, wantBlobs ? blobsOut : undefined)
      values.unshift(cell.rowId.toString()) // position 0 = rowid
      rows.push(values)
      if (wantBlobs && blobsRows !== undefined) {
        blobsOut.unshift(null) // align with the rowid column
        blobsRows.push(blobsOut)
      }
    }
  }

  private readLeafCell(pageBase: number, cellOff: number): SqliteCell {
    let p: number = pageBase + cellOff
    const lenVar: Varint = SqliteMiniReader.varint(this.data, p)
    const payloadLen: number = lenVar.value
    p = lenVar.next
    const rowIdVar: Varint = SqliteMiniReader.varint(this.data, p)
    p = rowIdVar.next
    const maxLocal: number = this.usableSize - 35
    let local: number = payloadLen
    let overflowPage: number = 0
    if (payloadLen > maxLocal) {
      const minLocal: number = ((this.usableSize - 12) * 32 / 255) - 23
      const k: number = minLocal + ((payloadLen - minLocal) % (this.usableSize - 4))
      local = k <= maxLocal ? k : minLocal
      overflowPage = SqliteMiniReader.beU32(this.data, p + local)
    }
    const payload: Uint8Array = new Uint8Array(payloadLen)
    payload.set(this.data.subarray(p, p + local), 0)
    let filled: number = local
    let next: number = overflowPage
    let guard: number = 0
    while (next > 0 && filled < payloadLen && guard < 100000) {
      guard++
      const off: number = (next - 1) * this.pageSize
      next = SqliteMiniReader.beU32(this.data, off)
      const chunk: number = Math.min(this.usableSize - 4, payloadLen - filled)
      payload.set(this.data.subarray(off + 4, off + 4 + chunk), filled)
      filled += chunk
    }
    const cell: SqliteCell = new SqliteCell()
    cell.rowId = rowIdVar.value
    cell.payload = payload
    return cell
  }

  /** Decode one record payload into string values (NULL/blobs -> '').
   * When blobsOut is provided, blob cells are appended there aligned with
   * the value columns (non-blob cells append null). */
  private decodeRecord(payload: Uint8Array, start: number, end: number,
    blobsOut?: Array<Uint8Array | null>): Array<string> {
    const hdrVar: Varint = SqliteMiniReader.varint(payload, start)
    const headerLen: number = hdrVar.value
    const types: Array<number> = []
    let t: number = hdrVar.next
    while (t < start + headerLen) {
      const tv: Varint = SqliteMiniReader.varint(payload, t)
      types.push(tv.value)
      t = tv.next
    }
    let body: number = start + headerLen
    const values: Array<string> = []
    for (let i: number = 0; i < types.length; i++) {
      const st: number = types[i]
      if (st === 0) {
        values.push('')
        if (blobsOut !== undefined) blobsOut.push(null)
      } else if (st >= 1 && st <= 6) {
        const sizes: Array<number> = [0, 1, 2, 3, 4, 6, 8]
        const len: number = sizes[st]
        values.push(SqliteMiniReader.decodeInt(payload, body, len).toString())
        body += len
        if (blobsOut !== undefined) blobsOut.push(null)
      } else if (st === 7) {
        const dv: DataView = new DataView(payload.buffer, payload.byteOffset + body, 8)
        values.push(String(dv.getFloat64(0, false)))
        body += 8
        if (blobsOut !== undefined) blobsOut.push(null)
      } else if (st === 8) {
        values.push('0')
        if (blobsOut !== undefined) blobsOut.push(null)
      } else if (st === 9) {
        values.push('1')
        if (blobsOut !== undefined) blobsOut.push(null)
      } else if (st >= 12 && st % 2 === 0) {
        const len: number = (st - 12) / 2 // blob
        if (blobsOut !== undefined) {
          blobsOut.push(payload.slice(body, body + len))
        }
        values.push('')
        body += len
      } else if (st >= 13) {
        const len: number = (st - 13) / 2
        values.push(SqliteMiniReader.utf8(payload, body, len))
        body += len
        if (blobsOut !== undefined) blobsOut.push(null)
      } else {
        values.push('')
        if (blobsOut !== undefined) blobsOut.push(null)
      }
    }
    return values
  }

  private static utf8(bytes: Uint8Array, off: number, len: number): string {
    try {
      const decoder: util.TextDecoder = util.TextDecoder.create('utf-8')
      return SqliteMiniReader.sanitizeText(decoder.decodeToString(bytes.subarray(off, off + len)))
    } catch (_e) {
      return ''
    }
  }

  /**
   * Legacy EndNote databases carry NUL and other control bytes inside TEXT
   * values (UTF-16 conversion artifacts from old versions). A NUL would
   * terminate the native SQL string of any concatenated statement, so strip
   * all C0 controls except tab/LF/CR, plus DEL.
   */
  private static readonly CTRL_CHARS: RegExp = /[\u0000-\u0008\u000B\u000C\u000E-\u001F\u007F]/g

  private static sanitizeText(value: string): string {
    if (value.length === 0) return value
    return value.replace(SqliteMiniReader.CTRL_CHARS, '')
  }

  private static varint(b: Uint8Array, off: number): Varint {
    let value: number = 0
    let i: number = 0
    for (;;) {
      const byte: number = b[off + i]
      if (i === 8) {
        value = value * 256 + byte
        i++
        break
      }
      value = value * 128 + (byte & 0x7f)
      i++
      if ((byte & 0x80) === 0) break
    }
    const v: Varint = new Varint()
    v.value = value
    v.next = off + i
    return v
  }

  private static decodeInt(b: Uint8Array, off: number, len: number): number {
    let v: number = 0
    for (let i: number = 0; i < len; i++) {
      v = v * 256 + b[off + i]
    }
    if (len >= 1 && len <= 8 && b[off] >= 0x80) {
      const bits: number = len * 8
      v -= Math.pow(2, bits)
    }
    return v
  }

  private static beU32(b: Uint8Array, off: number): number {
    return ((b[off] << 24) | (b[off + 1] << 16) | (b[off + 2] << 8) | b[off + 3]) >>> 0
  }

  /**
   * Extract column names from a CREATE TABLE statement: top-level comma
   * segments whose first token is not a table constraint.
   */
  private static parseCreateColumns(sql: string): Array<string> {
    const columns: Array<string> = []
    const open: number = sql.indexOf('(')
    const close: number = sql.lastIndexOf(')')
    if (open < 0 || close <= open) return columns
    const body: string = sql.substring(open + 1, close)
    const segments: Array<string> = []
    let depth: number = 0
    let quote: string = ''
    let current: string = ''
    for (let i: number = 0; i < body.length; i++) {
      const ch: string = body[i]
      if (quote.length > 0) {
        current += ch
        if (ch === quote) quote = ''
        continue
      }
      if (ch === '"' || ch === '\'' || ch === '`') {
        quote = ch
        current += ch
        continue
      }
      if (ch === '[') {
        quote = ']'
        current += ch
        continue
      }
      if (ch === '(') depth++
      if (ch === ')') depth--
      if (ch === ',' && depth === 0) {
        segments.push(current)
        current = ''
        continue
      }
      current += ch
    }
    if (current.trim().length > 0) segments.push(current)
    const constraintWords: Array<string> =
      ['PRIMARY', 'UNIQUE', 'CHECK', 'FOREIGN', 'CONSTRAINT']
    for (let i: number = 0; i < segments.length; i++) {
      const seg: string = segments[i].trim()
      if (seg.length === 0) continue
      let token: string = ''
      for (let j: number = 0; j < seg.length; j++) {
        const ch: string = seg[j]
        if (ch === ' ' || ch === '\t' || ch === '\n' || ch === '\r' || ch === '(') break
        token += ch
      }
      const upper: string = token.toUpperCase()
      if (constraintWords.indexOf(upper) >= 0) continue
      token = token.replace(/^["'`\[]+/, '').replace(/["'`\]]+$/, '')
      if (token.length > 0) columns.push(token)
    }
    return columns
  }
}

class SqliteCell {
  rowId: number = 0
  payload: Uint8Array = new Uint8Array(0)
}

class Varint {
  value: number = 0
  next: number = 0
}
