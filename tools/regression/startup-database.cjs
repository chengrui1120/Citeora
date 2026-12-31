'use strict'
// node --test tools/regression/startup-database.cjs
const { test } = require('node:test')
const assert = require('node:assert/strict')
const { DatabaseSync } = require('node:sqlite')
const { stripTypeScriptTypes } = require('node:module')
const { readFileSync } = require('node:fs')
const { join } = require('node:path')

const source = readFileSync(join(__dirname, '../../entry/src/main/ets/model/DBHelper.ets'), 'utf8')
const createHelper = Function('relationalStore', 'AppStorage', 'hilog', stripTypeScriptTypes(
  source.replace(/^import .*$/gm, '').replace(/^export /gm, '')
) + '\nreturn DBHelper')

class RdbPredicates {
  constructor(table) { this.table = table }
  equalTo(column, value) { this.column = column; this.value = value; return this }
}

function database(t) {
  const db = new DatabaseSync(':memory:')
  t.after(() => db.close())
  return db
}

// Each instance represents a cold start, optionally over the same SQLite library.
// Count actual schema/data changes separately from no-op IF NOT EXISTS statements.
function launch(db) {
  const published = new Map()
  const trace = { reads: [], writes: [], rows: 0, commits: [], rollbacks: [], autocommits: 0 }
  const changes = db.prepare('SELECT schema_version, total_changes() AS n FROM pragma_schema_version')
  let batch = null
  function write(sql, args = []) {
    trace.writes.push(sql)
    if (batch) batch.push(sql)
    if (trace.intercept?.(sql) === false) return
    const before = changes.get()
    const result = db.prepare(sql).run(...args)
    const after = changes.get()
    if (!batch && (before.schema_version !== after.schema_version || before.n !== after.n)) {
      trace.autocommits++
    }
    return result.changes
  }
  const store = {
    beginTransaction() { db.exec('BEGIN'); batch = [] },
    commit() { db.exec('COMMIT'); trace.commits.push(batch); batch = null },
    rollBack() { db.exec('ROLLBACK'); trace.rollbacks.push(batch); batch = null },
    executeSql: write,
    delete: p => write('DELETE FROM ' + p.table + ' WHERE ' + p.column + '=?', [p.value]),
    querySql(sql, args = []) {
      trace.reads.push(sql)
      const rows = db.prepare(sql).all(...args)
      const columns = Object.keys(rows[0] || {})
      let i = -1
      const get = index => rows[i][columns[index]]
      return {
        goToNextRow() { if (++i >= rows.length) return false; trace.rows++; return true },
        getColumnIndex: key => columns.indexOf(key), getLong: get, getDouble: get, getString: get,
        isColumnNull: index => get(index) === null, close() {}
      }
    }
  }
  const D = createHelper({ RdbPredicates, SecurityLevel: {}, ConflictResolution: {}, getRdbStore: async () => store },
    { get: key => published.get(key), setOrCreate: (key, value) => published.set(key, value) },
    { info() {}, warn() {}, error() {} })
  D.configureBibKeys(item => 'key' + item.id, (key, n) => key + n, () => true)
  return { D, trace, published }
}

function checkSchemaReads(trace) {
  const reads = trace.reads.filter(sql => /^PRAGMA table_info/i.test(sql))
  const alters = trace.writes.filter(sql => /^\s*ALTER TABLE/i.test(sql))
  // One read per table, plus one fresh verification immediately after every ALTER.
  for (const sql of new Set(reads)) {
    const table = sql.match(/\((\w+)\)/)[1]
    const additions = alters.filter(stmt => stmt.trim().split(/\s+/)[2] === table)
    assert.equal(reads.filter(query => query === sql).length, 1 + additions.length, table)
  }
  assert.ok(reads.length > 0)
  return reads.length
}

