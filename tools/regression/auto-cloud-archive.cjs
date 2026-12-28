'use strict'
// Keep the production JSONL writer, reader, organization tables and digest.
// Simulate only the HarmonyOS filesystem, clock and packaging boundaries.
const { test } = require('node:test')
const assert = require('node:assert/strict')
const { readFileSync } = require('node:fs')
const { join } = require('node:path')
const { createHash } = require('node:crypto')
const setup = readFileSync(join(__dirname, 'cloud-organize.cjs'), 'utf8').split("test('cloud JSONL")[0]
  .replace("code('transfer').split", "code('transfer').replace('return { db, rows, notes, files,', 'return { env, db, rows, notes, files,').split")
const peer = Function('require', '__dirname', setup + '\nreturn peer')(require, __dirname)
const hash = bytes => createHash('sha256').update(bytes).digest('hex')
const reading = page => ({ articleId: 1, currentPage: page, totalPages: 100, lastReadTime: page + 10,
  zoomScale: 1, viewMode: 'continuous', fitMode: 'width' })

function device(t) {
  const a = peer(t)
  const reads = []
  const stamps = new Map()
  a.scope = 'huawei|'
  a.env.PreferencesUtil.cloudTargetPrefix = () => a.scope
  a.storage.isExternalStorageAvailable = () => true
  // cloud-organize routes organization records to SQLite. Include pending
  // PDF versions in the same commit just like the PDF history fixture.
  const { archiveHint, legacyReceiptValues } = a.db
  const execute = a.db.store.executeSql
  a.db.archiveHint = key => key.startsWith('pdfVersion:') ?
    a.all('SELECT metadataValue FROM citeora_app_metadata WHERE metadataKey=?', key)[0]?.metadataValue ?? '' : archiveHint(key)
  a.db.legacyReceiptValues = prefix => prefix.startsWith('pdfVersion:') ?
    new Map(a.all('SELECT metadataKey, metadataValue FROM citeora_app_metadata WHERE metadataKey GLOB ?', prefix + '*')
      .map(row => [row.metadataKey.slice(prefix.length), row.metadataValue])) : legacyReceiptValues(prefix)
  a.db.store.executeSql = (sql, args) => sql.includes('citeora_app_metadata') &&
    args.some(s => String(s).startsWith('pdfVersion:')) ? a.run(sql, ...args) : execute(sql, args)
  a.env.fs.statSync = path => ({ size: a.files.get(path).length, ...stamps.get(path) })
  a.storage.sha256File = (path, fresh) => {
    assert.equal(fresh, true)
    reads.push(path)
    return hash(a.files.get(path))
  }
  a.env.zlib.compressFile = (_, zip) => a.files.set(zip, a.state.output)
  a.transfer.copyFileContents = (src, dst) => a.files.set(dst, a.files.get(src))
  a.storage.filesMatchBySha256 = (src, dst) => hash(a.files.get(src)) === hash(a.files.get(dst))
  a.pdf = (owner, id, primary = true) => {
    const path = 'local/' + id + '.pdf'
    const bytes = Buffer.alloc(512, parseInt(id[0], 16))
    const file = { itemId: owner, id, isPrimary: primary, path, fileName: id + '.pdf', createdTime: 1,
      fileSize: bytes.length, promotionDigest: hash(bytes) }
    a.files.set(path, bytes)
    a.attachments.push(file)
    stamps.set(path, { ino: BigInt('0x' + id), mtime: 3, ctime: 4, mtimeNs: 31n, ctimeNs: 41n })
    return file
  }
  a.saveCatalog = async (dirty = new Set(), success = true) => {
    reads.length = 0
    a.state.output = ''
    const context = { cacheDir: 'cache' }
    const result = dirty === null ?
      await a.transfer.exportLibraryFile('library.zip', context, 0, false, true, () => {}) :
      await a.transfer.exportAutoLibraryFile('library.zip', context, () => {}, dirty)
    assert.equal(result.success, success, result.message)
    return { result, dirty, reads: reads.slice().sort(), text: a.state.output, hash: result.contentSha }
  }
  a.stamps = stamps
  a.db.queryPdfReadingState = owner => owner === 1 ? a.state.reading : null
  return a
}

