// Read the production ArkTS with the browser suite's in-memory RDB adapter.
// No application directory, user database, cloud credentials or network calls.
'use strict'
const { test } = require('node:test')
const assert = require('node:assert/strict')
const { readFileSync } = require('node:fs')
const { join } = require('node:path')
const source = readFileSync(join(__dirname, 'browser.cjs'), 'utf8')
const sqlite = Function('require', '__dirname',
  source.slice(0, source.indexOf('for (const first of')) +
  source.slice(source.indexOf('function sqlite(t)'), source.indexOf("test('attachment, path")) +
  '\nreturn sqlite')(require, __dirname)
const hw = 'huawei|', dav = 'webdav|' + '2'.repeat(32) + '|'
const sha = 'a'.repeat(64), bytes = 'b'.repeat(64)
const file = id => ({ id: id.toString(16).padStart(8, '0'), itemId: id, fileName: 'paper.pdf',
  fileSize: 512, isPrimary: true, mimeType: 'application/pdf', relativePath: 'Storage/' + id + '/paper.pdf',
  promotionDigest: '', createdTime: 50 })

function fixture(t) {
  const f = sqlite(t), { D, db } = f
  db.exec('DELETE FROM local_articles')
  const article = db.prepare('INSERT INTO local_articles(id,deletedAt) VALUES(?,?)')
  const add = db.prepare('INSERT INTO attachments(id,itemId,isPrimary) VALUES(?,?,1)')
  const meta = db.prepare('INSERT OR REPLACE INTO citeora_app_metadata(metadataKey,metadataValue) VALUES(?,?)')
  const event = db.prepare("INSERT INTO cloud_sync_events(itemId,attachmentId,operation,createdAt,status) VALUES(?,?,?,?,'pending')")
  let calls = 0
  const query = D.store.querySql
  D.store.querySql = (...args) => { calls++; return query(...args) }
  return { ...f,
    queries: () => calls,
    paper(id, hasFile = true, removed = false) {
      article.run(id, removed ? 2000 : 0)
      if (hasFile) add.run(file(id).id, id)
    },
    queue(id, op, attachmentId = '', at = 1000) { return event.run(id, attachmentId, op, at).lastInsertRowid },
    async receipt(id, { scope = hw, status = 'synced', original = false, path,
      digest = scope === hw ? sha + ':' + bytes : sha, tag = '"512-9-33"', key = 'doi:' + id } = {}) {
      const name = original ? 'preserved-' + id.toString(16).padStart(64, '0') : id.toString(16).padStart(16, '0')
      const target = scope + (path || 'attachments/' + name + '.zip')
      await D.upsertCloudSyncObject(target, id, key, '', '', target, digest, 22, status, tag)
      return target
    },
    version(id, change = { cloud: true }, suffix = sha) {
      const value = typeof change === 'string' ? change : JSON.stringify({ digest: suffix, ...change })
      meta.run('pdfVersion:' + id + ':pending:' + suffix, value)
    },
    pending: () => db.prepare("SELECT id FROM cloud_sync_events WHERE status='pending' ORDER BY id").all().map(r => r.id)
  }
}

test('reading progress alone saves without scheduling a cloud upload', async t => {
  const f = fixture(t)
  f.paper(1)
  f.paper(2, false)
  const before = f.bag.cloudSyncDataVersion
  const state = { articleId: 1, currentPage: 8, totalPages: 42, zoomScale: 1, lastReadTime: 100 }
  await f.D.savePdfReadingState(state, file(1).id)
  await f.D.savePdfReadingState({ ...state, articleId: 2 })
  assert.deepEqual(f.db.prepare('SELECT currentPage FROM pdf_reading_states ORDER BY articleId').all().map(x => x.currentPage), [8, 8])
  assert.deepEqual(f.pending(), [])
  assert.equal(f.bag.cloudSyncDataVersion, before)
})

