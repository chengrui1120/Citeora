'use strict'
// Run the actual HarmonyOS subscription writer, refresh handlers and UI list
// against SQLite. No live credentials, device clock changes or public feeds.
const { test } = require('node:test')
const assert = require('node:assert/strict')
const { readFileSync } = require('node:fs')
const { join } = require('node:path')
const suite = readFileSync(join(__dirname, 'feed-management.cjs'), 'utf8').replaceAll('\r', '')
const { load, code, cut, rssSyncPage, sampleParser, RssArticle, model } =
  Function('require', '__dirname', suite.slice(0, suite.indexOf('\nconst Field ')) +
    suite.slice(suite.indexOf('\nfunction sampleParser('), suite.indexOf("\ntest('subscription validation")) +
    '\nreturn { load, code, cut, rssSyncPage, sampleParser, RssArticle, model }')(require, __dirname)
const pageCode = code('pages/Index')
const table = code('components/ArticleTable')
const day = 86400000
const now = Date.UTC(2026, 11, 31, 12)
const hilog = { info() {}, error() {}, warn() {} }
const tick = () => new Promise(resolve => setImmediate(resolve))
const names = db => db.prepare('SELECT guid FROM rss_articles ORDER BY id').all().map(a => a.guid)
const paper = (guid, props = {}) => Object.assign(new RssArticle(), {
  feedId: 1, guid, title: 'Paper ' + guid, link: 'https://example.test/' + guid, contentFingerprint: 'fp-' + guid
}, props)
function setup(t) {
  t.mock.method(Date, 'now', () => now)
  const f = rssSyncPage(t)
  const { db, DBHelper: d, RssParser, page } = f
  // rssSyncPage replaces the list query with an unordered stub. Exercise
  // the real indexed query here, including the newest-first ordering.
  d.queryArticlesByFeedIdPage = load('class Queries {' + cut(code('model/DBHelper'),
    '  static async queryArticlesByFeedIdPage(', '  static async queryAllFeedsArticlesPage(') + '}',
    { DBHelper: d, RssArticle }, 'Queries.queryArticlesByFeedIdPage')
  db.exec('DELETE FROM rss_feeds WHERE id<>1; UPDATE rss_feeds SET refreshIntervalMinutes=0')
  const write = db.prepare('INSERT INTO rss_articles(feedId,guid,title,dateAdded,isRead,readModifiedAt) VALUES (?,?,?,?,?,?)')
  const add = (guid, added, read, feedId = 1) => write.run(feedId, guid, guid, added, read == null ? 0 : 1, read ?? 0)
  async function setRetention(read, unread = 30) {
    const feeds = await d.queryAllFeeds(true)
    const rows = feeds.map(feed => new model.FeedDraft(feed))
    Object.assign(rows[0], { readRetentionDays: read, unreadRetentionDays: unread })
    return d.saveManagedFeeds(new model.FeedManagementPlan(feeds, rows, []))
  }
  const auto = load('class View { ' + cut(pageCode, '  private async autoRefresh(', '  private get isLibraryView(') + '}',
    { DBHelper: d, RssParser, hilog, DOMAIN: 0, TAG: '' }, 'View')
  for (const name of Object.getOwnPropertyNames(auto.prototype)) {
    if (name !== 'constructor') page[name] = auto.prototype[name]
  }
  Object.assign(page, { pageDisposed: false, rssFailCount: new Map(), rssRetryNotBefore: new Map(),
    rssReadVersion: 0, rssAnchor: 0, rssFilter: 0, selectedArticleId: 0, loadErrorMessage: '' })
  return { ...f, d, add, setRetention }
}