test('only unchanged pinned PDF bytes are reused while the entire catalog and every reader revision stay current', async t => {
  const a = device(t)
  a.add({ title: 'Paper', doi: '10.1/paper' })
  a.add({ title: 'Unchanged', doi: '10.1/unchanged' })
  const first = a.pdf(1, '11111111')
  const history = a.pdf(1, '22222222', false)
  const second = a.pdf(2, '33333333')
  const pending = hash('not downloaded')
  const prior = a.db.legacyReceiptValues
  a.db.legacyReceiptValues = prefix => prefix === 'pdfVersion:1:' ? new Map([
    [history.id, JSON.stringify({ digest: history.promotionDigest, archive: true, reading: reading(7) })],
    ['pending:' + pending, JSON.stringify({ digest: pending, archive: false, reading: reading(11) })]
  ]) : prior(prefix)
  const all = [first.path, history.path, second.path]
  const start = await a.saveCatalog()
  assert.deepEqual(start.reads, all)
  assert.equal(start.dirty.size, 0)
  const unchanged = await a.saveCatalog()
  assert.deepEqual(unchanged.reads, [])
  assert.equal(unchanged.text, start.text)
  Object.assign(a.state, { annotations: '[{"id":"new"}]', revision: 42, reading: reading(20) })
  a.db.insertCollection('Folder')
  a.run('INSERT INTO collection_articles VALUES (1,1)')
  a.run("INSERT INTO tags(name) VALUES ('Tag')")
  a.run('INSERT INTO article_tags VALUES (1,1)')
  a.db.insertNote(1, 'Note', 12, 12, 'text')
  const changed = await a.saveCatalog()
  assert.deepEqual(changed.reads, [])
  assert.notEqual(changed.hash, start.hash)
  assert.equal(changed.result.cloudItemCount, 2)
  assert.equal(changed.result.annotationRevisions.get(1), 42)
  const record = changed.text.trim().split('\n').map(JSON.parse).find(r => r.item?.sourceId === 1).item
  assert.deepEqual(record.collectionIds, [1])
  assert.equal(record.tags[0].name, 'Tag')
  assert.equal(record.notes[0].content, 'Note')
  assert.deepEqual(record.pdfVersions.map(v => v.reading.currentPage).sort((a, b) => a - b), [7, 11, 20])
  assert.equal(record.pdfVersions.find(v => v.digest === first.promotionDigest).marks.modifiedTime, 42)
  const manual = await a.saveCatalog(null)
  assert.deepEqual(manual.reads, all)
  assert.equal(manual.hash, changed.hash)
  assert.equal(manual.text, changed.text)
  assert.deepEqual((await a.saveCatalog(new Set([1]))).reads, [first.path, history.path])
})

test('stamp changes require a byte check, only changed or missing content adds a ZIP candidate', async t => {
  const a = device(t)
  a.add({ doi: '10.1/file' })
  const file = a.pdf(1, '11111111')
  await a.saveCatalog()
  for (const field of ['mtimeNs', 'ctimeNs', 'ino']) {
    a.stamps.get(file.path)[field]++
    const same = await a.saveCatalog()
    assert.deepEqual(same.reads, [file.path])
    assert.equal(same.dirty.size, 0)
  }
  a.files.set(file.path, Buffer.alloc(512, 3))
  a.stamps.get(file.path).ctimeNs++
  const changed = await a.saveCatalog()
  assert.deepEqual(changed.reads, [file.path])
  assert.deepEqual([...changed.dirty], [1])
  assert.equal(changed.result.cloudPrimaryHashes.size, 0)
  assert.ok(changed.text.includes(hash(a.files.get(file.path))))
  file.promotionDigest = hash(a.files.get(file.path))
  assert.deepEqual((await a.saveCatalog()).reads, [file.path])
  a.files.set(file.path, Buffer.alloc(512, 5))
  a.stamps.get(file.path).mtimeNs++
  file.promotionDigest = hash(a.files.get(file.path))
  assert.deepEqual([...(await a.saveCatalog()).dirty], [1], 'a new local pin does not hide a content change')
  a.files.delete(file.path)
  const missing = await a.saveCatalog()
  assert.deepEqual([...missing.dirty], [1])
  assert.ok(missing.text.includes(file.promotionDigest))
  a.files.set(file.path, Buffer.alloc(512, 5))
  assert.deepEqual((await a.saveCatalog()).reads, [file.path])
})