test('first launch batches base schema and indexes, retaining startup probes and explicit integrity checks', async t => {
  const db = database(t)
  const { D, trace, published } = launch(db)
  await D.init({})
  const creation = trace.commits.find(group => group.some(sql => sql.includes('CREATE TABLE IF NOT EXISTS rss_feeds')))
  const indexes = trace.commits.find(group => group.some(sql => sql.includes('idx_rss_articles_feed_read_date')))
  assert.equal(creation.length, 27)
  assert.equal(indexes.length, 18)
  assert.ok(creation.some(sql => sql.includes('citeora_app_metadata')))
  assert.ok(indexes.some(sql => sql.includes('idx_cloud_sync_tombstones_deleted')))
  assert.ok(checkSchemaReads(trace) <= 28) // 51 without deduplication
  assert.ok(trace.autocommits <= 49) // 94 before batching
  assert.ok(trace.rows < 400)
  assert.ok(trace.reads.some(sql => sql.includes('SELECT id FROM local_articles LIMIT 1')))
  assert.ok(!trace.reads.some(sql => /quick_check/.test(sql)))
  assert.equal(db.prepare('SELECT id FROM citeora_startup_probe').get().id, 1)
  assert.equal(published.get('localDataVersion'), 1)
  assert.equal(await D.runFullIntegrityCheck(), true)
  assert.ok(trace.reads.some(sql => /quick_check/.test(sql)))
})

// Independent legacy subset. Missing columns must be installed and backfilled
// even if a previous attempt already committed part of the migration.
function legacy(db) {
  db.exec(`
    CREATE TABLE local_articles (id INTEGER PRIMARY KEY, title TEXT, author TEXT, year INTEGER,
      publication TEXT, doi TEXT, keywords TEXT, summary TEXT, filePath TEXT, fileType TEXT,
      link TEXT, readStatus INTEGER, isStarred INTEGER, dateAdded INTEGER, dateModified INTEGER, bibKey TEXT);
    INSERT INTO local_articles (id,title,bibKey) VALUES (1,'Saved title','LockedKey');
    CREATE TABLE attachments (id TEXT PRIMARY KEY, itemId INTEGER, fileName TEXT, relativePath TEXT,
      fileSize INTEGER, mimeType TEXT, isPrimary INTEGER, createdTime INTEGER);
    INSERT INTO attachments (id,itemId,isPrimary,fileSize,relativePath)
      VALUES ('pdf1',1,1,12001,'Storage/pdf1/main.pdf'),('pdf2',1,0,12002,'Storage/pdf2/extra.pdf');
    CREATE TABLE rss_feeds (id INTEGER PRIMARY KEY, url TEXT, title TEXT, description TEXT,
      link TEXT, lastSyncTime INTEGER, autoRefreshInterval INTEGER);
    INSERT INTO rss_feeds(id,url,title) VALUES(5,'https://example.test/rss','Feed');
  `)
}

test('legacy upgrade backfills primary attachment state and repeated cold opens keep library data intact', async t => {
  const db = database(t)
  legacy(db)
  const first = launch(db)
  await first.D.init({})
  checkSchemaReads(first.trace)
  const item = db.prepare('SELECT * FROM local_articles WHERE id=1').get()
  assert.equal(item.hasPrimaryAttachment, 1)
  assert.equal(item.bibKey, 'LockedKey')
  assert.equal(db.prepare('SELECT readRetentionDays FROM rss_feeds WHERE id=5').get().readRetentionDays, 3)
  assert.equal(db.prepare("SELECT promotionDigest FROM attachments WHERE id='pdf2'").get().promotionDigest, '')
  db.exec(`
    INSERT INTO collections (id,name) VALUES (1,'Saved');
    INSERT INTO collection_articles VALUES (1,1);
    INSERT INTO pdf_annotations VALUES (1,'[{"kind":"highlight"}]',42);
    INSERT INTO pdf_reading_states (articleId,currentPage,totalPages,lastReadTime) VALUES (1,7,15,12345);
    INSERT INTO notes (articleId,content) VALUES (1,'Remember me');
  `)
  const tables = ['local_articles', 'rss_feeds', 'attachments', 'collections', 'collection_articles',
    'pdf_annotations', 'pdf_reading_states', 'notes', 'citeora_app_metadata']
  const snapshot = () => tables.map(name => db.prepare('SELECT * FROM ' + name + ' ORDER BY rowid').all())
  const before = snapshot()
  const reopened = launch(db)
  await reopened.D.init({})
  assert.deepEqual(snapshot(), before)
  assert.ok(!reopened.trace.writes.some(sql => /^\s*ALTER TABLE/i.test(sql)))
  assert.ok(checkSchemaReads(reopened.trace) <= 13) // 36 before deduplication
  assert.ok(reopened.trace.rows < 160)
  assert.equal(reopened.trace.autocommits, 1) // read/write probe
  assert.equal(await reopened.D.runFullIntegrityCheck(), true)
})