test('only attachment edits, restorations and missing receipts enter the file queue', async t => {
  const f = fixture(t)
  for (let id = 1; id <= 13; id++) {
    f.paper(id)
    if (id !== 1) await f.receipt(id, { original: id === 11 })
  }
  f.queue(2, 'create', 'new-file')
  f.queue(2, 'update', 'new-file')
  f.queue(3, 'delete', 'old-file')
  f.queue(4, 'restore')
  f.queue(5, 'update')
  f.queue(6, 'create')
  for (const [i, op] of ['metadata', 'details', 'move', 'annotation', 'reading'].entries()) f.queue(7 + i, op)
  f.queue(12, 'update', 'promoted')
  const last = f.queue(12, 'update')
  const work = await f.D.cloudAutoWork(hw)
  assert.deepEqual(work.uploadIds, [1, 2, 3, 4, 12])
  assert.deepEqual(work.identityIds, [5, 6])
  assert.equal(work.eventId, last)
  assert.equal(work.hasChanges, true)
  assert.equal(work.deleted, 0)
  assert.deepEqual(work.downloadIds, [])
  assert.deepEqual(work.remoteIds, [])
})

test('staged and pending survive service restart, alternate targets and preserved packages stay isolated', async t => {
  const f = fixture(t)
  for (let id = 1; id <= 5; id++) f.paper(id)
  const synced = await f.receipt(1)
  const staged = await f.receipt(2, { status: 'staged', original: true })
  await f.receipt(2)
  await f.receipt(3, { status: 'pending' })
  await f.receipt(4, { original: true })
  await f.receipt(1, { status: 'staged', scope: dav })
  await f.receipt(5, { scope: dav })
  const { D } = sqlite(t)
  D.store = f.D.store
  assert.equal((await D.queryZipReceipt(synced)).itemId, 1)
  assert.equal(await D.queryZipReceipt(staged), null)
  assert.equal((await D.queryZipReceipt(staged, true)).itemId, 2)
  const hwWork = await D.cloudAutoWork(hw)
  assert.equal(hwWork.hasChanges, false)
  assert.equal(hwWork.eventId, 0)
  assert.deepEqual(hwWork.uploadIds, [2, 3, 5])
  assert.deepEqual((await D.cloudAutoWork(dav)).uploadIds, [1, 2, 3, 4])
  await f.receipt(2, { original: true })
  await f.receipt(3)
  assert.deepEqual((await D.cloudAutoWork(hw)).uploadIds, [5])
})

test('legacy, unversioned, wrong-path or incomplete receipts cannot hide a required upload', async t => {
  const f = fixture(t)
  for (let id = 1; id <= 9; id++) f.paper(id)
  await f.receipt(1, { digest: sha })
  await f.receipt(2, { tag: '' })
  await f.receipt(3, { tag: 'W/"version"' })
  await f.receipt(4, { path: 'mirror/folder.zip' })
  await f.receipt(5, { path: 'attachments/preserved-bad.zip' })
  await f.receipt(6, { digest: sha + ':' + 'x'.repeat(64) })
  await f.receipt(7, { key: '' })
  await f.receipt(8, { original: true })
  await f.receipt(9)
  assert.deepEqual((await f.D.cloudAutoWork(hw)).uploadIds, [1, 2, 3, 4, 5, 6, 7])
})

test('entity tags with control characters are not valid confirmation receipts', async t => {
  const f = fixture(t)
  const tags = ['"before\tafter"', '"before\nafter"', '"before\x7fafter"', '"before"\x00after', '"valid"']
  for (const [index, tag] of tags.entries()) {
    f.paper(index + 1)
    await f.receipt(index + 1, { tag })
  }
  assert.deepEqual((await f.D.cloudAutoWork(hw)).uploadIds, [1, 2, 3, 4])
})