test('weak stamps, unpinned files, ownership changes, a different destination or database cannot authorize reuse', async t => {
  const a = device(t)
  a.add({ doi: '10.1/initial' })
  const file = a.pdf(1, '11111111')
  await a.saveCatalog()
  const strict = async () => assert.deepEqual((await a.saveCatalog()).reads, [file.path])
  const stat = a.stamps.get(file.path)
  for (const key of ['ctimeNs', 'mtimeNs', 'ino']) {
    const original = stat[key]
    delete stat[key]
    await strict()
    await strict()
    stat[key] = original
    await strict()
  }
  file.createdTime++
  await strict()
  file.id = '22222222'
  await strict()
  const oldPath = file.path
  file.path = 'moved.pdf'
  a.stamps.set(file.path, stat)
  a.files.set(file.path, a.files.get(oldPath))
  await strict()
  a.scope = 'webdav|another|'
  await strict()
  a.db.store = { ...a.db.store }
  await strict()
  delete file.promotionDigest
  await strict()
  await strict()
  file.promotionDigest = hash(a.files.get(file.path))
  await strict()
  a.add({ doi: '10.1/next' })
  file.itemId = 2
  await strict()
  file.fileSize++
  await strict()
  await strict()
})

test('an absent supplement schedules its ZIP without hashing unrelated files or changing the catalog', async t => {
  const a = device(t)
  a.add({ doi: '10.1/supplement' })
  const primary = a.pdf(1, '11111111')
  const extra = a.pdf(1, '22222222', false)
  const first = await a.saveCatalog()
  assert.deepEqual(first.reads, [primary.path])
  assert.equal(first.dirty.size, 0)
  a.files.delete(extra.path)
  const missing = await a.saveCatalog()
  assert.deepEqual(missing.reads, [])
  assert.deepEqual([...missing.dirty], [1])
  assert.equal(missing.hash, first.hash)
})

test('failed exports and files replaced during a check cannot seed the next automatic pass', async t => {
  const a = device(t)
  a.add({ doi: '10.1/retry' })
  const file = a.pdf(1, '11111111')
  const match = a.storage.filesMatchBySha256
  a.storage.filesMatchBySha256 = () => false
  await a.saveCatalog(new Set(), false)
  a.storage.filesMatchBySha256 = match
  assert.deepEqual((await a.saveCatalog()).reads, [file.path])
  const read = a.storage.sha256File
  a.storage.sha256File = (...args) => {
    a.stamps.get(file.path).ctimeNs++
    return read(...args)
  }
  const changed = await a.saveCatalog(new Set([1]), false)
  assert.match(changed.result.message, /PDF 版本已变化/)
  a.storage.sha256File = read
  assert.deepEqual((await a.saveCatalog()).reads, [file.path])
  a.storage.filesMatchBySha256 = (...args) => {
    a.scope = 'webdav|new|'
    return match(...args)
  }
  const switched = await a.saveCatalog(new Set(), false)
  assert.match(switched.result.message, /Cloud target changed/)
  a.scope = 'huawei|'
  a.storage.filesMatchBySha256 = match
  assert.deepEqual((await a.saveCatalog()).reads, [file.path])
})

test('even a cache hit checks the current pin and bytes after the final attachment query', async t => {
  for (const change of ['pin', 'bytes']) {
    const a = device(t)
    a.add({ doi: '10.1/race' })
    const file = a.pdf(1, '11111111')
    await a.saveCatalog()
    let calls = 0
    a.db.queryAttachmentsByItemId = () => {
      if (++calls === 2) {
        if (change === 'pin') file.promotionDigest = hash('a new pin')
        else a.stamps.get(file.path).mtimeNs++
      }
      return [{ ...file }]
    }
    const raced = await a.saveCatalog(new Set(), false)
    assert.deepEqual(raced.reads, [])
    assert.deepEqual([...raced.dirty], [1])
    assert.match(raced.result.message, /PDF 版本已变化/)
    assert.deepEqual((await a.saveCatalog()).reads, [file.path])
  }
})

