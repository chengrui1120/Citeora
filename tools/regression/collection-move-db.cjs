'use strict'
// node --test tools/regression/collection-move-db.cjs
const { test } = require('node:test')
const assert = require('node:assert/strict')
const { DatabaseSync } = require('node:sqlite')
const { stripTypeScriptTypes } = require('node:module')
const { readFileSync } = require('node:fs')
const { join } = require('node:path')

function load(name, env, result) {
  const source = readFileSync(join(__dirname, '../../entry/src/main/ets/model', name + '.ets'), 'utf8')
  const code = source.replace(/^import .*$/gm, '').replace(/^export /gm, '').replace(/^@Observed\r?$/gm, '')
  return Function(...Object.keys(env), stripTypeScriptTypes(code) + '\nreturn ' + result)(...Object.values(env))
}

class RdbPredicates {
  constructor(table) { this.table = table }
  filters = []
  args = []
  order = []
  orderByAsc(k) { this.order.push(k); return this }
  equalTo(k, v) { this.filters.push(k + '=?'); this.args.push(v); return this }
  and() { return this }
}

function fixture(t) {
  const db = new DatabaseSync(':memory:')
  t.after(() => db.close())
  const { D, schema } = load('DBHelper', {
    relationalStore: { RdbPredicates, SecurityLevel: {} },
    Collection: load('Collection', {}, 'Collection'), LiteratureItem: class {},
    hilog: { error() {}, warn() {}, info() {} }
  }, '({D:DBHelper,schema:[SQL_CREATE_COLLECTIONS_TABLE, SQL_CREATE_LOCAL_ARTICLES_TABLE,' +
    'SQL_CREATE_COLLECTION_ARTICLES_TABLE, SQL_CREATE_CLOUD_SYNC_EVENTS_TABLE]})')
  db.exec(schema.join(';') + '; ALTER TABLE collections ADD COLUMN dateModified INTEGER DEFAULT 0;' +
    'ALTER TABLE local_articles ADD COLUMN hasPrimaryAttachment INTEGER DEFAULT 0;' +
    'INSERT INTO collections(id,name,parentId,sortOrder) VALUES ' +
    "(1,'A',0,0),(2,'B',0,1),(3,'C',0,2),(4,'D',0,3),(5,'E',1,0),(6,'F',1,1)," +
    "(7,'G',5,0),(8,'H',2,0),(9,'I',2,1),(10,'J',2,2);" +
    'INSERT INTO local_articles(id) VALUES(31),(32);' +
    'INSERT INTO collection_articles VALUES(5,31),(7,31),(7,32)')
  const where = p => p.filters.length ? ' WHERE ' + p.filters.join(' AND ') : ''
  D.store = {
    beginTransaction: () => db.exec('BEGIN'),
    commit: () => db.exec('COMMIT'),
    rollBack: () => db.exec('ROLLBACK'),
    executeSql: (sql, args = []) => db.prepare(sql).run(...args),
    query: (p, cols) => D.store.querySql('SELECT ' + cols.join(',') + ' FROM ' + p.table + where(p) +
      (p.order.length ? ' ORDER BY ' + p.order.join(',') : ''), p.args),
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
  const state = () => ['collections', 'collection_articles', 'local_articles', 'cloud_sync_events']
    .map(table => db.prepare('SELECT * FROM ' + table + ' ORDER BY rowid').all())
  return { D, db, events, state }
}

const ids = (rows, parentId) => rows.filter(c => c.parentId === parentId).map(c => c.id)

test('direct sibling moves and undo preserve descendants, names and associations without article sync events', async t => {
  const { D, db, state, events } = fixture(t)
  const before = state()
  let rows = await D.queryAllCollections()
  rows = await D.moveCollection(1, 0, -1, rows)
  assert.deepEqual(ids(rows, 0), [2, 3, 4, 1])
  assert.deepEqual(ids(rows, 1), [5, 6])
  assert.deepEqual(rows, await D.queryAllCollections())
  assert.equal(db.prepare('SELECT COUNT(*) n FROM collections WHERE dateModified>0').get().n, 4)
  rows = await D.moveCollection(1, 0, 0, rows)
  assert.deepEqual(ids(rows, 0), [1, 2, 3, 4])
  rows = await D.moveCollection(8, 2, 2, rows)
  assert.deepEqual(ids(rows, 2), [9, 10, 8])
  assert.deepEqual(state().slice(1), before.slice(1))
  assert.deepEqual(events(), [])
})

test('long-distance move respects the displayed name tie-breaker, even if the caller releases its snapshot', async t => {
  const { D, db } = fixture(t)
  const insert = db.prepare('INSERT INTO collections(id,name,parentId,sortOrder) VALUES(?, ?, 5, 0)')
  for (let id = 11; id <= 510; id++) insert.run(id, 'Node ' + (511 - id))
  const rows = await D.queryAllCollections()
  const order = ids(rows, 5)
  const [last] = order.splice(-1)
  order.splice(2, 0, last)
  const pending = D.moveCollection(last, 5, 2, rows)
  rows.length = 0
  const saved = await pending
  assert.deepEqual(ids(saved, 5), order)
  assert.deepEqual(saved.filter(c => c.parentId === 5).map(c => c.sortOrder), order.map((_, i) => i))
  assert.deepEqual(saved, await D.queryAllCollections())
})

test('reparent and undo place the whole subtree, preserve membership and deduplicate cloud events', async t => {
  const { D, state, events } = fixture(t)
  const initial = await D.queryAllCollections()
  const links = state()[1]
  const rows = await D.moveCollection(5, 2, 1, initial)
  assert.deepEqual(ids(rows, 1), [6])
  assert.deepEqual(ids(rows, 2), [8, 5, 9, 10])
  assert.deepEqual(ids(rows, 5), [7])
  assert.deepEqual(state()[1], links)
  assert.deepEqual(events(), [['move', 31], ['move', 32]])
  const roots = await D.moveCollection(5, 0, -1, rows)
  assert.deepEqual(ids(roots, 0), [1, 2, 3, 4, 5])
  assert.deepEqual(await D.moveCollection(5, 2, 1, roots), rows)
  assert.deepEqual(await D.moveCollection(5, 1, 0, rows), initial)
  assert.deepEqual(state()[1], links)
})

test('unchanged drop and invalid destinations never modify the database', async t => {
  const { D, state } = fixture(t)
  const before = state()
  const rows = await D.queryAllCollections()
  await D.moveCollection(2, 0, 1, rows)
  for (const [id, parent, index] of [[1, 1, 0], [1, 7, 0], [2, 999, 0], [25, 1, 0], [0, 1, 0],
    [5, -1, 0], [5, 1, 2], [5, 1, -2], [5, 1, NaN], [5, 1, 0.5]]) {
    await assert.rejects(D.moveCollection(id, parent, index, rows))
  }
  assert.deepEqual(state(), before)
})

test('stale drag, undo, destination ancestry and concurrent changes are validated in the writer queue', async t => {
  const { D, db } = fixture(t)
  const rows = await D.queryAllCollections()
  const winner = D.moveCollection(1, 0, 3, rows)
  const stale = D.moveCollection(4, 0, 0, rows)
  const snapshot = await winner
  await assert.rejects(stale, /order changed/)
  const changed = await D.moveCollection(4, 0, 0, snapshot)
  await assert.rejects(D.moveCollection(1, 0, 0, snapshot), /order changed/)
  await D.moveCollection(8, 2, 2, changed)
  await assert.rejects(D.moveCollection(5, 2, -1, changed), /order changed/)
  db.exec('UPDATE collections SET parentId=8 WHERE id=3')
  await assert.rejects(D.moveCollection(5, 3, 0, changed), /Invalid collection parent/)
})

test('mid-batch, sync-event and commit failures roll back order, parent, timestamps and article changes', async t => {
  const { D, db, state } = fixture(t)
  const initial = state()
  const rows = await D.queryAllCollections()
  db.exec("CREATE TRIGGER busy BEFORE UPDATE ON collections WHEN old.id=9 BEGIN SELECT RAISE(ABORT,'busy'); END")
  await assert.rejects(D.moveCollection(5, 2, 0, rows), /busy/)
  assert.deepEqual(state(), initial)
  db.exec("DROP TRIGGER busy; CREATE TRIGGER sync BEFORE INSERT ON cloud_sync_events BEGIN SELECT RAISE(ABORT,'disk'); END")
  await assert.rejects(D.moveCollection(5, 2, 0, rows), /disk/)
  assert.deepEqual(state(), initial)
  db.exec('DROP TRIGGER sync')
  await assert.rejects(D.updateCollectionSortOrders([{ id: 2, sortOrder: 7 }, { id: 999, sortOrder: 0 }]))
  assert.deepEqual(state(), initial)
  D.store.commit = () => { throw Error('commit') }
  await assert.rejects(D.moveCollection(5, 2, 0, rows), /commit/)
  assert.deepEqual(state(), initial)
})