test('pending remote PDF states route by presence of any attachment, ignoring history and trash', async t => {
  const f = fixture(t)
  for (let i = 1; i <= 12; i++) f.paper(i, i === 2 || i === 3, i === 3 || i === 5)
  await f.receipt(2)
  f.version(1)
  f.version(1, { cloud: true }, bytes)
  f.version(2)
  f.version(3)
  f.version(4, { preservedPdfProof: sha + ':' + bytes })
  f.version(5)
  f.version(6, { archive: true })
  f.version(7, { cloud: false, reading: { currentPage: 2 } })
  f.version(8, { preservedPdfProof: bytes + ':' + sha })
  f.version(9, { digest: bytes, cloud: true })
  f.version(10, { cloud: true }, 'bad')
  f.version(11, { notes: { cloud: true } })
  f.version(12, { cloud: 'true' })
  f.version(101)
  const work = await f.D.cloudAutoWork(hw)
  assert.deepEqual(work.uploadIds, [])
  assert.deepEqual(work.downloadIds, [1, 4])
  assert.deepEqual(work.remoteIds, [2])
  assert.equal(work.hasChanges, false)
})

test('queued PDF versions are deduplicated in numeric article order for stable paging', async t => {
  const f = fixture(t)
  for (const id of [2, 3, 13, 12, 20, 21]) {
    f.paper(id, !!(id % 2))
    f.version(id)
    f.version(id, { cloud: true }, bytes)
  }
  const work = await f.D.cloudAutoWork(hw)
  assert.deepEqual(work.downloadIds, [2, 12, 20])
  assert.deepEqual(work.remoteIds, [3, 13, 21])
})

test('deleting the last attachment never schedules its old cloud copy, even after acknowledgment', async t => {
  const f = fixture(t)
  f.paper(1)
  f.paper(2, false)
  f.paper(3, true, true)
  f.paper(4, false, true)
  for (let i = 1; i <= 4; i++) f.version(i)
  await f.receipt(1)
  await f.D.deleteAttachment(file(1).id)
  f.queue(2, 'delete')
  f.queue(3, 'delete')
  f.queue(3, 'delete')
  f.queue(4, 'delete', 'other-file')
  f.queue(5, 'delete')
  const work = await f.D.cloudAutoWork(hw)
  assert.deepEqual(work.uploadIds, [])
  assert.deepEqual(work.downloadIds, [])
  assert.equal(work.deleted, 2)
  await f.D.completeCloudSyncEventsCreatedBefore(Date.now(), work.eventId)
  assert.equal((await f.D.cloudAutoWork(hw)).deleted, 0)
  assert.deepEqual((await f.D.cloudAutoWork(hw)).downloadIds, [])
  f.queue(1, 'restore')
  assert.deepEqual((await f.D.cloudAutoWork(hw)).downloadIds, [1])
})

test('legacy downloads exclude deleted files before and after acknowledgment and keep queue order', async t => {
  const f = fixture(t)
  for (let i = 1; i <= 8; i++) f.paper(i, i === 2 || i === 4, i === 3)
  await f.D.deleteAttachment(file(4).id)
  f.queue(5, 'delete', 'other')
  f.queue(5, 'update')
  f.queue(6, 'delete', 'prior')
  f.queue(6, 'restore')
  f.queue(7, 'delete', 'prior')
  f.queue(7, 'create', 'next')
  f.queue(8, 'delete')
  const mixed = [6, 1, 7, 6, 1, 8, 5, 3, 4, 2, 99, 0, -1, 1.5, NaN, Infinity, 2 ** 53, '4', null]
  const before = f.queries()
  assert.deepEqual(await f.D.filterLegacyCloudDownloads([]), [])
  assert.deepEqual(await f.D.filterLegacyCloudDownloads([0, -1, NaN]), [])
  assert.equal(f.queries(), before)
  assert.deepEqual(await f.D.filterLegacyCloudDownloads(mixed), [6, 1, 7])
  await f.D.completeCloudSyncEventsCreatedBefore(Date.now())
  assert.deepEqual(await f.D.filterLegacyCloudDownloads(mixed), [6, 1, 7])
  f.queue(4, 'restore')
  f.queue(7, 'delete', 'next')
  assert.deepEqual(await f.D.filterLegacyCloudDownloads(mixed), [6, 1, 4])
})

test('legacy queue queries are batched across 1,005 candidates with no per-paper queries', async t => {
  const f = fixture(t)
  const ids = Array.from({length: 1005}, (_, i) => 1005 - i)
  for (const id of ids) f.paper(id, id === 500, id === 501)
  f.queue(1, 'delete', 'last')
  const before = f.queries()
  const output = await f.D.filterLegacyCloudDownloads(ids.concat(ids))
  assert.deepEqual(output, ids.filter(id => ![1, 500, 501].includes(id)))
  assert.ok(f.queries() - before <= 4)
})