test('saving a one-day policy applies to existing reads immediately and uses the read time, not delivery time', async t => {
  const { db, d, add, setRetention } = setup(t)
  add('old', now - 7 * day, now - 2 * day)
  add('newly-read', now - 8 * day, now - day + 1)
  add('synced-read', now, now - 2 * day)
  add('day-exact', now - day, now - day)
  add('legacy-no-added', 0, now - day)
  add('legacy-no-read', now - 2 * day, 0)
  add('unread', now - 8 * day, null)
  add('saved', now - 6 * day, now - 4 * day)
  await d.favoriteRss(await d.queryArticleById(8), true)
  db.exec("INSERT INTO rss_feeds(id,url,title) VALUES(2,'other','Other')")
  add('other-source', now - 5 * day, now - 4 * day, 2)
  db.exec("INSERT INTO local_articles(title) VALUES('Unrelated library paper')")
  await setRetention(1)
  assert.deepEqual(names(db), ['newly-read', 'unread', 'saved', 'other-source'])
  assert.equal((await d.queryAllFeeds())[0].readRetentionDays, 1)
  assert.deepEqual(await d.queryAllUnreadCounts(), { feed_1: 1 })
  assert.equal(db.prepare('SELECT COUNT(*) n FROM local_articles').get().n, 1)
  assert.equal(db.prepare("SELECT readModifiedAt FROM rss_pending_reads WHERE articleKey='old'").get().readModifiedAt, now - 2 * day)
  assert.equal(await d.insertArticleIfAbsent(paper('old'), 'feed'), false)
  assert.equal(await d.insertArticleIfAbsent(paper('synced-read'), 'feed'), false)
})

test('changing retention and expiring rows commit or roll back as one edit, including seen evidence', async t => {
  const { db, d, add, setRetention } = setup(t)
  add('old', now - 2 * day, now - day)
  db.exec("CREATE TRIGGER deny_expiry BEFORE DELETE ON rss_articles BEGIN SELECT RAISE(ABORT,'busy'); END")
  await assert.rejects(setRetention(1))
  assert.equal((await d.queryAllFeeds())[0].readRetentionDays, 3)
  assert.deepEqual(names(db), ['old'])
  for (const table of ['rss_seen_articles','rss_pending_reads','rss_rdf_keys'])
    assert.equal(db.prepare('SELECT count(*) n FROM ' + table).get().n, 0)
  db.exec('DROP TRIGGER deny_expiry')
  await setRetention(1)
  assert.deepEqual(names(db), [])
})

test('a delayed worker cannot apply an old policy or use broken retention settings to delete unread items', async t => {
  const { db, d, add } = setup(t)
  add('unread', now - 2 * day, null)
  add('read', now - 8 * day, now - 2 * day)
  db.exec('UPDATE rss_feeds SET unreadRetentionDays=0, readRetentionDays=30')
  await d.cleanupExpiredArticles(1, 30, 1, 'read')
  await d.cleanupAllExpiredArticles('read')
  assert.deepEqual(names(db), ['unread', 'read'])
  db.exec('UPDATE rss_feeds SET readRetentionDays=1')
  await d.cleanupAllExpiredArticles('read')
  assert.deepEqual(names(db), ['unread'])
})

test('newly read old items last a full 24 hours, repeated mark-all does not extend them or mark future arrivals', async t => {
  const { db, d, add, setRetention } = setup(t)
  add('earlier', now - 8 * day, now - day + 3000)
  add('unread', now - 9 * day, null)
  await setRetention(1)
  await d.markAllReadByFeedId(1)
  await d.cleanupAllExpiredArticles('read')
  assert.deepEqual(names(db), ['earlier', 'unread'])
  add('next', now, null)
  Date.now.mock.mockImplementation(() => now + 3000)
  await d.cleanupAllExpiredArticles('read')
  assert.deepEqual(names(db), ['unread', 'next'])
  Date.now.mock.mockImplementation(() => now + day)
  await d.cleanupAllExpiredArticles('read')
  assert.deepEqual(names(db), ['next'])
  assert.deepEqual(await d.queryAllUnreadCounts(), { feed_1: 1 })
})

