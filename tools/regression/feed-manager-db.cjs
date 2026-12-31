'use strict'
// Exercise the production plan and SQL with the in-memory HarmonyOS store adapter.
const { test } = require('node:test')
const assert = require('node:assert/strict')
const { readFileSync } = require('node:fs')
const { join } = require('node:path')
const suite = readFileSync(join(__dirname, 'library.cjs'), 'utf8').replaceAll('\r', '')
const { load, source, rssSyncPage } = Function('require', '__dirname',
  suite.slice(0, suite.indexOf("\ntest('")) +
  suite.slice(suite.indexOf('\nfunction rssSyncPage('), suite.indexOf('\nfunction rssSyncResponse(')) +
  '\nreturn { load, source, rssSyncPage }')(require, __dirname)
const RssFeed = load(source('model/RssFeed'), {}, 'RssFeed')
const RssArticle = load(source('model/RssArticle').replace('@Observed', ''), {}, 'RssArticle')
const { FeedDraft, FeedManagementPlan } = load(source('model/FeedManagement').replaceAll('@Observed', ''),
  { RssFeed, RssArticle }, '({ FeedDraft, FeedManagementPlan })')
const orderKey = 'layout:rssFeedOrder:v1'
const ids = rows => rows.map(row => row.id)
const item = guid => Object.assign(new RssArticle(), { guid, title: guid, contentFingerprint: 'key-' + guid })
const draft = (row, changes) => Object.assign(new FeedDraft(row), changes)
const reorder = (rows, order) => new FeedManagementPlan(rows, order.map(i => draft(rows[i])), [])

function database(t) {
  const { db, DBHelper: d, RssParser } = rssSyncPage(t)
  db.exec(`
    UPDATE rss_feeds SET etag='etag-'||id, lastModified='v1', lastSyncTime=44, notModifiedStreak=2;
    INSERT INTO rss_articles(feedId,guid,title,isRead,readModifiedAt) VALUES
      (1,'old','Old',0,0),(2,'kept','Kept',1,55),(3,'retired','Retired',0,0);
    INSERT INTO rss_pending_reads VALUES (1,'pending',1,45),(2,'future',1,46);
    INSERT INTO read_state_snapshots VALUES (1,'old'),(2,'kept');
    INSERT INTO rss_seen_articles(feedId,identityKey) VALUES (1,'old'),(2,'kept');
  `)
  // Record the number of completed SQLite commits when each sync signal fires.
  const signals = [], commit = d.store.commit
  let commits = 0
  d.store.commit = () => { commit(); commits++ }
  d.notifyLibraryChangedForSync = () => signals.push(commits)
  return { db, d, RssParser, signals }
}

function snapshot(db, includeMetadata = true) {
  const tables = ['rss_feeds', 'feed_revisions', 'rss_articles', 'rss_pending_reads', 'rss_deferred_reads',
    'rss_seen_articles', 'rss_rdf_keys', 'read_state_snapshots', 'sqlite_sequence']
  if (includeMetadata) tables.push('citeora_app_metadata')
  return Object.fromEntries(tables.map(table => [table, db.prepare('SELECT * FROM ' + table + ' ORDER BY rowid').all()]))
}

function mixed(rows) {
  const [first, second, third] = rows
  const plan = new FeedManagementPlan(rows, [
    draft(second, { title: ' Renamed ', refreshIntervalMinutes: 90, unreadRetentionDays: 80 }),
    draft(undefined, { id: -1, url: 'https://example.test/new', title: 'New' }),
    draft(first, { url: 'https://example.test/replacement' })
  ], [third.id])
  Object.assign(plan.edits.find(row => row.id === first.id), {
    etag: 'replacement', lastModified: 'v2', lastSyncTime: 100
  })
  plan.articles.set(-1, [item('new')])
  plan.articles.set(first.id, [item('replacement')])
  return plan
}

test('local order survives a fresh helper without changing backup order, clocks, reads or HTTP cache', async t => {
  const { db, d, signals } = database(t)
  const before = snapshot(db, false)
  const rows = await d.queryAllFeeds(true)
  assert.deepEqual(ids(rows), [1, 2, 3])
  assert.equal(await d.saveManagedFeeds(reorder(rows, [2, 0, 1])), 0)
  assert.deepEqual(ids(await d.queryAllFeeds()), [1, 2, 3])
  assert.deepEqual(snapshot(db, false), before)
  assert.deepEqual(signals, [])
  const next = rssSyncPage(t).DBHelper
  next.store = d.store
  d.store = null
  assert.deepEqual(await d.queryAllFeeds(true), [])
  assert.deepEqual(ids(await next.queryAllFeeds(true)), [3, 1, 2])
  assert.deepEqual(await next.queryAllUnreadCounts(), { feed_1: 1, feed_3: 1 })
})

