'use strict'
// Exercise strict revision checks on synthetic PDFs, with the same storage,
// in-memory DB and file handles as the isolation tests for legacy imports.
const { test } = require('node:test')
const assert = require('node:assert/strict')
const { readFileSync } = require('node:fs')
const { join } = require('node:path')
const setup = readFileSync(join(__dirname, 'legacy-pdf-restore.cjs'), 'utf8').split("test('a disappearing")[0]
const fixture = Function('require', '__dirname', setup + '\nreturn fixture')(require, __dirname)
const pad = n => String(n).padStart(10, '0')
const entry = n => pad(n) + ' 00000 n \n'

function document(options = {}) {
  let text = '%PDF-1.6\n'
  const offsets = []
  function object(id, value) {
    offsets[id] = text.length
    text += id + ' 0 obj\n' + value + '\nendobj\n'
  }
  if (options.linear) object(5, '<< /Linearized 1 >>')
  const first = text.length
  if (options.linear) {
    text += 'xref\n5 1\n' + entry(offsets[5]) +
      'trailer\n<< /Size 6 /Root 1 0 R /Prev 0000000000 >>\nstartxref\n0\n%%EOF\n'
  }
  object(1, '<< /Type /Catalog /Pages 2 0 R >>')
  object(2, '<< /Type /Pages /Count 1 /Kids [3 0 R] >>')
  object(3, options.page ?? '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 100] /Contents 4 0 R >>')
  object(4, '<< /Length 3 >>\nstream\nq Q\nendstream')
  for (let i = 0; i < (options.streams ?? 0); i++) {
    const prev = i || options.unbound ? ' /Prev 101' : ''
    const data = options.damaged ? '0100!!00>' : '01000100>' // obsolete object 3 at offset 1
    object(5 + i, '<< /Type /XRef /Size 6 /Root 1 0 R /W [1 2 1] /Index [3 1]' + prev +
      ' /Filter /ASCIIHexDecode /Length 9 >>\nstream\n' + data + '\nendstream')
    if (options.split && !i) text += '%' + 'p'.repeat(1024 * 1024) + '\n'
  }
  const table = text.length
  const size = options.linear ? 5 : offsets.length
  const rows = options.partial ? size - 1 : size
  if (options.badEntry) offsets[3]++
  if (options.streamOnly) return text + 'startxref\n' + offsets[5] + '\n%%EOF\n'
  const companion = options.hybrid ? ' /XRefStm ' + offsets[5] : ''
  text += 'xref\n0 ' + rows + '\n0000000000 65535 f \n' + offsets.slice(1, rows).map(entry).join('') +
    'trailer\n<< /Root 1 0 R /Size ' + size + companion + ' >>\nstartxref\n' +
    (options.linear && !options.main ? first : table) + '\n%%EOF\n'
  if (!options.linear) return text
  text = text.replace('/Prev 0000000000', '/Prev ' + pad(table + (options.badForward ? 1 : 0)))
  object(6, '<< /Producer (editor) >>')
  return text + 'xref\n6 1\n' + entry(offsets[6]) + 'trailer\n<< /Size 7 /Root 1 0 R /Prev ' +
    (first + (options.badPrev ? 1 : 0)) + ' >>\nstartxref\n' + text.length + '\n%%EOF\n'
}

async function accepted(bytes) {
  const { storage, hash, row, saved, files } = fixture(bytes)
  const pending = new Map()
  assert.equal(await storage.sha256File('copy', true, '', true), hash)
  assert.equal(await storage.verifyPdfRevision(row, 'copy', bytes.length, hash, pending, 'backup'), true)
  assert.equal(pending.size, 1)
  assert.equal(await storage.preserveLegacyPdfCopy(row, 'copy', bytes.length, hash), false)
  assert.equal(saved.size, 0)
  assert.equal(row.promotionDigest, undefined)
  assert.equal(files.get('copy'), bytes)
  return pending.get(row)
}

async function rejected(bytes, description) {
  const { storage, hash, row, saved } = fixture(bytes)
  const pending = new Map()
  await assert.rejects(storage.sha256File('copy', true, '', true), /Invalid or changed PDF/, description)
  assert.equal(await storage.verifyPdfRevision(row, 'copy', bytes.length, hash, pending, 'backup'), false, description)
  assert.equal(pending.size, 0)
  assert.equal(saved.size, 0)
}

test('a complete replacement table is authoritative over unused XRef streams across file reads', async () => {
  await accepted(document({ streams: 1 }))
  await accepted(document({ streams: 2, split: true }))
})

test('active or hybrid XRef errors, partial tables, corrupt data and truncated replacements remain blocked', async () => {
  for (const change of [{ streamOnly: true }, { hybrid: true }, { hybrid: true, unbound: true },
    { badEntry: true }, { partial: true }, { damaged: true }]) {
    await rejected(document({ streams: 1, ...change }), JSON.stringify(change))
  }
  await rejected(document({ streams: 2 }).slice(0, -7), 'missing EOF')
})

test('incremental edits of linearized files follow the selected first-page index and prove both revisions', async () => {
  const baseline = await accepted(document({ linear: true }))
  assert.equal(baseline.split('\n')[1].split(',').length, 2)
  for (const change of [{ main: true }, { badForward: true }, { badPrev: true }]) {
    await rejected(document({ linear: true, ...change }), JSON.stringify(change))
  }
})

test('a compact resource dictionary closes exactly once across the token buffer boundary', async () => {
  const head = '<< /Contents 4 0 R /Parent 2 0 R /MediaBox [0 0 100 100] /Resources << /Properties << /'
  for (const end of [255, 256, 257, 258]) {
    const page = head + 'a'.repeat(90) + ' 1 /' + 'b'.repeat(end - head.length - 90 - 4 - 6) + ' 1>>>>/Type/Page >>'
    assert.equal(page.indexOf('/Type/Page'), end)
    await accepted(document({ page }))
    await rejected(document({ page: page.replace('4 0 R', '9 0 R') }), 'missing page content')
  }
})