test('offline, disabled and not-yet-due subscriptions expire locally even when no server returns a body', async t => {
  const { db, page, add, RssParser } = setup(t)
  db.exec("INSERT INTO rss_feeds(id,url,title) VALUES (2,'disabled','Off'),(3,'recent','Recent'); " +
    "UPDATE rss_feeds SET refreshIntervalMinutes=CASE WHEN id=2 THEN 0 ELSE 60 END,readRetentionDays=1; " +
    'UPDATE rss_feeds SET lastSyncTime=' + now + ' WHERE id=3')
  for (const id of [1, 2, 3]) {
    add('old-' + id, now - 7 * day, now - 2 * day, id)
    add('unread-' + id, now - 4 * day, null, id)
  }
  const calls = []
  RssParser.prototype.fetchFeed = async url => { calls.push(url); throw Error('offline') }
  Object.assign(page, { activeTabType: 'subscription', selectedFeedId: 0 })
  await page.autoRefresh()
  assert.deepEqual(calls, ['feed'])
  assert.deepEqual(names(db), ['unread-1', 'unread-2', 'unread-3'])
  assert.ok(page.feedDataVersion > 1)
  assert.equal(page.rssFailCount.get(1), 1)
  await page.autoRefresh()
  assert.deepEqual(calls, ['feed'])
})

test('failed cleanup cannot hide committed downloads or trigger HTTP backoff; slower feeds do not hold the first result', async t => {
  const { db, page, RssParser, add } = setup(t)
  db.exec("UPDATE rss_feeds SET refreshIntervalMinutes=5; INSERT INTO rss_feeds(id,url,title) VALUES (2,'slow','Slow')")
  add('expired', now - 8 * day, now - 5 * day)
  db.exec("CREATE TRIGGER busy BEFORE DELETE ON rss_articles BEGIN SELECT RAISE(ABORT,'locked'); END")
  const gate = Promise.withResolvers()
  RssParser.prototype.fetchFeed = async url => {
    if (url === 'slow') await gate.promise
    return { articles: [paper('fresh-' + url)], etag: url, lastModified: '' }
  }
  const pass = page.autoRefresh()
  await tick()
  const first = page.feedDataVersion
  gate.resolve()
  await pass
  assert.ok(first > 1)
  assert.ok(page.feedDataVersion > first)
  assert.equal(page.rssFailCount.size, 0)
  assert.deepEqual(names(db), ['expired', 'fresh-feed', 'fresh-slow'])
})

test('a repeated response appends only new items, preserving unread, read and expired identities', async t => {
  const { db, d, add, page, RssParser } = setup(t)
  add('keep', now - 5 * day, null)
  add('already', now - 6 * day, now - 5000)
  add('expired', now - 6 * day, now - 2 * day)
  db.exec('UPDATE rss_feeds SET readRetentionDays=1, refreshIntervalMinutes=5')
  RssParser.prototype.fetchFeed = async () => ({
    articles: [paper('new'), paper('already'), paper('expired')], etag: 'new', lastModified: ''
  })
  await page.autoRefresh()
  await page.refreshCurrentFeed()
  assert.deepEqual(db.prepare('SELECT guid,isRead FROM rss_articles ORDER BY id').all().map(a => [a.guid, a.isRead]),
    [['keep',0], ['already',1], ['new',0]])
  assert.deepEqual(await d.queryAllUnreadCounts(), { feed_1: 2 })
  assert.equal(page.articles.length, 3)
})

test('normal RSS papers with different DOIs and GUIDs survive matching title, author and date, even on repeated pulls', async t => {
  const { db, d, RssParser } = setup(t)
  await d.migrateRssUniqueness()
  const same = { title: 'Research letter', contentFingerprint: 'same' }
  const first = paper('one', { ...same, doi: '10.1080/one' })
  const next = paper('two', { ...same, doi: '10.1080/two' })
  await d.insertArticleIfAbsent(first, 'feed')
  RssParser.prototype.fetchFeed = async () => ({
    articles: [next, first], etag: '', lastModified: ''
  })
  const parser = new RssParser()
  const [feed] = await d.queryAllFeeds()
  assert.equal(await parser.syncFeed(feed), 1)
  assert.equal(await parser.syncFeed(feed), 0)
  assert.deepEqual(names(db), ['one', 'two'])
  assert.deepEqual(await d.queryAllUnreadCounts(), { feed_1: 2 })
})