test('old duplicate URLs retain separate IDs, malformed order ignores duplicates and appends arrivals', async t => {
  const { db, d } = database(t)
  db.exec("INSERT INTO rss_feeds(url,title) VALUES ('feed','Legacy copy')")
  const put = db.prepare('INSERT OR REPLACE INTO citeora_app_metadata VALUES (?,?)')
  put.run(orderKey, 'n/a,-1,0,99,02')
  assert.deepEqual(ids(await d.queryAllFeeds(true)), [1, 2, 3, 4])
  put.run(orderKey, '4,4,99,broken,2')
  const rows = await d.queryAllFeeds(true)
  assert.deepEqual(ids(rows), [4, 2, 1, 3])
  await d.deleteFeed(1, rows[2])
  assert.deepEqual(await d.queryRetiredFeeds(), [])
  await d.commitArchiveSubscriptions([RssFeed.of('https://example.test/remote', 'Remote', '', '')], [], [])
  assert.deepEqual(ids(await d.queryAllFeeds(true)), [4, 2, 3, 5])
  assert.deepEqual(ids(await d.queryAllFeeds()), [2, 3, 4, 5])
})

test('queued reorders cannot overwrite a newer order, membership or registration', async t => {
  const { d, db, signals } = database(t)
  const rows = await d.queryAllFeeds(true)
  const first = d.saveManagedFeeds(reorder(rows, [1, 0, 2]))
  const late = d.saveManagedFeeds(reorder(rows, [2, 1, 0]))
  await Promise.all([first, assert.rejects(late, /Feed changed/)])
  const current = await d.queryAllFeeds(true)
  assert.deepEqual(ids(current), [2, 1, 3])
  const stale = reorder(current, [1, 2, 0])
  db.exec("INSERT INTO feed_revisions VALUES ('feed',120,1,119)")
  await assert.rejects(d.saveManagedFeeds(stale), /Feed changed/)
  db.exec("DELETE FROM feed_revisions; INSERT INTO rss_feeds(url,title) VALUES ('extra','Extra')")
  await assert.rejects(d.saveManagedFeeds(stale), /Feed changed/)
  assert.deepEqual(ids(await d.queryAllFeeds(true)), [2, 1, 3, 4])
  assert.deepEqual(signals, [])
})

test('invalid plans cannot silently drop, duplicate, recycle or create subscriptions', async t => {
  const { db, d, signals } = database(t)
  const rows = await d.queryAllFeeds(true)
  const before = snapshot(db)
  for (const order of [[1, 3], [2, 2, 1], [1, 2, 99], [1, 2, 3, -1]]) {
    const plan = reorder(rows, [0, 1, 2])
    plan.order = order
    await assert.rejects(d.saveManagedFeeds(plan), /Invalid feed order/)
  }
  for (const [mutate, error] of [
    [plan => plan.removed.push(3), /Invalid feed removal/],
    [plan => plan.edits.push(rows[2]), /Invalid feed edit/],
    [plan => plan.edits.push(plan.edits[0]), /Invalid feed edit/],
    [plan => { plan.edits[1].url = ' 3 ' }, /Duplicate feed/],
    [plan => plan.articles.delete(-1), /Missing feed download/],
    [plan => plan.articles.delete(1), /Missing feed download/]
  ]) {
    const plan = mixed(rows)
    mutate(plan)
    await assert.rejects(d.saveManagedFeeds(plan), error)
  }
  assert.deepEqual(snapshot(db), before)
  assert.deepEqual(signals, [])
})

test('stale edits and unsubscriptions roll back even when peer settings share the same clock', async t => {
  const { db, d, signals } = database(t)
  const rows = await d.queryAllFeeds(true)
  for (const id of [2, 3]) {
    db.prepare('UPDATE rss_feeds SET title=? WHERE id=?').run('Remote', id)
    const before = snapshot(db)
    await assert.rejects(d.saveManagedFeeds(mixed(rows)), /Feed changed/)
    await assert.rejects(d.deleteFeed(id, rows[id - 1]), /Feed changed/)
    assert.deepEqual(snapshot(db), before)
    db.prepare('UPDATE rss_feeds SET title=? WHERE id=?').run(rows[id - 1].title, id)
  }
  assert.deepEqual(signals, [])
})