test('a primary-only cloud merge still verifies the primary twice and scans supplements when a version needs one', async t => {
  const a = device(t), b = device(t)
  a.add({ doi: '10.1/versions' })
  b.add({ doi: '10.1/versions' })
  a.pdf(1, '11111111')
  const current = b.pdf(1, '11111111')
  const other = b.pdf(1, '22222222', false)
  const reads = []
  const read = b.storage.sha256File
  b.storage.sha256File = (path, ...rest) => {
    reads.push(path)
    return read(path, ...rest)
  }
  await b.receive(await a.saveCatalog())
  assert.deepEqual(reads, [current.path, current.path])
  reads.length = 0
  a.pdf(1, '22222222', false)
  a.run('INSERT INTO citeora_app_metadata VALUES (?,?)', 'pdfVersion:1:' + other.id,
    JSON.stringify({ digest: other.promotionDigest, archive: true, reading: reading(18) }))
  await b.receive(await a.saveCatalog())
  assert.deepEqual(reads, [current.path, current.path, other.path])
  assert.equal((await b.db.pdfVersionData(1, other.id)).reading.currentPage, 18)
})

test('committed cloud inserts return local IDs and separate PDF signals from metadata-only entries and matches', async t => {
  const a = device(t), b = device(t)
  a.add({ title: 'matched', doi: '10.1/existing' })
  a.add({ title: 'PDF', doi: '10.1/withpdf' })
  a.add({ title: 'Metadata', doi: '10.1/metadata' })
  a.pdf(2, '22222222')
  b.add({ title: 'local', doi: '10.1/local' })
  b.add({ title: 'matched', doi: '10.1/existing' })
  const archive = await a.saveCatalog()
  const received = await b.receive(archive)
  const ids = new Map([...b.rows].map(([id, row]) => [row.doi, id]))
  assert.deepEqual(new Set(received.cloudNewIds), new Set([ids.get('10.1/withpdf'), ids.get('10.1/metadata')]))
  assert.deepEqual(received.cloudPdfIds, [ids.get('10.1/withpdf')])
  const replay = await b.receive(archive)
  assert.deepEqual(replay.cloudNewIds, [])
  assert.deepEqual(replay.cloudPdfIds, [])
  const c = device(t)
  c.state.sync = false
  const failed = await c.receive(archive, [], false, false)
  assert.deepEqual(failed.cloudNewIds, [])
  assert.deepEqual(failed.cloudPdfIds, [])
  const restored = await device(t).receive(archive, [], true)
  assert.deepEqual(restored.cloudNewIds, [])
  assert.deepEqual(restored.cloudPdfIds, [])
})

test('legacy JSON and JSONL inserts retain original file hints even without activeDigest', async t => {
  for (const legacy of [true, false]) {
    const a = device(t)
    const items = [{ filePath: 'Storage/12345678/test.pdf' }, { hasPrimaryAttachment: true }, {}].map((fields, n) =>
      ({ item: a.make({ doi: '10.1/legacy' + n, ...fields }), attachments: [], tags: [], notes: [], collectionIds: [] }))
    const header = { kind: 'citeora-library', schemaVersion: legacy ? 1 : 2 }
    if (legacy) {
      a.files.set('root/library.json', JSON.stringify({ ...header, items, collections: [] }))
      a.transfer.readMetadataText = path => a.files.get(path)
    } else {
      a.files.set('root/library.jsonl', 'in memory')
      const lines = [{ recordType: 'header', ...header }, ...items.map(item => ({ recordType: 'item', item })),
        { recordType: 'end', itemCount: items.length, attachmentCount: 0 }]
      a.transfer.readJsonlRecords = async (_, visit) => {
        for (const [i, row] of lines.entries()) await visit(JSON.stringify(row), i + 1)
      }
    }
    const result = await a.transfer.importLibrary('root', {}, false, false, undefined, undefined, undefined, [])
    assert.ok(result.success, result.message)
    assert.deepEqual(result.cloudNewIds, [1, 2, 3])
    assert.deepEqual(result.cloudPdfIds, [1, 2])
  }
})