test('a full fetch without validators forgets the previous ones and 304 keeps the last good values', async t => {
  const { db, d, RssParser } = setup(t)
  db.exec("UPDATE rss_feeds SET etag='old',lastModified='before'")
  const [feed] = await d.queryAllFeeds()
  const parser = new RssParser()
  parser.fetchFeed = async () => ({ notModified: true })
  await parser.syncFeed(feed)
  assert.equal((await d.queryAllFeeds())[0].etag, 'old')
  parser.fetchFeed = async () => ({ articles: [paper('ok')], etag: '', lastModified: '' })
  await parser.syncFeed(feed, true)
  const [latest] = await d.queryAllFeeds()
  assert.deepEqual([latest.etag, latest.lastModified], ['', ''])
  assert.deepEqual(names(db), ['ok'])
})

test('ordinary RSS refresh rejects HTML login pages but still accepts valid empty RSS and Atom feeds', async () => {
  const { Parser, reply } = sampleParser()
  const p = new Parser()
  reply('<html><head><title>Login</title></head><body>Sign in</body></html>')
  await assert.rejects(p.fetchFeed('feed'))
  for (const doc of ['<rss><channel><title>Empty</title></channel></rss>', '<feed><title>Empty</title></feed>']) {
    reply(doc)
    assert.equal((await p.fetchFeed('feed')).articles.length, 0)
  }
})

test('feed requests bypass opaque HTTP caches, preserve conditional headers and respect no network retries', async () => {
  let requests = [], reject = false
  const http = { RequestMethod: { GET: 0 }, HttpDataType: { STRING: 1 }, createHttp: () => ({
    async request(url, opts) {
      requests.push(opts)
      if (reject) throw Error('offline')
      return { responseCode: 304, result: '', header: {} }
    }, destroy() {}
  }) }
  const { HttpClient, HttpError } = load(code('services/HttpClient'), { http, hilog }, '({ HttpClient, HttpError })')
  const Parser = load(code('services/RssParser'), { HttpClient, HttpError, RssArticle, hilog }, 'RssParser')
  const p = new Parser()
  assert.equal((await p.fetchFeed('feed', 'etag', 'changed')).notModified, true)
  assert.equal(requests[0].usingCache, false)
  assert.equal(requests[0].header['If-None-Match'], 'etag')
  assert.equal(requests[0].header['If-Modified-Since'], 'changed')
  reject = true
  await assert.rejects(p.fetchFeed('feed'))
  assert.equal(requests.length, 2)
  assert.equal(requests[1].header['Cache-Control'], 'no-cache')
  assert.ok(!('If-None-Match' in requests[1].header))
})

test('recovered cached articles clear stale errors in both views and a failed request leaves the list readable', async t => {
  const { page, add, d, RssParser } = setup(t)
  add('unread', now - 4000, null)
  page.loadErrorMessage = 'offline'
  await page.loadArticles(1)
  assert.equal(page.loadErrorMessage, '')
  RssParser.prototype.fetchFeed = async () => { throw Error('down') }
  await page.refreshCurrentFeed()
  assert.equal(page.loadErrorMessage, '')
  assert.equal(page.articles.length, 1)
  Object.assign(page, { selectedFeedId: 0, activeTabType: 'subscription', loadErrorMessage: 'offline' })
  await page.loadAggregateArticles()
  assert.equal(page.loadErrorMessage, '')
  assert.equal(page.articles.length, 1)
  assert.deepEqual(await d.queryAllUnreadCounts(), { feed_1: 1 })
})

test('incoming articles stay visible at the top, deeper reading follows its old item, and stale scroll jobs are cancelled', () => {
  const pending = [], scrolls = []
  const View = load('class View { ' + cut(table, '  private onArticlesChanged(', '  aboutToDisappear(') + '}',
    { setTimeout: f => pending.push(f), ScrollAlign: { START: 0 } }, 'View')
  let cached = [paper('a', { id: 1 }), paper('b', { id: 2 })]
  const v = Object.assign(new View(), { firstVisible: 0, scrollTicket: 0, restoring: false, onPosition() {},
    listScroller: { scrollToIndex: i => scrolls.push(i) },
    articleSource: { totalCount: () => cached.length, getData: i => cached[i], reloadData: data => { cached = data } }
  })
  const prepend = id => { v.articles = [paper(String(id), { id }), ...cached]; v.onArticlesChanged() }
  const drain = () => { while (pending.length) pending.shift()() }
  prepend(3)
  drain()
  assert.equal(scrolls.at(-1) ?? 0, 0)
  v.firstVisible = 1
  prepend(4)
  drain()
  assert.equal(scrolls.at(-1), 2)
  v.firstVisible = 2
  prepend(5)
  v.firstVisible = 0
  prepend(6)
  drain()
  assert.notEqual(scrolls.at(-1), 3)
  assert.equal(v.restoring, false)
})