test('mixed changes roll back on a late order failure and on cancellation before commit', async t => {
  const { db, d, signals } = database(t)
  const plan = mixed(await d.queryAllFeeds(true))
  const before = snapshot(db)
  db.exec(`CREATE TRIGGER block_order BEFORE INSERT ON citeora_app_metadata
    WHEN NEW.metadataKey='${orderKey}' BEGIN SELECT RAISE(ABORT,'order unavailable'); END`)
  await assert.rejects(d.saveManagedFeeds(plan), /order unavailable/)
  assert.deepEqual(snapshot(db), before)
  db.exec('DROP TRIGGER block_order')
  let reading
  await assert.rejects(d.saveManagedFeeds(plan, () => {
    if (!db.prepare('SELECT 1 FROM citeora_app_metadata WHERE metadataKey=?').get(orderKey)) return false
    reading = d.queryAllFeeds(true)
    return true
  }), /cancelled/)
  assert.deepEqual(ids(await reading), [1, 2, 3])
  assert.deepEqual(snapshot(db), before)
  assert.deepEqual(signals, [])
})

test('one commit publishes renamed, replaced, added and retired feeds while rejecting late network results', async t => {
  const { db, d, RssParser, signals } = database(t)
  const rows = await d.queryAllFeeds(true)
  const parser = new RssParser()
  let respond
  parser.fetchFeed = () => new Promise(resolve => { respond = resolve })
  const pending = parser.syncFeedOnce(rows[0])
  await d.updateFeedRefreshState({ ...rows[1], etag: 'latest', lastSyncTime: 77 }, rows[1].url)
  const id = await d.saveManagedFeeds(mixed(rows))
  assert.equal(id, 4)
  respond({ articles: [item('late')], etag: 'stale', lastModified: 'stale' })
  assert.equal(await pending, 0)
  assert.deepEqual(signals, [1])
  const ordered = await d.queryAllFeeds(true)
  assert.deepEqual(ids(ordered), [2, id, 1])
  const [kept, added, replaced] = ordered
  assert.deepEqual([kept.title, kept.refreshIntervalMinutes, kept.unreadRetentionDays, kept.etag, kept.lastSyncTime],
    ['Renamed', 90, 80, 'latest', 77])
  assert.deepEqual([added.url, replaced.url, replaced.etag, replaced.lastModified, replaced.lastSyncTime, replaced.notModifiedStreak],
    ['https://example.test/new', 'https://example.test/replacement', 'replacement', 'v2', 100, 0])
  assert.ok(ordered.every(row => row.settingsAt > 0))
  assert.deepEqual(db.prepare('SELECT feedId,guid,isRead FROM rss_articles ORDER BY feedId').all()
    .map(row => [row.feedId, row.guid, row.isRead]), [[1, 'replacement', 0], [2, 'kept', 1], [id, 'new', 0]])
  assert.deepEqual(await d.queryAllUnreadCounts(), { feed_1: 1, feed_4: 1 })
  assert.deepEqual(db.prepare('SELECT feedId FROM rss_pending_reads').all().map(row => row.feedId), [2])
  assert.deepEqual(db.prepare('SELECT feedId FROM read_state_snapshots').all().map(row => row.feedId), [2])
  const revisions = await d.queryRetiredFeeds()
  assert.deepEqual(revisions.filter(row => !row.active).map(row => row.url).sort(), ['3', 'feed'])
  assert.deepEqual(revisions.filter(row => row.active).map(row => row.url).sort(), [added.url, replaced.url])
})

test('changing an address away and back cannot reattach an earlier response to the same feed ID and URL', async t => {
  const { db, d, RssParser, signals } = database(t)
  const url = 'https://example.test/original'
  db.prepare('UPDATE rss_feeds SET url=? WHERE id=1').run(url)
  const [old] = await d.queryAllFeeds()
  const parser = new RssParser()
  let respond
  parser.fetchFeed = () => new Promise(resolve => { respond = resolve })
  const pending = parser.syncFeedOnce(old)
  for (const address of ['https://example.test/intermediate', url]) {
    const rows = await d.queryAllFeeds(true)
    const plan = new FeedManagementPlan(rows, rows.map(row => draft(row, row.id === 1 ? { url: address } : {})), [])
    plan.articles.set(1, [])
    await d.saveManagedFeeds(plan)
  }
  respond({ articles: [item('obsolete')], etag: 'obsolete', lastModified: 'yesterday' })
  assert.equal(await pending, 0)
  const [current] = await d.queryAllFeeds()
  assert.ok(current.subscriptionResetAt > old.subscriptionResetAt)
  assert.deepEqual([current.url, current.lastSyncTime, current.etag], [url, 0, ''])
  assert.equal(db.prepare('SELECT COUNT(*) AS n FROM rss_articles WHERE feedId=1').get().n, 0)
  assert.deepEqual(signals, [1, 2])
})