test('partial attachment acknowledgment only completes the published file events within both boundaries', async t => {
  const f = fixture(t)
  for (let i = 1; i <= 3; i++) {
    f.paper(i)
    await f.receipt(i)
  }
  const kept = ['create', 'update', 'delete', 'metadata', 'move', 'annotation', 'reading', 'details']
    .map(op => f.queue(1, op))
  kept.push(f.queue(1, 'annotation', 'mark'), f.queue(1, 'details', 'not-a-file-change'))
  kept.push(f.queue(3, 'create', 'unconfirmed'), f.queue(3, 'restore'))
  kept.push(f.queue(1, 'create', 'late-clock', 1001))
  f.queue(1, 'create', 'one')
  f.queue(1, 'delete', 'prior')
  f.queue(2, 'restore')
  const boundary = f.queue(1, 'update', 'one')
  kept.push(f.queue(1, 'update', 'after'), f.queue(2, 'delete', 'clock-rollback', 900))
  const before = f.pending()
  for (const args of [[[], 1000, boundary], [[0, -1, NaN], 1000, boundary],
    [[1], 0, boundary], [[1], NaN, boundary], [[1], 1000, 0], [[1], 1000, Infinity]]) {
    await f.D.completePublishedAttachments(...args)
  }
  assert.deepEqual(f.pending(), before)
  await f.D.completePublishedAttachments([2, 1, 1, 0, '3'], 1000, boundary)
  assert.deepEqual(f.pending(), kept)
  await f.D.completePublishedAttachments([1, 2], 1000, boundary)
  assert.deepEqual(f.pending(), kept)
  assert.deepEqual((await f.D.cloudAutoWork(hw)).uploadIds, [1, 2, 3])
})

test('partial attachment acknowledgment is atomic across batches, leaving only failed owners for retry', async t => {
  const f = fixture(t)
  const ids = Array.from({ length: 503 }, (_, i) => i + 1)
  for (const id of ids) f.queue(id, 'create', 'file')
  const boundary = f.queue(504, 'update', 'retry')
  const before = f.pending()
  f.db.exec("CREATE TRIGGER fail_batch BEFORE UPDATE ON cloud_sync_events WHEN OLD.itemId=501 BEGIN SELECT RAISE(ABORT,'busy'); END")
  await assert.rejects(f.D.completePublishedAttachments(ids, 1000, boundary), /busy/)
  assert.deepEqual(f.pending(), before)
  f.db.exec('DROP TRIGGER fail_batch')
  await f.D.completePublishedAttachments(ids, 1000, boundary)
  assert.deepEqual(f.pending(), [boundary])
})

test('restart after partial publication queues the unconfirmed PDF without reopening the other packages', async t => {
  const f = fixture(t)
  for (let i = 1; i <= 3; i++) {
    f.paper(i)
    await f.receipt(i, { status: i === 2 ? 'staged' : 'synced' })
    f.queue(i, 'update', file(i).id)
  }
  const work = await f.D.cloudAutoWork(hw)
  assert.deepEqual(work.uploadIds, [1, 2, 3])
  await f.D.completePublishedAttachments([1, 3], 1000, work.eventId)
  const { D } = sqlite(t)
  D.store = f.D.store
  const retry = await D.cloudAutoWork(hw)
  assert.deepEqual(retry.uploadIds, [2])
  assert.equal(retry.hasChanges, true)
  await f.receipt(2)
  await D.completePublishedAttachments([2], 1000, retry.eventId)
  assert.deepEqual((await D.cloudAutoWork(hw)).uploadIds, [])
  assert.deepEqual(f.pending(), [])
})