test('pausing or closing a feed during its second lookup cannot start a request after leaving', async t => {
  const { page, d, RssParser } = setup(t)
  const query = d.queryAllFeeds.bind(d)
  const calls = []
  RssParser.prototype.fetchFeed = async url => { calls.push(url); return { articles: [], etag: '', lastModified: '' } }
  for (const flag of ['rssInBackground', 'pageDisposed']) {
    let lookups = 0
    d.queryAllFeeds = async () => {
      const feeds = await query()
      if (++lookups === 2) page[flag] = true
      return feeds
    }
    await page.loadFeedData(1)
    assert.ok(lookups >= 2)
    assert.equal(page.isRefreshing, false)
    assert.equal(page.isLoadingArticles, false)
    assert.equal(page.refreshingFeedId, 0)
    page[flag] = false
  }
  assert.deepEqual(calls, [])
})

test('pausing a refresh-all keeps its first response and starts no further downloads', async t => {
  const { db, page, RssParser } = setup(t)
  db.exec("INSERT INTO rss_feeds(id,url,title) VALUES(2,'later','Later')")
  const calls = []
  RssParser.prototype.fetchFeed = async url => {
    calls.push(url)
    page.rssInBackground = true
    return { articles: [paper('incoming-' + url)], etag: '', lastModified: '' }
  }
  await page.refreshCurrentFeed(true)
  assert.equal(page.isRefreshing, false)
  assert.deepEqual(calls, ['feed'])
  assert.deepEqual(names(db), ['incoming-feed'])
})

test('a queued full retry behind a conditional fetch stays paused if the view leaves the foreground', async t => {
  const { d, page, RssParser } = setup(t)
  const gate = Promise.withResolvers(), calls = []
  RssParser.prototype.fetchFeed = async url => {
    calls.push(url)
    await gate.promise
    return { notModified: true }
  }
  const [feed] = await d.queryAllFeeds()
  const first = new RssParser().syncFeed(feed)
  const waiting = page.refreshCurrentFeed()
  await tick()
  assert.equal(page.isRefreshing, true)
  page.rssInBackground = true
  gate.resolve()
  await Promise.all([first, waiting])
  assert.deepEqual(calls, ['feed'])
  assert.equal(page.isRefreshing, false)
  page.rssInBackground = false
  await page.refreshCurrentFeed()
  assert.deepEqual(calls, ['feed', 'feed'])
})

test('local expiration runs across the entire feed list while all network workers are stalled', async t => {
  const { page, db, RssParser, add } = setup(t)
  db.exec("INSERT INTO rss_feeds(id,url,title) VALUES (2,'second','2'),(3,'third','3'),(4,'fourth','4'); " +
    'UPDATE rss_feeds SET refreshIntervalMinutes=5,readRetentionDays=1')
  assert.deepEqual(db.prepare('SELECT id FROM rss_feeds ORDER BY id').all().map(f => f.id), [1,2,3,4])
  for (const i of [1,2,3,4]) {
    add('old-' + i, now - 2 * day, now - day, i)
    add('keep-' + i, now - 2 * day, null, i)
  }
  const gate = Promise.withResolvers()
  RssParser.prototype.fetchFeed = async () => { await gate.promise; return { notModified: true } }
  const work = page.autoRefresh()
  await tick()
  const visible = names(db)
  gate.resolve()
  await work
  assert.deepEqual(visible, ['keep-1','keep-2','keep-3','keep-4'])
  assert.ok(page.feedDataVersion > 1)
})

