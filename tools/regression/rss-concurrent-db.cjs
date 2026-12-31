'use strict'
// Run the production queue, SQL and pending-read triggers against a single
// connection. Even an uncommitted article is visible on this connection.
const { test } = require('node:test')
const assert = require('node:assert/strict')
const { readFileSync } = require('node:fs')
const { join } = require('node:path')
const suite = readFileSync(join(__dirname, 'library.cjs'), 'utf8').replaceAll('\r', '')
const { load, source, fixture } = Function('require', '__dirname',
  suite.slice(0, suite.indexOf("\ntest('")) + '\nreturn { load, source, fixture }')(require, __dirname)
const Article = load(source('model/RssArticle').replace('@Observed', ''), {}, 'RssArticle')

async function setup(t) {
  const { db, DBHelper: b } = fixture(t)
  db.exec("INSERT INTO rss_feeds(url,title,dateModified) VALUES ('one','One',11), ('two','Two',22)")
  await b.migrateRssUniqueness()
  b.queryAllFeeds = async () => db.prepare('SELECT * FROM rss_feeds').all()
  const notices = []
  b.notifyLibraryChangedForSync = () => notices.push(db.isTransaction)
  const insert = (guid, feedId = 1) => b.insertArticleIfAbsent(
    Object.assign(new Article(), { guid, feedId, contentFingerprint: 'fp-' + guid }),
    feedId === 1 ? 'one' : 'two')
  const live = () => db.prepare('SELECT isRead FROM rss_articles ORDER BY id').all().map(r => r.isRead)
  const modified = () => db.prepare('SELECT dateModified FROM rss_feeds ORDER BY id').all().map(r => r.dateModified)
  const exportReads = async () => {
    const state = { feedUrl: 'one', addedKeys: [], removedKeys: [] }
    await b.readCommittedImport(() => b.exportReadState(1, state, 0))
    return state
  }
  return { b, db, insert, notices, live, modified, exportReads }
}

function pause() {
  const started = Promise.withResolvers(), done = Promise.withResolvers()
  return { wait: async () => { started.resolve(); await done.promise }, entered: started.promise, resume: done.resolve }
}

test('feed mark-all spans all committed pages but excludes a refresh queued behind a cloud read', async t => {
  const { db, b, insert, notices, modified } = await setup(t)
  const old = db.prepare('INSERT INTO rss_articles(feedId, guid, dateAdded) VALUES(1,?,?)')
  for (let i = 0; i < 725; ++i) old.run('old-' + i, i ? Date.now() + 10000 : 0)
  await insert('other', 2)
  const hold = pause(), reading = b.readCommittedImport(hold.wait)
  await hold.entered
  const refresh = insert('new'), mark = b.markAllReadByFeedId(1)
  hold.resume()
  await Promise.all([reading, refresh, mark])
  assert.equal(db.prepare('SELECT count(*) AS n FROM rss_articles WHERE isRead=1').get().n, 725)
  assert.deepEqual(db.prepare('SELECT guid FROM rss_articles WHERE isRead=0 ORDER BY id').all().map(x => x.guid),
    ['other', 'new'])
  assert.equal(modified()[1], 22)
  assert.deepEqual(notices, [false])
})

test('root mark-all excludes a row already inserted but not committed, even at the same millisecond', async t => {
  const { db, b, insert, notices, live, exportReads } = await setup(t)
  t.mock.method(Date, 'now', () => 1777000000000)
  await insert('old')
  await insert('other', 2)
  const hold = pause(), marker = b.markRssArticleSeenUnlocked
  b.markRssArticleSeenUnlocked = async (...args) => {
    if (db.prepare("SELECT 1 FROM rss_articles WHERE guid='new'").get()) await hold.wait()
    return marker.apply(b, args)
  }
  const refresh = insert('new')
  await hold.entered
  const mark = b.markAllRssArticlesRead(), next = insert('future', 2)
  hold.resume()
  await Promise.all([refresh, mark, next])
  assert.deepEqual(live(), [1, 1, 0, 0])
  assert.deepEqual((await exportReads()).addedKeys, ['old'])
  await b.markAllRssArticlesRead()
  assert.deepEqual(live(), [1, 1, 1, 1])
  assert.deepEqual(notices, [false, false])
})

test('pending and deferred choices already committed are marked, a new cloud unread stays unread', async t => {
  const { db, b, notices, exportReads } = await setup(t)
  db.exec("INSERT INTO rss_pending_reads VALUES(1,'old',0,5), (2,'other',0,6);" +
    "INSERT INTO rss_deferred_reads VALUES(1,'hidden',0,7,7), (2,'other-hidden',0,9,9)")
  const hold = pause(), write = b.store.executeSql
  b.store.executeSql = async (sql, args) => {
    const result = write(sql, args)
    if (sql.includes('INSERT OR REPLACE INTO rss_pending_reads') && args.includes('new')) await hold.wait()
    return result
  }
  const merge = b.commitArchiveSubscriptions([], [], [
    { feedUrl: 'one', addedKeys: [], removedKeys: ['new'], removedAt: [100] }
  ])
  await hold.entered
  const mark = b.markAllReadByFeedId(1)
  hold.resume()
  await Promise.all([merge, mark])
  const state = await exportReads()
  assert.deepEqual(state.addedKeys, ['old'])
  assert.deepEqual(state.removedKeys, ['new'])
  assert.deepEqual(state.removedAt, [100])
  assert.deepEqual(db.prepare('SELECT isRead FROM rss_deferred_reads ORDER BY feedId').all().map(x => x.isRead), [1, 0])
  assert.equal(db.prepare('SELECT isRead FROM rss_pending_reads WHERE feedId=2').get().isRead, 0)
  assert.deepEqual(notices, [false])
})