test('a delayed publication consumes only the captured time and event ID, including the zero boundary', async t => {
  const f = fixture(t)
  const id = f.queue(1, 'update')
  const laterClock = f.queue(1, 'create', 'later', 1001)
  const sameTime = f.queue(1, 'update')
  const clockBack = f.queue(1, 'update', '', 900)
  await f.D.completeCloudSyncEventsCreatedBefore(1000, 0)
  assert.deepEqual(f.pending(), [id, laterClock, sameTime, clockBack])
  await f.D.completeCloudSyncEventsCreatedBefore(1000, laterClock)
  assert.deepEqual(f.pending(), [laterClock, sameTime, clockBack])
  await f.D.completeCloudSyncEventsCreatedBefore(1000)
  assert.deepEqual(f.pending(), [laterClock])
})

test('a snapshot waits for rollback and a concurrent attachment edit remains for the next round', async t => {
  const f = fixture(t)
  f.paper(1)
  await f.receipt(1)
  let release, announce
  const pause = new Promise(resolve => { release = resolve })
  const started = new Promise(resolve => { announce = resolve })
  const rollback = assert.rejects(f.D.runTransaction(async () => {
    f.queue(1, 'delete', 'previous')
    announce()
    await pause
    throw Error('failed edit')
  }), /failed edit/)
  await started
  const snapshot = f.D.cloudAutoWork(hw)
  const later = f.D.recordCloudSyncEvent(1, 'next', 'update')
  await new Promise(resolve => setImmediate(resolve))
  release()
  const [work] = await Promise.all([snapshot, rollback, later])
  assert.equal(work.hasChanges, false)
  assert.deepEqual(work.uploadIds, [])
  await f.D.completeCloudSyncEventsCreatedBefore(Date.now(), work.eventId)
  const next = await f.D.cloudAutoWork(hw)
  assert.equal(next.hasChanges, true)
  assert.deepEqual(next.uploadIds, [1])
})

test('ordinary completion leaves annotation revisions for exact publication confirmation', async t => {
  const f = fixture(t)
  f.paper(1, false)
  const mark = f.queue(1, 'annotation')
  f.db.prepare("INSERT INTO pdf_annotations(articleId,annotationsJson,modifiedTime) VALUES(1,'[]',123)").run()
  await f.D.completeCloudSyncEventsCreatedBefore(2000, mark)
  assert.deepEqual(f.pending(), [mark])
  await f.D.completePublishedAnnotations(new Map([[1, 122]]), 2000)
  assert.deepEqual(f.pending(), [mark])
  await f.D.completePublishedAnnotations(new Map([[1, 123]]), 2000)
  assert.deepEqual(f.pending(), [])
})

test('323 confirmed papers and 3 pending downloads need bounded queries, no per-paper lookups', async t => {
  const f = fixture(t)
  for (let i = 1; i <= 326; i++) {
    f.paper(i, i <= 323)
    if (i <= 323) await f.receipt(i)
    else f.version(i)
  }
  f.queue(72, 'update')
  f.queue(167, 'create', 'new-file')
  const before = f.queries()
  const work = await f.D.cloudAutoWork(hw)
  assert.ok(f.queries() - before <= 5)
  assert.deepEqual(work.identityIds, [72])
  assert.deepEqual(work.uploadIds, [167])
  assert.deepEqual(work.downloadIds, [324, 325, 326])
})

test('restart reads only the selected database and destination hints, resetting one target preserves its neighbors', async t => {
  const f = fixture(t)
  const a = await f.receipt(1)
  const b = await f.receipt(2, { scope: dav })
  await f.D.saveCloudAutoHints(hw, '{"ids":[1,2]}')
  await f.D.saveCloudAutoHints(hw, '{"ids":[2]}')
  await f.D.saveCloudAutoHints(dav, '{"ids":[3]}')
  await f.D.rememberCloudMerge(hw, 'separate')
  const { D } = sqlite(t)
  assert.equal(await D.archiveHint('cloudAuto.v1.' + hw), '')
  D.store = f.D.store
  assert.equal(await D.archiveHint('cloudAuto.v1.' + hw), '{"ids":[2]}')
  await D.deleteCloudSyncObjectsForTarget(hw)
  assert.equal(await D.archiveHint('cloudAuto.v1.' + hw), '')
  assert.equal(await D.queryZipReceipt(a), null)
  assert.equal((await D.queryZipReceipt(b)).itemId, 2)
  assert.equal(await D.archiveHint('cloudAuto.v1.' + dav), '{"ids":[3]}')
  assert.equal(await D.archiveHint('cloudMerged.v1.' + hw), 'separate')
})