test('a conditional overview refresh drops an already expired remote read delivered in the new response', async t => {
  const { db, d, RssParser, add } = setup(t)
  db.exec('UPDATE rss_feeds SET readRetentionDays=1')
  db.prepare("INSERT INTO rss_pending_reads(feedId,articleKey,isRead,readModifiedAt) VALUES(1,'late',1,?)").run(now - 2*day)
  add('untouched', now - 6 * day, null)
  const parser = new RssParser()
  parser.fetchFeed = async () => ({articles:[paper('fresh'),paper('late')],etag:'v2',lastModified:''})
  await parser.syncAllFeeds(new Map(),false)
  assert.deepEqual(names(db), ['untouched','fresh'])
  assert.deepEqual(await d.queryAllUnreadCounts(), { feed_1: 2 })
})

test('same-title articles keep separate read state across opposite delivery order and later GUID changes', async t => {
  const { db, d, RssParser } = setup(t)
  const same = { title: 'Research letter', contentFingerprint: RssParser.generateFingerprint('Research letter', '', '') }
  const first = paper('one', { ...same, doi: '10.1080/one' })
  const next = paper('two', { ...same, doi: '10.1080/two' })
  for (const item of [first, next]) await d.insertArticleIfAbsent(item, 'feed')
  await d.updateArticleReadStatus(2, true)
  const state = {feedUrl:'feed', addedKeys:[], removedKeys:[]}
  await d.exportReadState(1, state, 0)
  for (const rows of [[first, next], [next, first], [next]]) {
    const target = rssSyncPage(t)
    for (const item of rows) await target.DBHelper.insertArticleIfAbsent(item, 'feed')
    await target.DBHelper.commitArchiveSubscriptions([], [], [state], new Map(), [])
    assert.deepEqual(target.db.prepare('select guid from rss_articles where isRead=1').all().map(x=>x.guid), ['two'])
  }
  db.prepare('UPDATE rss_articles SET isRead=(id=1), readModifiedAt=?').run(now - 4 * day)
  await d.cleanupExpiredArticles(1, 30, 3, 'read')
  assert.deepEqual(names(db), ['two'])
  for (const item of [next, first]) {
    assert.equal(await d.insertArticleIfAbsent({ ...item, guid: item.guid + '-new' }, 'feed'), false)
  }
  assert.deepEqual(names(db), ['two'])
  assert.deepEqual(await d.queryAllUnreadCounts(), { feed_1: 1 })
})

test('future remote clocks cannot immediately expire a newly read item or extend it indefinitely', async t => {
  const { db, d, add } = setup(t)
  db.exec('UPDATE rss_feeds SET readRetentionDays=1')
  add('old', now - 6 * day, null)
  db.prepare('UPDATE rss_articles SET readModifiedAt=?').run(now + 2 * day)
  await d.updateArticleReadStatus(1, true)
  await d.cleanupExpiredArticles(1, 30, 1, 'read')
  assert.deepEqual(names(db), ['old'])
  const stamp = db.prepare('SELECT readModifiedAt FROM rss_articles').get().readModifiedAt
  assert.ok(stamp > now + 2 * day)
  Date.now.mock.mockImplementation(() => now + day + 1)
  await d.cleanupAllExpiredArticles('read')
  assert.deepEqual(names(db), [])
  assert.equal(db.prepare("SELECT readModifiedAt FROM rss_pending_reads WHERE articleKey='old'").get().readModifiedAt, stamp)
})

