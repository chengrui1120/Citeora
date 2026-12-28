'use strict'
// node --test tools/regression/legacy-pdf-restore.cjs
// Synthetic attachments only. Use the production scanner, digest and storage
// code with an in-memory filesystem and a persistent metadata map.
const { test } = require('node:test')
const assert = require('node:assert/strict')
const { readFileSync } = require('node:fs')
const { join } = require('node:path')
const { stripTypeScriptTypes } = require('node:module')
const { createHash } = require('node:crypto')
const digest = value => createHash('sha256').update(value).digest('hex')
const code = stripTypeScriptTypes(['utils/Sha256Compat', 'services/StorageService'].map(name =>
  readFileSync(join(__dirname, '../../entry/src/main/ets', name + '.ets'), 'utf8')
    .replace(/^import .*$/gm, '').replace(/^export /gm, '')
).join('\n'))

function fixture(bytes) {
  const files = new Map([['original', bytes], ['copy', bytes]])
  const saved = new Map(), owners = new Map()
  const row = { id: 'abcdef01', itemId: 5, createdTime: 123, fileSize: bytes.length, isPrimary: true }
  const fs = {
    OpenMode: {}, WhenceType: {}, statSync: path => ({ size: files.get(path).length, ctime: 1, mtime: 1 }),
    openSync: path => ({ fd: { path, offset: 0 } }), closeSync() {},
    lseek(fd, position) { fd.offset = position },
    readSync(fd, buffer) {
      const count = Buffer.from(files.get(fd.path)).copy(Buffer.from(buffer), 0, fd.offset)
      fd.offset += count
      return count
    }
  }
  const db = {
    queryAttachmentById: id => owners.get(id) ?? null,
    pdfRevisionEnds(key, value) {
      if (value !== undefined) saved.set(key, value)
      return saved.get(key) ?? ''
    }
  }
  const restart = () => Function('fs', 'DBHelper', 'canIUse', 'ServiceMsg', code + '\nreturn StorageService')(
    fs, db, () => false, { format: (key, args) => key + args })
  return { files, saved, owners, row, db, restart, storage: restart(), hash: digest(bytes) }
}

test('a disappearing legacy file cannot leave a receipt or pass a subsequent backup check', async () => {
  const bytes = pdf({ wrongEntry: true })
  const { files, saved, row, storage, hash } = fixture(bytes)
  const envelope = storage.hasPdfEnvelope
  storage.hasPdfEnvelope = path => {
    const complete = envelope(path)
    files.delete(path)
    return complete
  }
  await assert.rejects(storage.preserveLegacyPdfCopy(row, 'copy', bytes.length, hash), /Cannot verify legacy PDF copy/)
  assert.equal(saved.size, 0)
  storage.hasPdfEnvelope = envelope
  files.set('copy', bytes)
  assert.equal(await storage.preserveLegacyPdfCopy(row, 'copy', bytes.length, hash), true)
  files.delete('copy')
  assert.equal(await storage.isPreservedLegacyPdfCopy(row, 'copy', bytes.length, hash), false)
})