test('an interrupted target cleanup leaves receipts and resume hints together', async t => {
  const f = fixture(t)
  const receipt = await f.receipt(1, { status: 'pending' })
  await f.D.saveCloudAutoHints(hw, '{"ids":[1]}')
  f.db.exec("CREATE TRIGGER fail_hint BEFORE DELETE ON citeora_app_metadata BEGIN SELECT RAISE(ABORT,'busy'); END")
  await assert.rejects(f.D.deleteCloudSyncObjectsForTarget(hw), /busy/)
  assert.equal((await f.D.queryZipReceipt(receipt, true)).itemId, 1)
  assert.equal(await f.D.archiveHint('cloudAuto.v1.' + hw), '{"ids":[1]}')
})

test('queue read errors cannot be mistaken for no work', async t => {
  const f = fixture(t)
  f.paper(1)
  const id = f.queue(1, 'update')
  const query = f.D.store.querySql
  f.D.store.querySql = (sql, args) => {
    if (sql.includes('FROM cloud_sync_objects')) throw Error('receipt read failed')
    return query(sql, args)
  }
  await assert.rejects(f.D.cloudAutoWork(hw), /receipt read failed/)
  assert.deepEqual(f.pending(), [id])
  assert.equal((await f.D.hasPendingCloudSyncEvents()), true)
})

test('newer version queues are tied to the cloud destination, legacy unscoped records still work',async t=>{
  const f=fixture(t)
  f.paper(1,false);f.paper(2,false);f.paper(3,false)
  f.version(1,{cloud:true,cloudTarget:hw})
  f.version(2,{cloud:true,cloudTarget:dav})
  f.version(3,{cloud:true})
  assert.deepEqual((await f.D.cloudAutoWork(hw)).downloadIds,[1,3])
  assert.deepEqual((await f.D.cloudAutoWork(dav)).downloadIds,[2,3])
})

test('the manual event boundary waits for the committed writer and never uses a failed query as zero', async t => {
  const f = fixture(t)
  assert.equal(await f.D.cloudEventBoundary(), 0)
  const first = f.queue(1, 'annotation')
  f.queue(2, 'delete')
  f.db.exec('UPDATE cloud_sync_events SET status=\'completed\' WHERE itemId=2')
  let release, announce
  const started = new Promise(resolve => { announce = resolve })
  const paused = new Promise(resolve => { release = resolve })
  const writer = assert.rejects(f.D.runTransaction(async () => {
    f.queue(3, 'create')
    announce()
    await paused
    throw Error('undo')
  }), /undo/)
  await started
  const boundary = f.D.cloudEventBoundary()
  const later = f.D.recordCloudSyncEvent(4, 'new', 'update')
  release()
  assert.equal(await boundary, first)
  await Promise.all([writer, later])
  assert.equal(await f.D.cloudEventBoundary(), f.pending().at(-1))
  f.D.store.querySql = () => { throw Error('event read failed') }
  await assert.rejects(f.D.cloudEventBoundary(), /event read failed/)
})