// Enter through the public file API so a missing auto flag anywhere between
// the ZIP entry point, the JSONL decoder and the merge is observable.
function receiver(t) {
  const b = device(t)
  const reads = [], batches = []
  const digest = b.storage.sha256File
  b.storage.sha256File = (path, ...args) => {
    reads.push(path)
    return digest(path, ...args)
  }
  b.env.zlib.decompressFile = (zip, root) => b.files.set(root + '/library.jsonl', b.files.get(zip))
  b.transfer.findArchivePackageRoot = root => root
  b.transfer.readJsonlRecords = async (path, visit) => {
    for (const [i, row] of b.files.get(path).trim().split('\n').entries()) await visit(row, i + 1)
  }
  b.db.queryAttachmentsByItemIds = ids => {
    batches.push(ids.length)
    return new Map(ids.map(id => [id, b.db.queryAttachmentsByItemId(id)]))
  }
  b.pull = async (archive, dirty = new Set(), success = true) => {
    reads.length = batches.length = 0
    b.files.set('incoming', archive.text)
    const result = await b.transfer.importLibraryFile('incoming', { cacheDir: 'cache' }, true, '', undefined,
      false, undefined, undefined, [], undefined, '', '', '', dirty !== null, dirty ?? undefined)
    assert.equal(result.success, success, result.message)
    if (success) assert.equal(result.contentSha, archive.hash)
    return { result, reads: reads.slice(), batches: batches.slice() }
  }
  return b
}

test('one new paper among 322 previously verified PDFs needs no unchanged PDF reads on the receiving device', async t => {
  const a = device(t), b = receiver(t)
  for (let n = 1; n <= 323; n++) {
    for (const d of n <= 322 ? [a, b] : [a]) {
      d.add({ title: 'Paper ' + n, doi: '10.1/paper' + n })
      const file = d.pdf(n, (10000000 + n).toString(16).padStart(8, '0'))
      d.files.get(file.path).writeUInt32BE(n, 4)
      file.promotionDigest = hash(d.files.get(file.path))
    }
  }
  assert.equal((await b.saveCatalog(null)).reads.length, 322)
  const archive = await a.saveCatalog()
  const merged = await b.pull(archive)
  assert.deepEqual(merged.reads, [])
  assert.deepEqual(merged.batches, [200, 122])
  assert.equal(merged.result.merged, 322)
  assert.deepEqual(merged.result.cloudNewIds, [323])
  assert.deepEqual(merged.result.cloudPdfIds, [323])
  assert.equal((await b.db.pendingPdfVersions(323))[0].cloud, true)
  const again = await b.saveCatalog()
  assert.deepEqual(again.reads, [])
  assert.equal(again.result.cloudItemCount, 323)
})

test('a cold receiver verifies once, while dirty, unpinned, changed, weak and manual merges stay strict', async t => {
  const a = device(t), b = receiver(t)
  for (const d of [a, b]) d.add({ doi: '10.1/auto-import' })
  a.pdf(1, '11111111')
  const file = b.pdf(1, '11111111')
  const archive = await a.saveCatalog()
  assert.deepEqual((await b.pull(archive)).reads, [file.path])
  assert.deepEqual((await b.saveCatalog()).reads, [], 'a committed cold check also covers the following export')
  assert.deepEqual((await b.pull(archive)).reads, [])
  const twice = [file.path, file.path]
  assert.deepEqual((await b.pull(archive, null)).reads, twice)
  assert.deepEqual((await b.pull(archive, new Set([1]))).reads, twice)
  b.scope = 'webdav|other|'
  assert.deepEqual((await b.pull(archive)).reads, [file.path])
  b.db.store = { ...b.db.store }
  assert.deepEqual((await b.pull(archive)).reads, [file.path])
  b.stamps.get(file.path).ctimeNs++
  assert.deepEqual((await b.pull(archive)).reads, twice)
  delete b.stamps.get(file.path).ctimeNs
  assert.deepEqual((await b.pull(archive)).reads, twice)
  b.stamps.get(file.path).ctimeNs = 41n
  delete file.promotionDigest
  assert.deepEqual((await b.pull(archive)).reads, twice)
  file.promotionDigest = hash(b.files.get(file.path))
  a.files.set(file.path, Buffer.alloc(512, 4))
  a.attachments[0].promotionDigest = hash(a.files.get(file.path))
  a.stamps.get(file.path).mtimeNs++
  const next = await a.saveCatalog(new Set([1]))
  assert.deepEqual((await b.pull(next)).reads, twice)
})