test('single-feed API keeps initial article writes atomic, rejects duplicates and guards deletion', async t => {
  const { db, d, signals } = database(t)
  const feed = RssFeed.of('https://example.test/added', 'Added', '', '')
  const before = snapshot(db)
  const inserted = db.prepare("SELECT 1 FROM rss_articles WHERE guid='initial'")
  await assert.rejects(d.insertFeed(feed, [item('initial')], () => !!inserted.get()), /cancelled/)
  assert.deepEqual(snapshot(db), before)
  assert.deepEqual(signals, [])
  const id = await d.insertFeed(feed, [item('initial')])
  assert.equal(await d.insertFeed(feed), -1)
  const saved = (await d.queryAllFeeds(true)).at(-1)
  assert.equal(saved.id, id)
  assert.equal(await d.updateFeed({ ...saved, url: 'feed' }, saved), false)
  assert.equal(await d.updateFeed({ ...saved, title: 'Edited' }, saved), true)
  await assert.rejects(d.deleteFeed(id, saved), /Feed changed/)
  assert.ok(inserted.get())
  await d.deleteFeed(id, (await d.queryAllFeeds(true)).at(-1))
  assert.equal(inserted.get(), undefined)
  assert.deepEqual(ids(await d.queryAllFeeds(true)), [1, 2, 3])
  assert.equal(signals.length, 3)
})

test('a valid replacement for a blank legacy URL revives a formerly unsubscribed source on a second library', async t => {
  const { db, d } = database(t)
  const url = 'https://example.test/restored'
  db.exec("UPDATE rss_feeds SET url='' WHERE id=1")
  db.prepare("INSERT INTO feed_revisions(url,changedAt,active,resetAt) VALUES(?,100,0,100)").run(url)
  const rows = await d.queryAllFeeds(true)
  const plan = new FeedManagementPlan(rows, rows.map(row => draft(row, row.id === 1 ? { url } : {})), [])
  plan.articles.set(1, [item('replacement')])
  await d.saveManagedFeeds(plan)
  const history = await d.queryRetiredFeeds()
  const revision = history.find(entry => entry.url === url)
  assert.ok(revision.active && revision.changedAt > revision.resetAt)
  assert.equal(history.some(entry => entry.url === ''), false)
  const target = rssSyncPage(t)
  target.db.exec('DELETE FROM rss_feeds')
  await target.DBHelper.commitArchiveSubscriptions(await d.queryAllFeeds(), [], [], new Map(), history)
  assert.ok((await target.DBHelper.queryAllFeeds()).some(feed => feed.url === url))
})

test('an overlapping archive cannot observe uncommitted settings or pair feeds with mismatched revision history', async t => {
  const { db, d } = database(t)
  const src = source('services/LibraryTransferService')
  const start = src.indexOf('      let feedHistory: ArchiveFeedRevision[]')
  const end = src.indexOf('      // Manual restores need', start)
  assert.ok(start > 0 && end > start)
  const snapshotFeeds = load('async function read() {\n' + src.slice(start, end) +
    'return {feeds,feedHistory}\n}', { DBHelper: d }, 'read')
  const prior = await snapshotFeeds()
  const plan = mixed(prior.feeds)
  let reading
  await assert.rejects(d.saveManagedFeeds(plan, () => {
    if (!db.prepare('SELECT 1 FROM citeora_app_metadata WHERE metadataKey=?').get(orderKey)) return false
    reading = snapshotFeeds()
    return true
  }), /cancelled/)
  assert.deepEqual(await reading, prior)
  const query = d.queryRetiredFeeds
  let saving
  d.queryRetiredFeeds = async () => {
    const history = await query()
    saving = d.saveManagedFeeds(plan)
    return history
  }
  assert.deepEqual(await snapshotFeeds(), prior)
  await saving
  d.queryRetiredFeeds = query
  const after = await snapshotFeeds()
  assert.deepEqual(ids(after.feeds), [1, 2, 4])
  assert.ok(after.feedHistory.find(rev => rev.url === '3' && !rev.active))
})
