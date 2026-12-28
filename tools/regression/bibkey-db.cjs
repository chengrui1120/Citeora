'use strict'
// node --test tools/regression/bibkey-db.cjs
const { test } = require('node:test')
const assert = require('node:assert/strict')
const { DatabaseSync } = require('node:sqlite')
const { stripTypeScriptTypes } = require('node:module')
const { readFileSync } = require('node:fs')
const { join } = require('node:path')

function load(name, env, result) {
  const source = readFileSync(join(__dirname, '../../entry/src/main/ets/model', name + '.ets'), 'utf8')
  const code = source.replace(/^export \{.*$/gm, '').replace(/^import .*$/gm, '').replace(/^export /gm, '').replace(/^@Observed\r?$/gm, '')
  return Function(...Object.keys(env), stripTypeScriptTypes(code) + '\nreturn ' + result)(...Object.values(env))
}

class RdbPredicates {
  constructor(table) { this.table = table }
  filters = []
  args = []
  equalTo(k, v) { this.filters.push(k + '=?'); this.args.push(v); return this }
  and() { return this }
}

function fixture(t) {
  const db = new DatabaseSync(':memory:')
  t.after(() => db.close())
  const LiteratureItem = load('LiteratureItem', { ReadStatus: { Unread: 0 } }, 'LiteratureItem')
  const { suffix } = load('../services/BibKeyService', {
    LiteratureItem, PreferencesUtil: { getBibKeyRule: () => '' }
  }, 'BibKeyService')
  const { D, schema } = load('DBHelper', {
    relationalStore: { RdbPredicates, SecurityLevel: {} }, LiteratureItem,
    AppStorage: { get() { return 0 }, setOrCreate() {} },
    hilog: { error() {}, warn() {}, info() {} }
  }, '({D:DBHelper,schema:[SQL_CREATE_LOCAL_ARTICLES_TABLE, SQL_CREATE_CLOUD_SYNC_EVENTS_TABLE,' +
    'SQL_CREATE_COLLECTIONS_TABLE, SQL_CREATE_COLLECTION_ARTICLES_TABLE]})')
  db.exec(schema.join(';') + '; ALTER TABLE local_articles ADD COLUMN hasPrimaryAttachment INTEGER DEFAULT 0')
  const where = p => p.filters.length ? ' WHERE ' + p.filters.join(' AND ') : ''
  D.store = {
    beginTransaction: () => db.exec('BEGIN'),
    commit: () => db.exec('COMMIT'),
    rollBack: () => db.exec('ROLLBACK'),
    executeSql: (sql, args = []) => db.prepare(sql).run(...args),
    query: (p, cols) => D.store.querySql('SELECT ' + cols.join(',') + ' FROM ' + p.table + where(p), p.args),
    querySql: (sql, args = []) => {
      const rows = db.prepare(sql).all(...args)
      const columns = Object.keys(rows[0] || {})
      let i = -1
      const value = col => rows[i][columns[col]]
      return { goToNextRow: () => ++i < rows.length, close() {}, getColumnIndex: key => columns.indexOf(key),
        getLong: value, getString: value, isColumnNull: col => value(col) == null }
    },
    update: (values, p) => db.prepare('UPDATE ' + p.table + ' SET ' +
      Object.keys(values).map(k => k + '=?').join(',') + where(p)).run(...Object.values(values), ...p.args).changes,
    insert: (table, values) => db.prepare('INSERT INTO ' + table + '(' + Object.keys(values).join(',') +
      ') VALUES (' + Object.keys(values).map(() => '?').join(',') + ')').run(...Object.values(values)).lastInsertRowid
  }
  const events = () => db.prepare('SELECT operation,itemId FROM cloud_sync_events ORDER BY itemId').all()
    .map(row => [row.operation, row.itemId])
  const state = () => ['local_articles', 'cloud_sync_events']
    .map(table => db.prepare('SELECT * FROM ' + table + ' ORDER BY rowid').all())
  const configure = (generate = (item, legacy) => legacy ? 'old' + item.year : item.author || 'cite' + item.id) =>
    D.configureBibKeys(generate, suffix, LiteratureItem.validBibKey)
  const item = props => Object.assign(new LiteratureItem(), props)
  return { D, db, events, state, configure, item }
}

test('old database can be read before configuration, then migrates including trash and resumes without rekeying', async t => {
  const { D, db, configure, state, events } = fixture(t)
  db.exec("INSERT INTO local_articles(year,dateModified,deletedAt) VALUES (2000,44,99),(2000,45,0),(2000,46,0)")
  assert.equal((await D.queryLiteratureItemById(1)).bibKey, '')
  configure()
  await D.migrateBibKeys()
  assert.deepEqual(state()[0].map(r => [r.bibKey, r.bibKeyLocked, r.dateModified, r.deletedAt]),
    [['old2000', 0, 44, 99], ['old2000a', 0, 45, 0], ['old2000b', 0, 46, 0]])
  assert.throws(() => db.exec("UPDATE local_articles SET bibKey='OLD2000' WHERE id=2"), /UNIQUE/)
  const before = state()
  await D.migrateBibKeys()
  assert.deepEqual(state(), before)
  db.exec("INSERT INTO local_articles(year) VALUES(2000)")
  await D.migrateBibKeys()
  assert.deepEqual(await D.queryBibKeys([4, 1, 99, 4]), new Map([[1, 'old2000'], [4, 'old2000c']]))
  assert.deepEqual(events(), [])
})

test('migration rolls back on failure and retries past page boundaries with stable collision handling', async t => {
  const { D, db, configure } = fixture(t)
  db.exec("WITH RECURSIVE s(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM s WHERE i<513) " +
    "INSERT INTO local_articles(year) SELECT 1999 FROM s")
  configure()
  db.exec("CREATE TRIGGER fail BEFORE UPDATE ON local_articles WHEN new.id=510 BEGIN SELECT RAISE(ABORT,'late error'); END")
  await assert.rejects(D.migrateBibKeys(), /late error/)
  assert.equal(db.prepare("SELECT count(*) AS n FROM local_articles WHERE bibKey<>''").get().n, 0)
  db.exec("DROP TRIGGER fail")
  await D.migrateBibKeys()
  const keys = await D.queryBibKeys(Array.from({length: 513}, (_, i) => i + 1))
  assert.equal(keys.size, 513)
  assert.equal(keys.get(28), 'old1999aa')
  assert.equal(new Set(keys.values()).size, 513)
  configure(() => 'Smith1999')
  assert.equal(await D.regenerateBibKeys(), 513)
  assert.equal((await D.queryBibKeys([513])).get(513), 'Smith1999sr')
  assert.equal(await D.regenerateBibKeys(), 0)
})

test('insert uses assigned database id, preserves valid original keys and locks, and ignores invalid keys', async t => {
  const { D, configure, item, events } = fixture(t)
  configure()
  await D.migrateBibKeys()
  const a = item({bibKey: 'Ab:c_4+3/-', bibKeyLocked: true})
  const b = item({bibKey: 'ab:C_4+3/-', bibKeyLocked: true})
  const c = item({bibKey: ' not accepted', bibKeyLocked: true, id: 958})
  await Promise.all([D.insertLocalArticle(a), D.insertLocalArticle(b), D.insertLocalArticle(c)])
  assert.deepEqual([a.bibKey, b.bibKey, c.bibKey], ['Ab:c_4+3/-', 'ab:C_4+3/-a', 'cite3'])
  assert.deepEqual([a.clone().bibKeyLocked, b.clone().bibKey, c.bibKeyLocked], [true, b.bibKey, false])
  const fourth = await D.insertLocalArticleByDoi('10.123/demo', 'Title', '', 2001, '', '')
  assert.equal((await D.queryLiteratureItemById(fourth)).bibKey, 'cite4')
  assert.deepEqual(events(), [['create',1], ['create',2], ['create',3], ['create',4]])
})

test('manual edits reject stale, invalid and duplicate keys, regenerate on empty and preserve keys on ordinary edits', async t => {
  const { D, db, configure, item, state } = fixture(t)
  configure()
  await D.migrateBibKeys()
  await D.insertLocalArticle(item({author:'Smith', doi:'10.123/abc'}))
  await D.insertLocalArticle(item({author:'Jones'}))
  db.exec('UPDATE local_articles SET deletedAt=100 WHERE id=2')
  const initial = state()
  await assert.rejects(D.saveBibKey(1, 'JONES', 'Smith'), /duplicate:JONESa/)
  await assert.rejects(D.saveBibKey(1, 'Alt', ''), /stale/)
  await assert.rejects(D.saveBibKey(2, 'Alt', 'Jones'), /stale/)
  for (const key of ['x'.repeat(129), 'x{X', ' .', '汉字', '___', 'x\n']) {
    await assert.rejects(D.saveBibKey(1, key, 'Smith'), /Invalid/)
  }
  assert.deepEqual(state(), initial)
  const edits = await Promise.allSettled([D.saveBibKey(1, 'SMITH', 'Smith'), D.saveBibKey(1, 'Other', 'Smith')])
  assert.equal(edits[1].reason.message, 'stale')
  const saved = edits[0].value
  assert.ok(saved.bibKeyLocked)
  const held = state()
  await D.saveBibKey(1, 'SMITH', 'SMITH')
  assert.deepEqual(state(), held)
  saved.author = 'Jones'
  saved.bibKey = 'Obsolete'
  await D.updateLiteratureItem(saved)
  assert.equal((await D.queryLiteratureItemById(1)).bibKey, 'SMITH')
  const unlocked = await D.saveBibKey(1, '', 'SMITH')
  assert.equal(unlocked.bibKey, 'Jonesa')
  assert.ok(!unlocked.bibKeyLocked)
  unlocked.author = 'Jones2'
  await D.updateLiteratureItem(unlocked)
  assert.equal((await D.queryLiteratureItemById(1)).bibKey, 'Jonesa')
})

test('incoming keys respect local uniqueness, old archives keep existing keys and rollback restores the snapshot', async t => {
  const { D, configure, item } = fixture(t)
  configure()
  await D.migrateBibKeys()
  await D.insertLocalArticle(item({author:'Alpha'}))
  await D.insertLocalArticle(item({author:'Beta'}))
  const original = await D.queryLiteratureItemById(2)
  const incoming = item({bibKey:'ALPHA', bibKeyLocked:true, title:'Cloud'})
  const merged = await D.updateLiteratureItemPreservingModified(original, incoming)
  assert.equal(merged.bibKey, 'ALPHAa')
  assert.equal(incoming.bibKey, merged.bibKey)
  const legacy = await D.updateLiteratureItemPreservingModified(merged, item({title:'Older backup'}))
  assert.equal(legacy.bibKey, merged.bibKey)
  assert.ok(legacy.bibKeyLocked)
  await assert.rejects(D.restoreLiteratureItemSnapshot(original, merged), /changed/)
  await D.restoreLiteratureItemSnapshot(original, legacy)
  assert.deepEqual(await D.queryLiteratureItemById(2), original)
  assert.equal((await D.queryLiteratureItemById(1)).bibKey, 'Alpha')
})

test('regeneration swaps unlocked keys, reserves locked trash and rolls back all writes on an event failure', async t => {
  const { D, configure, item, db, state, events } = fixture(t)
  configure()
  await D.migrateBibKeys()
  for (const author of ['A','B','C','D']) await D.insertLocalArticle(item({author}))
  await D.saveBibKey(3, 'C', 'C')
  db.exec("UPDATE local_articles SET deletedAt=42 WHERE id=3")
  db.exec("UPDATE local_articles SET author=CASE id WHEN 1 THEN 'B' WHEN 2 THEN 'A' ELSE 'c' END")
  db.exec("DELETE FROM cloud_sync_events")
  const before = state()
  db.exec("CREATE TRIGGER fail BEFORE INSERT ON cloud_sync_events WHEN new.itemId=4 BEGIN SELECT RAISE(ABORT,'event error'); END")
  await assert.rejects(D.regenerateBibKeys(), /event error/)
  await assert.rejects(D.saveBibKey(4, 'Error', 'D'), /event error/)
  assert.deepEqual(state(), before)
  db.exec("DROP TRIGGER fail")
  assert.equal(await D.regenerateBibKeys(), 3)
  const after = state()
  assert.deepEqual(after[0].map(row => row.bibKey), ['B','A','C','ca'])
  assert.deepEqual(after[0][2], before[0][2])
  assert.deepEqual(events(), [['update',1], ['update',2], ['update',4]])
  assert.equal(await D.regenerateBibKeys(), 0)
  assert.deepEqual(state(), after)
})

test('a 128-character key ending in the same letter as its suffix still yields a valid suggestion', async t => {
  const { D, configure, item } = fixture(t)
  configure()
  await D.migrateBibKeys()
  await D.insertLocalArticle(item({author:'a'.repeat(128)}))
  await D.insertLocalArticle(item({author:'a'.repeat(128)}))
  assert.equal((await D.queryLiteratureItemById(2)).bibKey, 'a'.repeat(127) + 'b')
})

test('unlocked trash reserves its key without changes and the count excludes unchanged active items', async t => {
  const { D, db, configure, state, events } = fixture(t)
  db.exec("INSERT INTO local_articles(author,year,dateModified,deletedAt) VALUES " +
    "('Changed',2000,44,100),('OLD2000',2001,45,0),('old2002',2002,46,0)")
  configure()
  await D.migrateBibKeys()
  const before = state()
  assert.equal(await D.regenerateBibKeys(), 1)
  const after = state()
  assert.deepEqual(after[0][0], before[0][0])
  assert.equal(after[0][1].bibKey, 'OLD2000a')
  assert.deepEqual(after[0][2], before[0][2])
  assert.deepEqual(events(), [['update',2]])
  assert.equal(await D.regenerateBibKeys(), 0)
  assert.deepEqual(state(), after)
})

test('overlong legacy keys truncate and disambiguate without scanning unrelated keys on the next insert', async t => {
  const { D, db, configure, item } = fixture(t)
  db.exec("INSERT INTO local_articles(year) VALUES(1),(2),(3)")
  const long = 'x'.repeat(150)
  configure(row => row.id === 3 ? 'unrelated' : long + row.id)
  await D.migrateBibKeys()
  assert.deepEqual(await D.queryBibKeys([1, 2]), new Map([[1,'x'.repeat(128)],[2,'x'.repeat(127)+'a']]))
  const sizes = []
  const reserve = D.reservedBibKeys
  D.reservedBibKeys = async (...args) => {
    const result = await reserve(...args)
    sizes.push(result.size)
    return result
  }
  const next = item({bibKey:'X'.repeat(128), bibKeyLocked:true})
  await D.insertLocalArticle(next)
  assert.equal(next.bibKey, 'X'.repeat(127) + 'b')
  assert.deepEqual(sizes, [1, 2])
})

test('failed inserts do not publish provisional keys, and retries use the actual committed ID', async t => {
  const { D, db, configure, item, state } = fixture(t)
  configure()
  await D.migrateBibKeys()
  const candidate = item()
  db.exec("CREATE TRIGGER fail BEFORE INSERT ON cloud_sync_events BEGIN SELECT RAISE(ABORT,'event error'); END")
  await assert.rejects(D.insertLiteratureItem(candidate), /event error/)
  assert.deepEqual(state(), [[], []])
  assert.equal(candidate.bibKey, '')
  db.exec('DROP TRIGGER fail')
  await D.insertLocalArticle(item({author:'other'}))
  await D.insertLiteratureItem(candidate)
  assert.equal(candidate.bibKey, 'cite2')
})

test('BibTeX linking publishes the committed suffixed key only on creation and leaves DOI matches untouched', async t => {
  const { D, db, configure, item, state } = fixture(t)
  configure()
  await D.migrateBibKeys()
  await D.insertLocalArticle(item({author:'Smith'}))
  const incoming = item({doi:'10.1234/abc', bibKey:'SMITH', bibKeyLocked:true, dateAdded:120, dateModified:140})
  const before = state()
  await assert.rejects(D.saveBibtexItem(incoming, 2), /Missing collection/)
  assert.equal(incoming.bibKey, 'SMITH')
  assert.deepEqual(state(), before)
  db.exec("INSERT INTO collections(id,name) VALUES(2,'Papers')")
  const saved = await D.saveBibtexItem(incoming, 2)
  assert.deepEqual(saved, {id:2, created:true, linked:true})
  incoming.id = saved.id
  assert.equal(incoming.bibKey, 'SMITHa')
  assert.deepEqual(await D.queryLiteratureItemById(2), incoming)
  const match = await D.saveBibtexItem(item({doi:'10.1234/ABC', bibKey:'Other', bibKeyLocked:true}), 2)
  assert.deepEqual(match, {id:2, created:false, linked:false})
  assert.deepEqual(await D.queryLiteratureItemById(2), incoming)
})