test('a last-minute attachment or target change aborts the cached merge before committing the reader queue', async t => {
  for (const change of ['bytes', 'primary', 'scope']) {
    const a = device(t), b = receiver(t)
    for (const d of [a, b]) {
      d.add({ doi: '10.1/auto-race' })
      d.pdf(1, '11111111')
    }
    a.add({ doi: '10.1/extra' })
    a.pdf(2, '22222222')
    const archive = await a.saveCatalog()
    await b.saveCatalog(null)
    const file = b.attachments[0]
    let commits = 0
    const commit = b.db.commitArchiveSubscriptions
    b.db.commitArchiveSubscriptions = (...args) => { commits++; return commit(...args) }
    b.storage.syncLibraryStructure = () => {
      if (change === 'bytes') b.stamps.get(file.path).mtimeNs = 50n
      if (change === 'primary') file.id = '33333333'
      if (change === 'scope') b.scope = 'webdav|other|'
      return true
    }
    const failed = await b.pull(archive, new Set(), false)
    assert.match(failed.result.message, /PDF 版本已变化|Cloud target changed/)
    assert.equal(commits, 0)
    assert.deepEqual(failed.result.cloudNewIds, [])
    assert.equal((await b.db.pendingPdfVersions(2)).length, 0)
    assert.equal(b.rows.size, 1)
  }
})

test('a failed transaction never publishes a cold import proof', async t => {
  const a = device(t), b = receiver(t)
  for (const d of [a, b]) {
    d.add({ doi: '10.1/auto-abort' })
    d.pdf(1, '11111111')
  }
  const archive = await a.saveCatalog()
  const commit = b.db.commitArchiveSubscriptions
  b.db.commitArchiveSubscriptions = () => { throw Error('commit refused') }
  const failed = await b.pull(archive, new Set(), false)
  assert.match(failed.result.message, /commit refused/)
  b.db.commitArchiveSubscriptions = commit
  assert.equal((await b.pull(archive)).reads.length, 1)
  assert.equal((await b.pull(archive)).reads.length, 0)
})

test('a PDF changed while fetching a later verification page cannot authorize the whole merge', async t => {
  const a = device(t), b = receiver(t)
  for (let n = 1; n <= 202; n++) {
    for (const d of [a, b]) {
      d.add({ title: 'Paper ' + n, doi: '10.1/page' + n })
      d.pdf(n, (10000000 + n).toString(16).padStart(8, '0'))
    }
  }
  const archive = await a.saveCatalog()
  const batch = b.db.queryAttachmentsByItemIds
  let previous, commits = 0
  const commit = b.db.commitArchiveSubscriptions
  b.db.commitArchiveSubscriptions = (...args) => { commits++; return commit(...args) }
  b.db.queryAttachmentsByItemIds = async ids => {
    if (!previous) previous = b.attachments.find(file => file.itemId === ids[0])
    else {
      b.files.set(previous.path, Buffer.alloc(previous.fileSize, 7))
      b.stamps.get(previous.path).ctimeNs++
    }
    return batch(ids)
  }
  const failed = await b.pull(archive, new Set(), false)
  assert.deepEqual(failed.batches, [200, 2])
  assert.match(failed.result.message, /PDF 版本已变化/)
  assert.equal(commits, 0)
})

function removedSupplement(device, digest, state = {}) {
  device.run('INSERT OR REPLACE INTO citeora_app_metadata VALUES (?,?)', 'pdfVersion:1:pending:' + digest,
    JSON.stringify({ archive: false, cloud: false, removedSupplement: true, digest, marks: null, reading: null, ...state }))
}

test('an old supplement offer cannot undo a local removal or suppress a distinct new supplement', async t => {
  const a = device(t), b = device(t)
  for (const d of [a, b]) {
    d.add({ doi: '10.1/removed' })
    d.pdf(1, '11111111')
  }
  const old = a.pdf(1, '22222222', false)
  const fresh = a.pdf(1, '33333333', false)
  removedSupplement(b, old.promotionDigest, { reading: reading(9) })
  const catalog = await a.saveCatalog()
  await b.receive(catalog)
  await b.receive(catalog)
  const queue = await b.db.pendingPdfVersions(1)
  assert.deepEqual(queue.filter(v => v.cloud).map(v => v.digest), [fresh.promotionDigest])
  assert.equal(queue.find(v => v.digest === old.promotionDigest).reading.currentPage, 9)
  const sent = await b.saveCatalog()
  assert.ok(!sent.text.includes('removedSupplement'))
  const item = sent.text.trim().split('\n').map(JSON.parse).find(r => r.item).item
  assert.deepEqual(item.supplementDigests, [fresh.promotionDigest])
  assert.equal(item.pdfVersions.find(v => v.digest === old.promotionDigest).reading.currentPage, 9)
  const restored = b.pdf(1, '2222eeee', false)
  await b.receive(catalog)
  assert.equal((await b.db.pdfVersionData(1, restored.id)).reading.currentPage, 9)
  assert.equal(await b.db.pdfVersionData(1, 'pending:' + old.promotionDigest), null)
})