test('foreground maintenance publishes successful expiries even when storage and one source fail', async t => {
  const { db, d, add } = setup(t)
  db.exec("INSERT INTO rss_feeds(id,url,title) VALUES(2,'bad','Bad'),(3,'third','Third'); " +
    "CREATE TRIGGER busy BEFORE DELETE ON rss_articles WHEN OLD.feedId=2 BEGIN SELECT RAISE(ABORT,'locked'); END")
  for (const id of [1, 2, 3]) add('old-' + id, now - 5 * day, now - 4 * day, id)
  const storage = new Map([['feedDataVersion',1]])
  const ability = load('class A {' + cut(code('entryability/EntryAbility'), '  private async cleanupExpiredTrash(',
    '  private startTrashCleanupSchedule(') + '}', { DBHelper:d, hilog, DOMAIN:0,
    AppStorage:{get:k=>storage.get(k),setOrCreate:(k,v)=>storage.set(k,v)},
    TrashService:{cleanupExpired:async()=>({deleted:0})},StorageService:{cleanupOrphanedPrivateStorage:async()=>{throw Error('disk')}} },
    'new A()')
  Object.assign(ability, { dbHelperReady:true, workspaceVisible:true, inForeground:true })
  await ability.cleanupExpiredTrash()
  assert.deepEqual(names(db), ['old-2'])
  assert.equal(storage.get('feedDataVersion'), 2)
  assert.equal(ability.maintenanceRunning, false)
  db.exec('DROP TRIGGER busy')
  await ability.cleanupExpiredTrash()
  assert.deepEqual(names(db), [])
  assert.equal(storage.get('feedDataVersion'), 3)
})

test('switching from an empty, slow source to a cached one checks the new selection too', async t => {
  const { db, page, RssParser, add } = setup(t)
  db.exec("INSERT INTO rss_feeds(id,url,title) VALUES(2,'next','Next')")
  add('old', now - 5 * day, null, 2)
  page.rssRefreshStarted = true
  const calls = [], gate = Promise.withResolvers()
  RssParser.prototype.fetchFeed = async url => {
    calls.push(url)
    if (url === 'feed') await gate.promise
    return {articles:[paper('fresh-' + url)],etag:'',lastModified:''}
  }
  const loading = page.loadFeedData(1)
  await tick()
  page.selectedFeedId = 2
  await page.loadFeedData(2)
  await tick()
  const before = calls.slice()
  gate.resolve()
  await loading
  assert.deepEqual(before, ['feed', 'next'])
  assert.equal(page.selectedFeedId, 2)
  assert.ok(names(db).includes('old'))
  assert.ok(names(db).includes('fresh-next'))
})

test('suspending a view during its initial query does not start an empty-feed request in the background', async t => {
  const { page, d, RssParser } = setup(t)
  const calls = []
  d.queryArticlesByFeedIdPage = async () => { page.rssInBackground = true; return [] }
  RssParser.prototype.fetchFeed = async url => { calls.push(url); return { articles:[], etag:'',lastModified:'' } }
  await page.loadFeedData(1)
  assert.deepEqual(calls, [])
})

test('a transient cache read failure keeps the last usable page, for a single source and the overview', async t => {
  const { d, page, add } = setup(t)
  add('unread', now - day, null)
  await page.loadArticles(1)
  const busy = async () => { throw Error('busy') }
  d.queryArticlesByFeedIdPage = busy
  await page.loadArticles(1)
  assert.deepEqual(page.articles.map(a=>a.guid), ['unread'])
  page.selectedFeedId = 0
  page.activeTabType = 'subscription'
  await page.loadAggregateArticles()
  d.queryAllFeedsArticlesPage = busy
  await page.loadAggregateArticles()
  assert.deepEqual(page.articles.map(a=>a.guid), ['unread'])
})

test('undated imported reads get one local grace period without inventing a synchronized edit', async t => {
  const { db, d, add } = setup(t)
  db.exec('UPDATE rss_feeds SET readRetentionDays=1')
  add('undated', 0, 0)
  add('undated-unread', 0, null)
  await d.cleanupAllExpiredArticles('read')
  assert.deepEqual(names(db), ['undated', 'undated-unread'])
  assert.equal(db.prepare("SELECT readModifiedAt FROM rss_articles WHERE guid='undated'").get().readModifiedAt, 0)
  Date.now.mock.mockImplementation(() => now + day - 1)
  await d.cleanupAllExpiredArticles('read')
  assert.deepEqual(names(db), ['undated', 'undated-unread'])
  Date.now.mock.mockImplementation(() => now + day)
  await d.cleanupAllExpiredArticles('read')
  assert.deepEqual(names(db), ['undated-unread'])
  assert.equal(db.prepare('SELECT COUNT(*) n FROM rss_pending_reads').get().n, 0)
  assert.equal(await d.insertArticleIfAbsent(paper('undated'), 'feed'), false)
  await d.deleteFeed(1)
  assert.equal(db.prepare("SELECT COUNT(*) n FROM citeora_app_metadata WHERE metadataKey LIKE 'rssUndated:%'").get().n, 0)
})