function pdf({ wrongEntry = false, linear = false, prevDelta = 0, emptyNode = false } = {}) {
  let bytes = '%PDF-1.5\n'
  const offsets = []
  function object(id, value) {
    offsets[id] = bytes.length
    bytes += id + ' 0 obj\n' + value + '\nendobj\n'
  }
  const offset = n => String(n).padStart(10, '0')
  const entry = n => offset(n) + ' 00000 n \n'
  if (linear) object(5, '<< /Linearized 1 >>')
  const first = bytes.length
  if (linear) {
    bytes += 'xref\n5 1\n' + entry(offsets[5]) +
      'trailer\n<< /Size 6 /Root 1 0 R /Prev 0000000000 >>\nstartxref\n0\n%%EOF\n'
  }
  object(1, '<< /Type /Catalog /Pages 2 0 R >>')
  object(2, '<< /Type /Pages /Count 1 /Kids [3 0 R' + (emptyNode ? ' 5 0 R' : '') + '] >>')
  object(3, '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 100] /Contents 4 0 R >>')
  object(4, '<< /Length 3 >>\nstream\nq Q\nendstream')
  if (emptyNode) object(5, '<< /Type /Pages /Count 0 /Kids [] /Parent 2 0 R >>')
  const table = bytes.length
  if (wrongEntry) offsets[3]++
  bytes += 'xref\n0 ' + offsets.length + '\n0000000000 65535 f \n' +
    offsets.slice(1).map(entry).join('') + 'trailer\n<< /Root 1 0 R /Size ' + offsets.length +
    ' >>\nstartxref\n' + table + '\n%%EOF\n'
  if (!linear) return bytes
  bytes = bytes.replace('/Prev 0000000000', '/Prev ' + offset(table))
  object(6, '<< /Producer (local) >>')
  return bytes + 'xref\n6 1\n' + entry(offsets[6]) + 'trailer\n<< /Size 7 /Root 1 0 R /Prev ' +
    (first + prevDelta) + ' >>\nstartxref\n' + bytes.length + '\n%%EOF\n'
}

for (const options of [{ wrongEntry: true }, { emptyNode: true }, { linear: true }]) {
  test('old PDF remains byte-exact and isolated from strict verification ' + JSON.stringify(options), async () => {
    const bytes = pdf(options)
    const { storage, files, row, hash, saved, restart } = fixture(bytes)
    assert.equal(await storage.verifyPdfRevision(row, 'copy', bytes.length, hash, undefined, 'new'), false)
    assert.equal(await storage.preserveLegacyPdfCopy(row, 'copy', bytes.length, hash), true)
    assert.equal(saved.size, 1)
    assert.equal(row.promotionDigest, undefined)
    assert.equal(files.get('original'), bytes)
    assert.equal(files.get('copy'), bytes)
    const after = restart()
    assert.equal(await after.isPreservedLegacyPdfCopy(row, 'copy', bytes.length, hash), true)
    const pending = new Map()
    for (const operation of ['new', 'pin', 'repair', 'backup', '']) {
      assert.equal(await after.verifyPdfRevision(row, 'copy', bytes.length, hash, pending, operation), false)
    }
    assert.equal(pending.size, 0)
    await assert.rejects(after.sha256File('copy', true, '', true), /Invalid or changed PDF/)
    await after.forgetLegacyPdfCopy(row, digest('another'))
    assert.equal(await after.isPreservedLegacyPdfCopy(row, 'copy', bytes.length, hash), true)
    await after.forgetLegacyPdfCopy(row, hash)
    assert.equal(await restart().isPreservedLegacyPdfCopy(row, 'copy', bytes.length, hash), false)
  })
}

test('invalid declarations, existing attachments and previously confirmed revisions are refused', async () => {
  const bytes = pdf({ wrongEntry: true })
  const { storage, row, hash, owners, saved, db } = fixture(bytes)
  for (const change of [{ id: '' }, { isPrimary: false }, { fileSize: 0 }, { promotionDigest: hash }]) {
    assert.equal(await storage.preserveLegacyPdfCopy({ ...row, ...change }, 'copy', bytes.length, hash), false)
  }
  assert.equal(await storage.preserveLegacyPdfCopy(row, 'copy', bytes.length - 1, hash), false)
  assert.equal(await storage.preserveLegacyPdfCopy(row, 'copy', bytes.length, ''), false)
  assert.equal(await storage.preserveLegacyPdfCopy(row, 'copy', bytes.length, digest('other')), false)
  owners.set(row.id, row)
  assert.equal(await storage.preserveLegacyPdfCopy(row, 'copy', bytes.length, hash), false)
  assert.equal(saved.size, 0)
  owners.clear()
  db.pdfRevisionEnds('row:5:abcdef01:123', '200:' + hash)
  assert.equal(await storage.preserveLegacyPdfCopy(row, 'copy', bytes.length, hash), false)
  assert.equal(saved.size, 1)
})