test('an old per-item ZIP validates every source but cannot install an explicitly removed supplement', async t => {
  const b = device(t)
  b.add({ doi: '10.1/zip' })
  b.pdf(1, '11111111')
  b.storage.sha256File = path => hash(b.files.get(path))
  let serial = 0
  b.storage.generateHexId = () => '99' + String(++serial).padStart(6, '0')
  const entries = [2, 3].map(value => {
    const id = String(value).repeat(8)
    const bytes = Buffer.alloc(512, value)
    const relativePath = 'files/' + id + '/supplement.pdf'
    b.files.set('root/' + relativePath, bytes)
    return { relativePath, sha256: hash(bytes), attachment: { id, itemId: 1, fileSize: 512,
      fileName: id + '.pdf', createdTime: 1, isPrimary: false } }
  })
  removedSupplement(b, entries[0].sha256)
  const item = b.rows.get(1)
  const merged = await b.transfer.mergeZipAttachments({ item, attachments: entries }, item, 'root', {})
  assert.ok(merged.success, merged.message)
  assert.equal(merged.attachments, 1)
  assert.equal(merged.pdfAttachmentReferences, 1)
  assert.equal(b.attachments.length, 2)
  assert.equal(hash(b.files.get(b.attachments[1].path)), entries[1].sha256)
  b.files.set('root/' + entries[0].relativePath, Buffer.alloc(512, 4))
  await assert.rejects(b.transfer.mergeZipAttachments({ item, attachments: [entries[0]] }, item, 'root', {}))
})

test('a local deletion committed after the ZIP digest check wins over a concurrent stale import', async t => {
  const b = device(t)
  b.add({ doi: '10.1/zip-race' })
  b.pdf(1, '11111111')
  b.storage.sha256File = path => hash(b.files.get(path))
  b.storage.generateHexId = () => '99999999'
  const item = b.rows.get(1), bytes = Buffer.alloc(512, 2), digest = hash(bytes)
  const relativePath = 'files/22222222/supplement.pdf'
  b.files.set('root/' + relativePath, bytes)
  const entry = { relativePath, sha256: digest, attachment: { id: '22222222', itemId: 1, isPrimary: false,
    fileName: 'supplement.pdf', fileSize: bytes.length, createdTime: 1 } }
  const insert = b.db.insertAttachment
  b.db.insertAttachment = (...args) => {
    removedSupplement(b, digest)
    return insert(...args)
  }
  const record = { item, attachments: [entry], pdfVersions: [{ digest, archive: false, marks: null, reading: null }] }
  await assert.rejects(b.transfer.mergeZipAttachments(record, item, 'root', {}), /PDF 历史版本已变化/)
  assert.equal(b.attachments.length, 1)
  assert.equal((await b.db.pdfVersionData(1, 'pending:' + digest)).removedSupplement, true)
})

test('a ZIP accepts a legacy store without version hints but fails on a real hint read error', async t => {
  const b = device(t)
  b.add({ doi: '10.1/zip-legacy' })
  b.pdf(1, '11111111')
  b.storage.sha256File = path => hash(b.files.get(path))
  b.storage.generateHexId = () => '99999999'
  const item = b.rows.get(1), bytes = Buffer.alloc(512, 2)
  const relativePath = 'files/22222222/supplement.pdf'
  b.files.set('root/' + relativePath, bytes)
  const entry = { relativePath, sha256: hash(bytes), attachment: { id: '22222222', itemId: 1, isPrimary: false,
    fileName: 'supplement.pdf', fileSize: bytes.length, createdTime: 1 } }
  const merge = () => b.transfer.mergeZipAttachments({ item, attachments: [entry] }, item, 'root', {})
  b.db.archiveHint = async () => { throw Error('version hint read failed') }
  await assert.rejects(merge(), /version hint read failed/)
  assert.equal(b.attachments.length, 1)
  b.db.archiveHint = undefined
  assert.equal((await merge()).attachments, 1)
  assert.equal(b.attachments.length, 2)
})
