'use strict'
// Exercise the real JSONL writer, organization state and digest with in-memory peers.
const { test } = require('node:test')
const assert = require('node:assert/strict')
const { readFileSync } = require('node:fs')
const { join } = require('node:path')
const { createHash } = require('node:crypto')

const setup = readFileSync(join(__dirname, 'cloud-organize.cjs'), 'utf8').split("test('cloud JSONL")[0]
const peer = Function('require', '__dirname', setup + '\nreturn peer')(require, __dirname)

async function observe(a, since = 0, failure) {
  a.state.output = ''
  const events = []
  const progress = (stage, done, files, total, current, bytes, size, directory, step) =>
    events.push({ stage, step, done, total, current })
  const result = await a.transfer.exportLibrary('root', {}, since, false, undefined, undefined, true, progress)
  assert.equal(result.success, !failure, result.message)
  if (failure) assert.match(result.message, failure)
  return { result, events }
}

function steps(events, name) {
  return events.filter(e => e.step === name).map(e => [e.done, e.total, e.current])
}

test('cloud preparation reports the active paper, PDF verification and feed units without changing the archive', async t => {
  const a = peer(t)
  a.add({ title: 'First', doi: '10.10/first' })
  a.add({ title: 'Second', doi: '10.10/second' })
  a.add({ title: 'Trash', doi: '10.10/trash', deletedAt: 35 })
  let counts = 0
  a.db.queryLocalArticleCount = () => { counts++; return 2 }
  a.db.queryAllFeeds = () => [{ id: 1, title: 'News', url: 'https://news.invalid/' }]
  a.db.exportReadState = () => {}
  a.attachments.push({ itemId: 2, id: 'abcdef12', path: 'local.pdf', isPrimary: true })
  a.files.set('local.pdf', Buffer.alloc(256, 9))
  a.storage.sha256File = path => createHash('sha256').update(a.files.get(path)).digest('hex')
  const { result, events } = await observe(a)
  assert.ok(events.every(e => e.stage === 1))
  assert.deepEqual(events.map(e => e.step), ['catalog', 'records', 'versions', 'records', 'feeds', 'finalize'])
  assert.deepEqual(steps(events, 'records'), [[0, 2, 'Second'], [1, 2, 'First']])
  assert.deepEqual(steps(events, 'versions'), [[0, 2, 'Second']])
  assert.deepEqual(steps(events, 'feeds'), [[0, 1, 'News']])
  assert.deepEqual([events.at(-1).done, events.at(-1).total, result.cloudItemCount], [2, 2, 2])
  const text = a.state.output
  const plain = await a.save()
  assert.equal(counts, 1)
  assert.equal(plain.hash, result.contentSha)
  assert.equal(plain.text, text)
})

test('cloud progress keeps the library denominator and cursor across a page boundary', async t => {
  const a = peer(t)
  for (let n = 1; n <= 201; n++) a.add({ title: 'Paper ' + n, doi: '10.10/' + n })
  a.db.queryLocalArticleCount = () => a.rows.size
  const { events } = await observe(a)
  const rows = steps(events, 'records')
  assert.equal(rows.length, 201)
  assert.deepEqual(rows[0], [0, 201, 'Paper 201'])
  assert.deepEqual(rows.at(-1), [200, 201, 'Paper 1'])
  assert.equal(events.at(-1).done, 201)
})

for (const mode of ['unavailable', 'stale']) {
  test('cloud progress falls back to unknown totals if the count is ' + mode, async t => {
    const a = peer(t)
    a.add({ title: 'First', doi: '10.10/a' })
    a.add({ title: 'Second', doi: '10.10/b' })
    a.db.queryLocalArticleCount = async () => {
      if (mode === 'unavailable') throw Error('temporary count failure')
      return 1
    }
    const { events, result } = await observe(a)
    assert.deepEqual(steps(events, 'records'), [[0, -1, 'Second'], [1, -1, 'First']])
    assert.deepEqual([events.at(-1).done, events.at(-1).total, result.cloudItemCount], [2, 2, 2])
  })
}

test('empty cloud exports finish with zero real papers and no phantom PDF or feed work', async t => {
  const a = peer(t)
  a.db.queryLocalArticleCount = () => 0
  const { events, result } = await observe(a)
  assert.deepEqual(events.map(e => e.step), ['catalog', 'finalize'])
  assert.deepEqual([events.at(-1).done, events.at(-1).total, result.cloudItemCount], [0, 0, 0])
})

test('incremental cloud progress measures only modified papers', async t => {
  const a = peer(t)
  a.add({ title: 'Old', doi: '10.10/a', dateModified: 5 })
  a.add({ title: 'Updated', doi: '10.10/b', dateModified: 20 })
  let counts = 0
  a.db.queryLocalArticleCount = () => { counts++; return a.rows.size }
  a.db.queryLiteratureItemsModifiedSince = since => [...a.rows.values()].filter(row => row.dateModified > since)
  const { events, result } = await observe(a, 10)
  assert.deepEqual(steps(events, 'records'), [[0, 1, 'Updated']])
  assert.equal(result.cloudItemCount, 1)
  assert.equal(counts, 0)
})

test('manual backups retain their own progress contract and skip cloud-only counts', async t => {
  const a = peer(t)
  a.add({ title: 'Local', doi: '10.10/local' })
  let counts = 0
  a.db.queryLocalArticleCount = () => { counts++; return 1 }
  const events = []
  const result = await a.transfer.exportLibrary('root', {}, 0, true, undefined, undefined,
    (...args) => events.push(args))
  assert.ok(result.success, result.message)
  assert.equal(counts, 0)
  assert.deepEqual(events, [[1, 0, 0], [1, 1, 0, -1, 'Local'], [1, 1, 0, 1]])
})

test('a failed PDF verification never advances to a complete cloud export', async t => {
  const a = peer(t)
  a.add({ title: 'Unverified', doi: '10.10/unverified' })
  a.db.queryLocalArticleCount = () => 1
  a.attachments.push({ itemId: 1, id: 'abcdef12', path: 'local.pdf', isPrimary: true })
  a.files.set('local.pdf', Buffer.alloc(256, 9))
  a.storage.sha256File = () => { throw Error('PDF read failed') }
  const { events } = await observe(a, 0, /PDF read failed/)
  assert.deepEqual(steps(events, 'versions'), [[0, 1, 'Unverified']])
  assert.ok(!events.some(e => e.step === 'finalize'))
})