test('truncated files, bad trailer pointers and regular PDFs cannot acquire a preservation receipt', async () => {
  const legacy = pdf({ wrongEntry: true })
  for (const bytes of [
    pdf(), legacy.slice(0, -7), legacy + '8 0 obj\n', legacy.replace('%PDF-', '%TXT-'),
    legacy.replace('endstream', 'notstream'), legacy.replace('startxref', 'endobject'),
    legacy.replace('/Root 1', '/Root 9'), pdf({ linear: true, prevDelta: 1 })
  ]) {
    const { storage, row, hash, saved } = fixture(bytes)
    assert.equal(await storage.preserveLegacyPdfCopy(row, 'copy', bytes.length, hash), false)
    assert.equal(saved.size, 0)
  }
})

test('a local re-export requires the same bytes and owner, and cannot roll back a confirmed revision', async () => {
  const bytes = pdf({ linear: true })
  const { storage, row, hash, files, db } = fixture(bytes)
  assert.equal(await storage.preserveLegacyPdfCopy(row, 'copy', bytes.length, hash), true)
  for (const change of [{ id: 'abcdef02' }, { itemId: 6 }, { createdTime: 456 }, { promotionDigest: hash }]) {
    assert.equal(await storage.isPreservedLegacyPdfCopy({ ...row, ...change }, 'copy', bytes.length, hash), false)
  }
  files.set('copy', bytes.replace('local', 'other'))
  assert.equal(await storage.isPreservedLegacyPdfCopy(row, 'copy', bytes.length, hash), false)
  assert.equal(await storage.isPreservedLegacyPdfCopy(row, 'copy', bytes.length, digest(files.get('copy'))), false)
  const shorter = bytes.slice(0, bytes.indexOf('6 0 obj'))
  files.set('copy', shorter)
  assert.equal(await storage.sha256File('copy', true, '', true), digest(shorter))
  assert.equal(await storage.verifyPdfRevision(row, 'copy', shorter.length, digest(shorter), new Map(), 'backup'), false)
  assert.equal(await storage.isPreservedLegacyPdfCopy(row, 'copy', shorter.length, digest(shorter)), false)
  for (const padding of [0, 10]) {
    const padded = shorter.padEnd(bytes.length + padding)
    files.set('copy', padded)
    assert.equal(await storage.sha256File('copy', true, '', true), digest(padded))
    const pending = new Map()
    assert.equal(await storage.verifyPdfRevision(row, 'copy', padded.length, digest(padded), pending, 'backup'), false)
    assert.equal(pending.size, 0)
  }
  // A genuinely rewritten, independently valid PDF can have the same EOF.
  const edited = shorter.replace('100 100', '100 105').padEnd(bytes.length)
  files.set('copy', edited)
  assert.equal(await storage.sha256File('copy', true, '', true), digest(edited))
  assert.equal(await storage.verifyPdfRevision(row, 'copy', edited.length, digest(edited), new Map(), 'backup'), true)
  files.set('copy', bytes)
  db.pdfRevisionEnds('row:5:abcdef01:123', '200:' + digest('new revision'))
  assert.equal(await storage.isPreservedLegacyPdfCopy(row, 'copy', bytes.length, hash), false)
})

test('archive hashing reports each completed block and the final exact byte count', async () => {
  const block = 1024 * 1024
  const bytes = 'x'.repeat(block * 2 + 17)
  const { storage, hash } = fixture(bytes)
  const events = []
  const read = fresh => storage.sha256File('original', fresh, '', false, false, undefined,
    (done, size) => events.push([done, size]))
  assert.equal(await read(true), hash)
  assert.deepEqual(events, [block, 2 * block, bytes.length].map(n => [n, bytes.length]))
  events.length = 0
  assert.equal(await read(false), hash)
  assert.deepEqual(events, [[bytes.length, bytes.length]])
})
