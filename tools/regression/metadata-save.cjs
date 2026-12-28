'use strict'
// Run Node 22.13+ against the ArkTS editor and DBHelper with an in-memory RDB adapter.
const test = require('node:test')
const assert = require('node:assert/strict')
const { DatabaseSync } = require('node:sqlite')
const { stripTypeScriptTypes } = require('node:module')
const { readFileSync } = require('node:fs')
const { join } = require('node:path')

const source = path => readFileSync(join(__dirname, '../../entry/src/main/ets', path + '.ets'), 'utf8')
const execute = (src, env, target) => {
  const body = src.replace(/^import .*|^export \{.*|^@Observed|^export /gm, '')
  return Function(...Object.keys(env), stripTypeScriptTypes(body) + '\nreturn ' + target)(...Object.values(env))
}
const LiteratureItem = execute(source('model/LiteratureItem'), { ReadStatus: { Unread: 0 } }, 'LiteratureItem')
const dbCode = source('model/DBHelper')
const compiled = Function('LiteratureItem', 'relationalStore', 'AppStorage', 'util', 'hilog', 'Sha256Compat',
  stripTypeScriptTypes(dbCode.replace(/^import .*|^export \{.*|^export /gm, '')) +
  '\nreturn [DBHelper, SQL_CREATE_LOCAL_ARTICLES_TABLE, SQL_CREATE_CLOUD_SYNC_EVENTS_TABLE, ' +
  'SQL_CREATE_APP_METADATA_TABLE, SQL_CREATE_ITEM_SYNC_KEYS_TABLE]')
const noop = () => {}

class RdbPredicates {
  filters = []
  args = []
  constructor(table) { this.table = table }
  equalTo(key, v) { this.filters.push(key + '=?'); this.args.push(v); return this }
  and() { return this }
  sql() { return this.table + ' WHERE ' + this.filters.join(' AND ') }
}

async function fixture(t) {
  const db = new DatabaseSync(':memory:')
  t.after(() => db.close())
  const [D, ...schema] = compiled(LiteratureItem, { RdbPredicates, SecurityLevel: {} },
    { get: () => 0, setOrCreate: noop }, { generateRandomUUID: () => '00000000-0000-4000-8000-000000000001' },
    { error: noop, warn: noop, info: noop }, { hashSmallStringSync: value => value })
  db.exec(schema.join(';') + '; ALTER TABLE local_articles ADD COLUMN hasPrimaryAttachment INTEGER DEFAULT 0')
  db.exec("INSERT INTO local_articles(id,title,author,year,dateAdded,deletedAt) VALUES(1,'T1','A1',2025,4,0),(2,'T2','A2',2024,5,0)")
  D.store = {
    beginTransaction: () => db.exec('BEGIN'),
    commit: () => db.exec('COMMIT'),
    rollBack: () => db.exec('ROLLBACK'),
    executeSql: (sql, args = []) => db.prepare(sql).run(...args),
    query: (p, cols) => {
      const rows = db.prepare('SELECT ' + cols.join(',') + ' FROM ' + p.sql()).all(...p.args)
      const columns = Object.keys(rows[0] || {})
      let i = -1
      const get = col => rows[i][columns[col]]
      return { goToNextRow: () => ++i < rows.length, close: noop, getColumnIndex: key => columns.indexOf(key),
        getLong: get, getString: get, isColumnNull: col => get(col) == null }
    },
    update: (patch, p) => db.prepare('UPDATE ' + p.table + ' SET ' + Object.keys(patch).map(k => k + '=?').join(',') +
      ' WHERE ' + p.filters.join(' AND ')).run(...Object.values(patch), ...p.args).changes
  }
  const Draft = execute(source('model/MetadataDraft'), { LiteratureItem, DBHelper: D, $r: x => x }, 'MetadataDraft')
  const get = (id = 1) => D.queryActiveLiteratureItemById(id)
  const count = () => db.prepare('SELECT count(*) AS n FROM cloud_sync_events').get().n
  const original = await get()
  const draft = Draft.open(original)
  return { db, D, Draft, draft, get, count, original }
}

test('Editing title, author and issue in quick succession preserves newer unrelated columns and old citation address', async t => {
  const { db, draft, get, count } = await fixture(t)
  db.exec("UPDATE local_articles SET filePath='fresh.pdf', isStarred=1, readStatus=2 WHERE id=1")
  const updates = []
  draft.set('title', 'Updated')
  const first = draft.save(id => updates.push(id))
  draft.set('author', 'Other')
  draft.set('issue', '6')
  assert.equal(await draft.save(noop), false)
  assert.equal(await first, true)
  const row = await get()
  assert.deepEqual([row.title, row.author, row.issue, row.filePath, row.isStarred, row.readStatus],
    ['Updated', 'Other', '6', 'fresh.pdf', true, 2])
  assert.equal(count(), 2)
  assert.equal(db.prepare("SELECT count(*) AS n FROM citeora_app_metadata WHERE metadataKey LIKE 'artifactOwner:%'").get().n, 2)
  assert.deepEqual(updates, [1])
  assert.equal(draft.dirty, false)
})

test('Reverting and retyping while saving same field drains the latest edit before reporting success', async t => {
  const { draft, get, count } = await fixture(t)
  draft.set('title', 'Intermediate')
  const save = draft.save(noop)
  draft.set('title', 'T1')
  assert.equal(await save, true)
  assert.equal((await get()).title, 'T1')
  assert.equal(count(), 2)
})

function inspector(draft, Draft, env = {}) {
  const code = source('components/LocalArticleDetail')
  const methods = code.slice(code.indexOf('  private stopTimer('), code.indexOf('  private onArticleChanged('))
  const View = execute('class Detail {' + methods + '}', { LiteratureItem, MetadataDraft: Draft, ...env }, 'Detail')
  return Object.assign(new View(), { draft, article: draft.base, selectedArticleId: draft.base.id, saveTimer: -1,
    onArticleUpdated: noop, showEditDialog: false })
}

test('Blur and a simultaneous export click share one save and export the committed snapshot', async t => {
  const { draft, Draft, count } = await fixture(t)
  const detail = inspector(draft, Draft)
  let exported
  detail.onExport = item => { exported = item }
  detail.change('title', 'latest title')
  detail.saveInline()
  await detail.exportItem()
  assert.equal(count(), 1)
  assert.equal(exported.title, 'latest title')
  assert.equal(detail.saveTimer, -1)
})

test('Same-ID note and tag replacements update row keys and an older load cannot restore stale rows', async () => {
  const code = source('components/LocalArticleDetail')
  let label = 'old'
  let release
  const DBHelper = {
    queryTagsByArticleId: async () => [{ id: 1, name: label }],
    queryNotesByArticleId: async () => [{ id: 2, content: label.repeat(5000), dateModified: 123 }],
    queryAttachmentsByItemId: async () => []
  }
  const methods = code.slice(code.indexOf('  private async loadTagsAndNotes('), code.indexOf('  build()'))
  const keys = ['tag', 'note'].map(name => {
    const expr = code.split('}, (' + name + ': ')[1].split(' => ')[1].split('\n')[0].trim().slice(0, -1)
    return name + 'Key(' + name + ') { return ' + expr + ' }'
  })
  const View = execute('class Detail {' + methods + keys.join('\n') + '}', { DBHelper }, 'Detail')
  const view = Object.assign(new View(), { detailLoadToken: 0, article: { id: 1 }, selectedArticleId: 1 })
  await view.loadTagsAndNotes()
  const tagKey = view.tagKey(view.articleTags[0])
  const noteKey = view.noteKey(view.articleNotes[0])
  const readTags = DBHelper.queryTagsByArticleId
  DBHelper.queryTagsByArticleId = () => new Promise(r => { release = r })
  const late = view.loadTagsAndNotes()
  DBHelper.queryTagsByArticleId = readTags
  label = 'new'
  await view.loadTagsAndNotes()
  release([{ id: 1, name: 'late' }])
  await late
  assert.equal(view.articleTags[0].name, 'new')
  assert.notEqual(tagKey, view.tagKey(view.articleTags[0]))
  assert.notEqual(noteKey, view.noteKey(view.articleNotes[0]))
  assert.ok(view.noteKey(view.articleNotes[0]).length < 32)
})

test('Rapid input is debounced, leaving flushes only the original item, and a delayed result cannot open a new editor', async t => {
  const { draft, Draft, count, get } = await fixture(t)
  const tasks = new Map()
  let next = 0
  const detail = inspector(draft, Draft, {
    setTimeout(fn, ms) { assert.equal(ms, 800); tasks.set(++next, fn); return next },
    clearTimeout(id) { tasks.delete(id) }
  })
  detail.change('issue', '2')
  detail.change('issue', '25')
  assert.equal(tasks.size, 1)
  const other = await get(2)
  const opening = detail.openFullEditor()
  detail.selectedArticleId = 2
  detail.article = other
  detail.bindArticle()
  await opening
  assert.equal(tasks.size, 0)
  assert.equal(count(), 1)
  assert.equal((await get()).issue, '25')
  assert.equal((await get(2)).issue, '')
  assert.equal(detail.draft.error, '')
  assert.equal(detail.showEditDialog, false)
  detail.change('summary', 'debounced')
  tasks.get(next)()
  await detail.draft.flush(noop)
  assert.equal((await get(2)).summary, 'debounced')
})

test('External edits to the same field retain the pending draft until an explicit overwrite or discard', async t => {
  const { db, Draft, draft, get, count } = await fixture(t)
  draft.set('author', 'my edit')
  db.exec("UPDATE local_articles SET author='other', pages='100' WHERE id=1")
  draft.refresh(await get())
  assert.equal(await draft.save(noop), false)
  assert.equal(draft.error, 'metadata_conflict')
  assert.equal(count(), 0)
  assert.equal(Draft.open(await get()).values.author, 'my edit')
  assert.equal(await draft.save(noop), false)
  assert.equal(await draft.save(noop, true), true)
  assert.equal((await get()).author, 'my edit')
  assert.equal((await get()).pages, '100')
  draft.set('author', 'discarded')
  draft.discard()
  assert.equal(draft.values.author, 'my edit')
  assert.equal(count(), 1)
})

test('Authoritative cloud replacements can move the clock back and still preserve pending edits', async t => {
  const { db, draft, Draft, get, count } = await fixture(t)
  draft.set('title', 'local')
  await draft.save(noop)
  draft.set('author', 'mine')
  db.exec("UPDATE local_articles SET title='remote title',author='remote author',dateModified=1 WHERE id=1")
  const current = await get()
  draft.refresh(current)
  assert.equal(draft.values.title, 'local')
  draft.refresh(current, true)
  assert.equal(draft.values.title, 'remote title')
  assert.equal(draft.values.author, 'mine')
  assert.equal(await draft.save(noop), false)
  assert.equal(draft.error, 'metadata_conflict')
  const resumed = Draft.open(current)
  assert.equal(resumed.values.author, 'mine')
  resumed.discard()
  assert.equal(resumed.values.author, 'remote author')
  assert.equal(count(), 1)
})

test('Returning to the original title after a refresh keeps conflicts until an explicit decision', async t => {
  const { db, draft, get, count } = await fixture(t)
  draft.set('title', 'Mine')
  db.exec("UPDATE local_articles SET title='Remote' WHERE id=1")
  draft.refresh(await get(), true)
  assert.equal(await draft.save(noop), false)
  draft.set('title', 'T1')
  assert.equal(await draft.flush(noop), false)
  assert.equal(draft.error, 'metadata_conflict')
  assert.equal(draft.dirty, true)
  assert.equal(draft.values.title, 'T1')
  assert.equal(draft.base.title, 'Remote')
  assert.equal(count(), 0)
  assert.equal(await draft.save(noop, true), true)
  assert.equal((await get()).title, 'T1')
  assert.equal(count(), 1)
})

test('A conflict before any refresh re-reads the row for discard, including edits made mid-save', async t => {
  for (const midSave of [false, true]) {
    const { db, draft, get, count } = await fixture(t)
    draft.set('title', 'Mine')
    db.exec("UPDATE local_articles SET title='Remote',author='Other' WHERE id=1")
    const save = draft.save(noop)
    if (midSave) draft.set('title', 'T1')
    assert.equal(await save, false)
    if (!midSave) draft.set('title', 'T1')
    assert.equal(await draft.flush(noop), false)
    assert.equal(draft.error, 'metadata_conflict')
    assert.equal(draft.values.title, 'T1')
    draft.discard()
    assert.equal(draft.values.title, 'Remote')
    assert.equal(draft.values.author, 'Other')
    assert.equal(draft.values.title, (await get()).title)
    assert.equal(draft.error, '')
    assert.equal(draft.dirty, false)
    assert.equal(count(), 0)
  }
})

test('Reverting before refresh accepts external data and matching a stored field resolves only its conflict', async t => {
  const { db, draft, get, count } = await fixture(t)
  draft.set('title', 'Mine')
  draft.set('title', 'T1')
  db.exec("UPDATE local_articles SET title='New' WHERE id=1")
  draft.refresh(await get(), true)
  assert.equal(draft.values.title, 'New')
  assert.equal(draft.dirty, false)
  draft.set('title', 'Mine')
  draft.set('author', 'My name')
  draft.set('issue', '10')
  db.exec("UPDATE local_articles SET title='Remote',author='Other' WHERE id=1")
  draft.refresh(await get(), true)
  draft.set('title', 'Remote')
  assert.equal(await draft.flush(noop), false)
  assert.equal(count(), 0)
  draft.set('author', 'Other')
  assert.equal(await draft.flush(noop), true)
  assert.equal((await get()).issue, '10')
  assert.equal(count(), 1)
})

test('Background DOI fill is rejected if its original DOI was replaced', async t => {
  const { db, D, original, get, count } = await fixture(t)
  db.exec("UPDATE local_articles SET doi='10.123/new' WHERE id=1")
  const filled = original.clone()
  filled.author = 'from the old DOI'
  await assert.rejects(D.saveArticleMetadata(original, filled, true), /metadata_conflict/)
  assert.equal((await get()).author, original.author)
  assert.equal(count(), 0)
})

test('Closing and reopening the editor during a save retains the same draft and observes the final result', async t => {
  const { draft, Draft, get, count, original } = await fixture(t)
  const detail = inspector(draft, Draft)
  detail.change('pages', '11-21')
  detail.leaveDraft()
  const reopened = Draft.open(original)
  assert.equal(reopened, draft)
  assert.equal(reopened.saving, true)
  assert.equal(await reopened.flush(noop), true)
  assert.equal(reopened.saving, false)
  assert.equal(reopened.dirty, false)
  assert.equal(reopened.values.pages, '11-21')
  assert.equal((await get()).pages, '11-21')
  assert.equal(count(), 1)
})

test('Distinct-field changes arriving mid-save retain their original expected value', async t => {
  const { db, draft, get, count } = await fixture(t)
  db.exec("UPDATE local_articles SET author='other' WHERE id=1")
  draft.set('title', 'T2a')
  const first = draft.save(noop)
  draft.set('author', 'mine')
  assert.equal(await first, false)
  assert.equal(draft.error, 'metadata_conflict')
  assert.equal(draft.values.author, 'mine')
  assert.equal((await get()).title, 'T2a')
  assert.equal((await get()).author, 'other')
  assert.equal(count(), 1)
})

test('Failed sync event rolls back DB, preserves the old draft on selection change, and supports retry', async t => {
  const { db, Draft, draft, get, count, original } = await fixture(t)
  db.exec("CREATE TRIGGER fail BEFORE INSERT ON cloud_sync_events BEGIN SELECT RAISE(ABORT,'offline'); END")
  draft.set('summary', 'my abstract')
  draft.set('volume', '10')
  draft.set('issue', '3')
  draft.set('pages', '17')
  const failed = draft.save(noop)
  const other = Draft.open(await get(2))
  assert.equal(await failed, false)
  assert.equal(count(), 0)
  assert.equal((await get()).summary, '')
  assert.equal(other.error, '')
  assert.equal(other.values.title, 'T2')
  assert.equal(Draft.open(original), draft)
  assert.deepEqual([draft.values.summary, draft.values.volume, draft.values.issue, draft.values.pages],
    ['my abstract', '10', '3', '17'])
  db.exec('DROP TRIGGER fail')
  assert.equal(await draft.save(noop), true)
  assert.equal(count(), 1)
  assert.equal((await get()).summary, 'my abstract')
})

test('Deleted, trashed, reused and zero-row updates cannot report success or queue a sync event', async t => {
  const { db, draft, count } = await fixture(t)
  draft.set('year', '2026')
  for (const sql of [
    "CREATE TRIGGER skip BEFORE UPDATE ON local_articles BEGIN SELECT RAISE(IGNORE); END",
    'DROP TRIGGER skip; UPDATE local_articles SET deletedAt=5 WHERE id=1',
    'UPDATE local_articles SET deletedAt=0,dateAdded=99 WHERE id=1',
    'DELETE FROM local_articles WHERE id=1'
  ]) {
    db.exec(sql)
    assert.equal(await draft.save(noop), false)
    assert.equal(draft.error, 'metadata_missing')
    assert.equal(draft.values.year, '2026')
    assert.equal(count(), 0)
  }
})

test('Whitespace title and malformed years fail, while an empty year clears it', async t => {
  const { draft, get, count } = await fixture(t)
  draft.set('title', ' ')
  assert.equal(await draft.save(noop), false)
  assert.equal(draft.error, 'metadata_title')
  draft.set('title', 'T1')
  for (const value of ['0', '0000', '2026foo', '23456', '-3']) {
    draft.set('year', value)
    assert.equal(await draft.save(noop), false)
    assert.equal(draft.error, 'metadata_year')
  }
  assert.equal(count(), 0)
  draft.set('year', '')
  assert.equal(await draft.save(noop), true)
  assert.equal((await get()).year, 0)
})

test('Late DOI responses respect the DOI and fields edited since the request began', async t => {
  const { draft } = await fixture(t)
  const src = source('components/LocalArticleEditDialog')
  const Service = {}
  const Form = execute('class Form {' + src.slice(src.indexOf('  private async fetchDoiMetadata(')),
    { DoiService: Service }, 'Form')
  const form = Object.assign(new Form(), { draft, request: 0 })
  const fetched = Object.assign(new LiteratureItem(), { title: 'External', publication: 'New journal' })
  let resolve
  Service.fetchMetadataByDoi = () => new Promise(r => { resolve = r })
  draft.set('doi', '10.123/a')
  const old = form.fetchDoiMetadata()
  draft.set('doi', '10.123/b')
  resolve(fetched)
  await old
  assert.equal(draft.values.title, 'T1')
  const current = form.fetchDoiMetadata()
  draft.set('title', 'Typed by user')
  resolve(fetched)
  await current
  assert.equal(draft.values.title, 'Typed by user')
  assert.equal(draft.values.publication, 'New journal')
})