test('deleting a proven supplement preserves its reader state without requesting its old bytes', async t => {
  const f = fixture(t)
  f.paper(1)
  await f.receipt(1)
  f.db.exec("INSERT INTO attachments(id,itemId,isPrimary) VALUES('22222222',1,0)")
  const marks = { annotationsJson: '[{"id":"kept"}]', modifiedTime: 20 }
  const reading = { articleId: 1, currentPage: 6, lastReadTime: 42 }
  f.db.prepare('INSERT INTO citeora_app_metadata VALUES (?,?)').run('pdfVersion:1:22222222',
    JSON.stringify({ digest: sha, archive: false, cloud: false, marks, reading }))
  f.version(1, { cloud: true, supplement: true, marks: null, reading: { ...reading, currentPage: 8, lastReadTime: 50 } })
  await f.D.deleteAttachment('22222222')
  const removed = await f.D.pdfVersionData(1, 'pending:' + sha)
  assert.equal(removed.removedSupplement, true)
  assert.equal(removed.cloud, false)
  assert.deepEqual(removed.marks, marks)
  assert.equal(removed.reading.currentPage, 8)
  assert.equal((await f.D.queryPrimaryAttachment(1)).id, file(1).id)
  const work = await f.D.cloudAutoWork(hw)
  assert.deepEqual(work.uploadIds, [1])
  assert.deepEqual(work.remoteIds, [])
  await f.D.completeCloudSyncEventsCreatedBefore(Date.now() + 10, work.eventId)
  assert.deepEqual((await f.D.cloudAutoWork(hw)).remoteIds, [])
  f.version(1, { cloud: true, supplement: true }, bytes)
  assert.deepEqual((await f.D.cloudAutoWork(hw)).remoteIds, [1])
  await f.D.recordCloudSyncEvent(1, '', 'restore')
  assert.notEqual((await f.D.pdfVersionData(1, 'pending:' + sha))?.removedSupplement, true)
})

test('a rollback, an unknown digest or a different owner cannot suppress a genuine PDF', async t => {
  const f = fixture(t)
  f.paper(1)
  f.paper(2)
  const add = f.db.prepare('INSERT INTO attachments(id,itemId,isPrimary,promotionDigest) VALUES(?,1,0,?)')
  add.run('33333333', sha)
  add.run('44444444', '')
  add.run('55555555', bytes)
  await f.D.deleteAttachment('33333333', false)
  await f.D.deleteAttachment('44444444')
  assert.deepEqual(await f.D.pendingPdfVersions(1), [])
  f.version(2, { cloud: true, supplement: true }, bytes)
  await f.D.deleteAttachment('55555555')
  assert.equal((await f.D.pdfVersionData(1, 'pending:' + bytes)).removedSupplement, true)
  assert.deepEqual((await f.D.cloudAutoWork(hw)).remoteIds, [2])
})

test('empty removal hints are private state, not a PDF awaiting a reader download', async t => {
  const f = fixture(t)
  f.paper(1)
  f.db.prepare("INSERT INTO attachments(id,itemId,isPrimary,promotionDigest) VALUES('22222222',1,0,?)").run(sha)
  await f.D.deleteAttachment('22222222')
  assert.deepEqual(await f.D.pendingPdfVersions(1), [])
  await f.D.recordCloudSyncEvent(1, '', 'restore')
  assert.equal(await f.D.pdfVersionData(1, 'pending:' + sha), null)
})

test('an event write failure rolls back the local removal and preserves the verified version record', async t => {
  const f = fixture(t)
  f.paper(1)
  f.db.prepare("INSERT INTO attachments(id,itemId,isPrimary,promotionDigest) VALUES('22222222',1,0,?)").run(sha)
  const snapshot = { archive: true, digest: sha, marks: null, reading: { currentPage: 8, lastReadTime: 15 } }
  f.db.prepare('INSERT INTO citeora_app_metadata VALUES (?,?)').run('pdfVersion:1:22222222', JSON.stringify(snapshot))
  f.db.exec("CREATE TRIGGER reject_remove BEFORE INSERT ON cloud_sync_events WHEN NEW.operation='delete' BEGIN SELECT RAISE(ABORT,'no space'); END")
  await assert.rejects(f.D.deleteAttachment('22222222'), /no space/)
  assert.equal((await f.D.queryAttachmentById('22222222')).itemId, 1)
  assert.deepEqual(await f.D.pdfVersionData(1, '22222222'), snapshot)
  assert.equal(await f.D.pdfVersionData(1, 'pending:' + sha), null)
  f.db.exec('DROP TRIGGER reject_remove')
  f.version(1, { cloud: true, preservedPdfProof: sha + ':' + bytes })
  await f.D.deleteAttachment('22222222')
  assert.deepEqual(await f.D.pdfVersionData(1, 'pending:' + sha),
    { digest: sha, cloud: true, preservedPdfProof: sha + ':' + bytes })
  assert.deepEqual(await f.D.pdfVersionData(1, '22222222'), snapshot)
})