test('archives with matched articles skip the pending-row lookup and missing articles share it', async t => {
  const { db, b, live } = await setup(t)
  db.exec("INSERT INTO rss_articles(feedId,guid,isRead,readModifiedAt) VALUES(1,'first',1,10),(1,'second',0,0)")
  const query = b.store.querySql.bind(b.store)
  let lookups = 0
  b.store.querySql = (sql, ...args) => {
    if (/max\(rowid\).*FROM rss_pending_reads/i.test(sql)) lookups++
    return query(sql, ...args)
  }
  await b.commitArchiveSubscriptions([], [], [
    { feedUrl: 'one', addedKeys: ['second'], addedAt: [20], removedKeys: ['first'], removedAt: [20] }
  ])
  assert.deepEqual(live(), [0, 1])
  assert.equal(lookups, 0)
  await b.commitArchiveSubscriptions([], [], [
    { feedUrl: 'one', addedKeys: [], removedKeys: ['waiting1','waiting2'], removedAt: [25,26] },
    { feedUrl: 'two', addedKeys: [], removedKeys: ['waiting3'], removedAt: [27] }
  ])
  assert.equal(lookups, 1)
  assert.equal(db.prepare('SELECT count(*) n FROM rss_pending_reads WHERE isRead=0').get().n, 3)
})

test('a concurrent remote unread of a previously read article survives the bulk click and a stale replay', async t => {
  const { db, b, notices, live, exportReads } = await setup(t)
  db.exec("INSERT INTO rss_articles(feedId,guid,isRead,readModifiedAt) VALUES(1,'a',1,10),(1,'b',0,0)")
  const hold = pause(), reading = b.readCommittedImport(hold.wait)
  await hold.entered
  const merge = b.commitArchiveSubscriptions([], [], [
    { feedUrl: 'one', addedKeys: [], removedKeys: ['a'], removedAt: [20] }
  ])
  const mark = b.markAllRssArticlesRead()
  hold.resume()
  await Promise.all([reading, merge, mark])
  await b.commitArchiveSubscriptions([], [], [
    { feedUrl: 'one', addedKeys: ['a'], removedKeys: [], addedAt: [19] }
  ])
  assert.deepEqual(live(), [0, 1])
  const state = await exportReads()
  assert.deepEqual(state.addedKeys, ['b'])
  assert.deepEqual(state.removedKeys, ['a'])
  assert.deepEqual(state.removedAt, [20])
  assert.deepEqual(notices, [false])
})

test('absent, unchanged and empty writes do not touch feeds, advance read clocks or schedule uploads', async t => {
  const { db, b, insert, notices, modified } = await setup(t)
  await insert('existing')
  await b.updateArticleReadStatus(99, true)
  await b.updateArticleReadStatus(1, false)
  await b.markAllReadByFeedId(2)
  assert.deepEqual(notices, [])
  assert.deepEqual(modified(), [11, 22])
  await b.markAllRssArticlesRead()
  const stamp = modified()
  assert.ok(stamp[0] > 11)
  assert.equal(stamp[1], 22)
  t.mock.method(Date, 'now', () => stamp[0] + 100)
  await b.updateArticleReadStatus(1, true)
  await b.markAllReadByFeedId(1)
  await b.markAllRssArticlesRead()
  assert.equal(db.prepare('SELECT readModifiedAt FROM rss_articles').get().readModifiedAt, stamp[0])
  assert.deepEqual(modified(), stamp)
  assert.deepEqual(notices, [false])
})

test('a rejected write leaves no notification or stale ceiling for the next click', async t => {
  const { b, db, insert, live, notices, modified } = await setup(t)
  await insert('old')
  db.exec("CREATE TRIGGER fail BEFORE UPDATE OF isRead ON rss_articles BEGIN SELECT RAISE(ABORT, 'disk'); END")
  const refresh = insert('new'), failed = b.markAllRssArticlesRead()
  await refresh
  await assert.rejects(failed, /disk/)
  assert.deepEqual(notices, [])
  assert.deepEqual(modified(), [11, 22])
  assert.deepEqual(live(), [0, 0])
  db.exec('DROP TRIGGER fail')
  await b.markAllReadByFeedId(1)
  assert.deepEqual(live(), [1, 1])
  assert.deepEqual(notices, [false])
})

test('a lost commit acknowledgement cannot expose new articles or cloud unreads to a queued click', async t => {
  const { b, db, live, insert, notices } = await setup(t)
  db.exec("INSERT INTO rss_articles(feedId,guid,isRead,readModifiedAt) VALUES(1,'old',0,0),(1,'read',1,10)")
  const commit = b.store.commit
  let missing = 2
  b.store.commit = () => {
    commit()
    if (missing-- > 0) throw Error('lost acknowledgement')
  }
  const refresh = insert('new'), merge = b.commitArchiveSubscriptions([], [], [
    { feedUrl: 'one', addedKeys: [], removedKeys: ['read', 'remote'], removedAt: [30, 40] }
  ])
  const mark = b.markAllRssArticlesRead()
  await Promise.all([assert.rejects(refresh, /lost acknowledgement/),
    assert.rejects(merge, /lost acknowledgement/), mark])
  assert.deepEqual(live(), [1, 0, 0])
  assert.equal(db.prepare("SELECT isRead FROM rss_pending_reads WHERE articleKey='remote'").get().isRead, 0)
  assert.deepEqual(notices, [false])
})