for (const [stage, match, rolledBack] of [
  ['base tables', 'CREATE TABLE IF NOT EXISTS pdf_annotations', 'rss_articles'],
  ['performance indexes', 'idx_ai_messages_chat', 'idx_local_articles_link']
]) {
  test(stage + ' roll back together on DDL failure and retry without losing existing data', async t => {
    const db = database(t)
    legacy(db)
    const { D, trace, published } = launch(db)
    trace.intercept = sql => { if (sql.includes(match)) throw Error('injected DDL failure') }
    await assert.rejects(D.init({}), /injected DDL failure/)
    assert.equal(D.store, null)
    assert.equal(published.size, 0)
    assert.equal(trace.rollbacks.length, 1)
    assert.ok(trace.rollbacks[0].some(sql => sql.includes(rolledBack)))
    const exists = () => !!db.prepare('SELECT 1 FROM sqlite_schema WHERE name=?').get(rolledBack)
    assert.equal(exists(), false)
    assert.equal(db.prepare('SELECT title FROM local_articles').get().title, 'Saved title')
    trace.intercept = undefined
    await D.init({})
    assert.equal(exists(), true)
    assert.equal(published.get('localDataVersion'), 1)
    assert.equal(db.prepare('SELECT count(*) AS n FROM attachments').get().n, 2)
    assert.equal(await D.runFullIntegrityCheck(), true)
  })
}

test('an acknowledged but unapplied ALTER fails verification, and retry reads the current schema', async t => {
  const db = database(t)
  const { D, trace, published } = launch(db)
  trace.intercept = sql => !sql.includes('ALTER TABLE rss_feeds ADD COLUMN lastModified')
  await assert.rejects(D.init({}), /migration did not create rss_feeds\.lastModified/)
  assert.equal(published.size, 0)
  db.exec('ALTER TABLE rss_feeds DROP COLUMN etag')
  trace.intercept = undefined
  await D.init({})
  const names = db.prepare('PRAGMA table_info(rss_feeds)').all().map(row => row.name)
  assert.ok(names.includes('etag') && names.includes('lastModified'))
  assert.equal(published.get('localDataVersion'), 1)
})

test('a failed startup write probe leaves the old library intact and unpublished until retry', async t => {
  const db = database(t)
  legacy(db)
  const { D, trace, published } = launch(db)
  trace.intercept = sql => {
    if (sql.includes('INSERT OR REPLACE INTO citeora_startup_probe')) throw Error('read-only storage')
  }
  await assert.rejects(D.init({}), /read-only storage/)
  assert.equal(D.store, null)
  assert.equal(D.ftsAvailable, false)
  assert.equal(published.size, 0)
  assert.equal(db.prepare('SELECT count(*) AS n FROM attachments').get().n, 2)
  trace.intercept = undefined
  await D.init({})
  assert.equal(db.prepare('SELECT id FROM citeora_startup_probe').get().id, 1)
  assert.equal(published.get('localDataVersion'), 1)
  assert.equal(await D.runFullIntegrityCheck(), true)
})

for (const attachment of [true, false]) {
  const table = attachment ? 'local_articles' : 'rss_articles'
  const col = attachment ? 'hasPrimaryAttachment' : 'readModifiedAt'
  test('a failed ' + col + ' backfill rolls back the column and retries exactly once', async t => {
    const db = database(t)
    legacy(db)
    if (!attachment) {
      await launch(db).D.init({})
      db.exec(`
        DROP TRIGGER rss_apply_pending_read_v2;
        DROP TRIGGER rss_apply_promoted_guid;
        ALTER TABLE rss_articles DROP COLUMN readModifiedAt;
        INSERT INTO rss_articles(id,feedId,guid,isRead) VALUES(1,5,'a',0),(2,5,'other',0),(3,5,'read',1);
        INSERT INTO read_state_snapshots VALUES (5,'a'),(5,'expired'),(5,'read');
      `)
    }
    const { D, trace, published } = launch(db)
    const match = sql => sql.includes('UPDATE ' + table + ' SET ' + col)
    trace.intercept = sql => { if (match(sql)) throw Error('injected backfill failure') }
    await assert.rejects(D.init({}), /injected backfill failure/)
    assert.equal(published.size, 0)
    assert.equal(db.prepare('PRAGMA table_info(' + table + ')').all().some(row => row.name === col), false)
    assert.equal(db.prepare('SELECT count(*) AS n FROM attachments').get().n, 2)
    const retry = launch(db)
    await retry.D.init({})
    const rows = () => db.prepare('SELECT ' + col + ' AS value FROM ' + table + ' ORDER BY id').all().map(row => row.value)
    assert.deepEqual(rows(), attachment ? [1] : [1, 0, 0])
    if (!attachment) db.exec('UPDATE rss_articles SET readModifiedAt=77 WHERE id=1')
    const again = launch(db)
    await again.D.init({})
    assert.equal(again.trace.writes.some(match), false)
    assert.deepEqual(rows(), attachment ? [1] : [77, 0, 0])
    assert.equal(await again.D.runFullIntegrityCheck(), true)
  })
}