test('two fast feeds publish both results before a stalled third feed completes', async t => {
  const { page, db, RssParser } = setup(t)
  db.exec("UPDATE rss_feeds SET refreshIntervalMinutes=5; INSERT INTO rss_feeds(url,title) VALUES ('fast','Fast'),('slow','Slow')")
  const gate = Promise.withResolvers()
  RssParser.prototype.fetchFeed = async url => {
    if (url === 'slow') await gate.promise
    return { articles: [paper('fresh-' + url)], etag: url, lastModified: '' }
  }
  const published = []
  let version = 1
  Object.defineProperty(page, 'feedDataVersion', { get: () => version, set(v) { version = v; published.push(names(db)) } })
  const active = page.autoRefresh()
  await tick()
  const before = published.length
  await new Promise(resolve => setTimeout(resolve, 360))
  const after = published.length
  gate.resolve()
  await active
  assert.ok(before >= 1)
  assert.ok(after >= 2)
  assert.ok(published[after - 1].includes('fresh-fast'))
  assert.ok(published.at(-1).includes('fresh-slow'))
})

test('selection of a previously cached feed checks freshness and a quick reopen reuses the successful fetch', async t => {
  const { page, d, db, RssParser, add } = setup(t)
  add('cached', now - day, null)
  db.exec("UPDATE rss_feeds SET refreshIntervalMinutes=60,lastSyncTime=" + (now - 11 * 60000) +
    "; INSERT INTO rss_feeds(id,url,title) VALUES (2,'other','Other')")
  page.rssRefreshStarted = true
  const calls = []
  const gate = Promise.withResolvers()
  RssParser.prototype.fetchFeed = async url => {
    calls.push(url)
    await gate.promise
    return { articles: [paper('fresh')], etag: 'next', lastModified: '' }
  }
  const real = page.autoRefresh.bind(page)
  let work
  page.autoRefresh = (...args) => work = real(...args)
  await page.loadFeedData(1)
  assert.deepEqual(page.articles.map(a => a.guid), ['cached'])
  gate.resolve()
  await work
  await page.loadFeedData(1)
  await work
  assert.deepEqual(calls, ['feed'])
  assert.deepEqual(await d.queryAllUnreadCounts(), { feed_1: 2 })
  assert.deepEqual(page.articles.map(a => a.guid), ['fresh', 'cached'])
})

test('a foreground resume rechecks cached subscriptions, while background and pre-startup callbacks make no requests', () => {
  const calls = []
  const view = load('class View { ' + cut(pageCode, '  private onStartupVisibilityChanged(', '  private scheduleVisibleWork(') + '}',
    {}, 'new View()')
  Object.assign(view, { rssInBackground: false, rssRefreshStarted: false, scheduleVisibleWork() {}, rssVisibilityChanged() {},
    autoRefresh: onOpen => calls.push(onOpen) })
  view.onStartupVisibilityChanged()
  view.rssRefreshStarted = true
  view.rssInBackground = true
  view.onStartupVisibilityChanged()
  assert.deepEqual(calls, [])
  view.rssInBackground = false
  view.onStartupVisibilityChanged()
  assert.deepEqual(calls, [true])
})

test('expiry removes a selected stale article and closes its detail without dropping other cached items', async t => {
  const { db, page, add, setRetention } = setup(t)
  add('read', now - 5 * day, now - 2 * day)
  add('unread', now - 4 * day, null)
  Object.assign(page, { selectedArticleId: 1, isRightOpen: true, articleReadTimerId: -1, selectedArticle: paper('read', { id: 1 }) })
  await setRetention(1)
  page.onFeedDataVersionChanged()
  await tick()
  assert.equal(page.selectedArticleId, 0)
  assert.equal(page.isRightOpen, false)
  assert.deepEqual(page.articles.map(a => a.guid), ['unread'])
  assert.deepEqual(names(db), ['unread'])
})