test('a missing search index and an interrupted rebuild cannot leave only new papers searchable', async t => {
  const db = database(t)
  await launch(db).D.init({})
  db.exec("INSERT INTO local_articles(id,title,bibKey) VALUES(71,'Nautilus old','Old71'); DROP TABLE local_articles_fts")
  const failed = launch(db)
  failed.trace.intercept = sql => { if (sql.includes("VALUES('rebuild')")) throw Error('interrupted rebuild') }
  await failed.D.init({})
  assert.equal(failed.D.ftsAvailable, false)
  assert.equal(db.prepare("SELECT id FROM local_articles WHERE title LIKE '%Nautilus%'").get().id, 71)
  const retry = launch(db)
  await retry.D.init({})
  assert.equal(retry.D.ftsAvailable, true)
  db.exec("INSERT INTO local_articles(id,title,bibKey) VALUES(72,'Nautilus new','New72')")
  const match = "SELECT rowid AS id FROM local_articles_fts WHERE local_articles_fts MATCH 'Nautilus' ORDER BY rowid"
  assert.deepEqual(db.prepare(match).all().map(row => row.id), [71, 72])
  const again = launch(db)
  await again.D.init({})
  assert.equal(again.trace.writes.some(sql => sql.includes("VALUES('rebuild')")), false)
  assert.deepEqual(db.prepare(match).all().map(row => row.id), [71, 72])
  assert.equal(await again.D.runFullIntegrityCheck(), true)
})

test('a large restored session checks IDs in bounded batches and preserves order and focus', async t => {
  const db = database(t)
  const { D, trace } = launch(db)
  await D.init({})
  db.exec(`
    WITH RECURSIVE numbers(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM numbers WHERE i<502)
    INSERT INTO local_articles(id,title,bibKey,deletedAt)
    SELECT i,'Paper'||i,'Key'||i,CASE WHEN i=7 THEN 50 ELSE 0 END FROM numbers;
  `)
  const code = ['model/WorkspaceTab', 'services/WorkspaceSessionManager'].map(file =>
    readFileSync(join(__dirname, '../../entry/src/main/ets/' + file + '.ets'), 'utf8')
      .replace(/^import .*$/gm, '').replace(/^export /gm, '')).join('\n')
  const prefs = { getActiveTabId: () => 'pdf_42', getSelectedNodeId: () => 'col_reading' }
  const { Tab, Session } = Function('$r', 'DBHelper', 'PreferencesUtil', 'hilog', stripTypeScriptTypes(code) +
    '\nreturn { Tab: WorkspaceTab, Session: WorkspaceSessionManager }')(id => id, D, prefs, { info() {} })
  const ids = Array.from({ length: 503 }, (_, i) => 503 - i)
  prefs.getWorkspaceTabs = async () => [Tab.reading(), ...ids.map(id => Tab.pdf(id, 'P' + id)), Tab.pdf(42, 'duplicate')]
  const before = trace.reads.length
  await Session.init()
  const queries = trace.reads.slice(before)
  assert.equal(queries.length, 2)
  assert.ok(queries.every(sql => /^SELECT id FROM local_articles WHERE deletedAt=0 AND id IN/.test(sql)))
  assert.deepEqual(queries.map(q => q.split('?').length - 1), [500, 3])
  assert.deepEqual(Session.getPdfTabs().map(tab => tab.articleId), ids.filter(i => i !== 7 && i !== 503))
  assert.equal(Session.getActiveTabId(), 'pdf_42')
  assert.equal(Session.getCurrentContext().id, 'col_reading')
})
