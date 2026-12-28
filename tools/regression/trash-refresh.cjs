'use strict'
const { test } = require('node:test')
const assert = require('node:assert/strict')
const { readFileSync } = require('node:fs')
const { join } = require('node:path')
const { stripTypeScriptTypes } = require('node:module')

// The same SQLite / RDB adapter used by the library regression suite.
const libraryFixture = Function('require', '__dirname', readFileSync(join(__dirname, 'library.cjs'), 'utf8')
  .split("test('library finds item 201")[0] + '\nreturn fixture')(require, __dirname)
const read = name => readFileSync(join(__dirname, '../../entry/src/main/ets', name + '.ets'), 'utf8')
const index = read('pages/Index')
const table = read('components/LocalArticleTable')
function part(src, start, end) {
  const left = src.indexOf(start), right = src.indexOf(end, left + 1)
  assert(left >= 0 && right > left, start)
  return src.slice(left, right)
}
function load(body, type, deps) {
  return Function(...Object.keys(deps), stripTypeScriptTypes(body) + '\nreturn ' + type)(...Object.values(deps))
}
const tick = () => new Promise(setImmediate)
const ids = rows => rows.map(item => item.id)

function setup(t, view = 'col_recent', watch = false) {
  const f = libraryFixture(t)
  const { db, DBHelper: DB, row, StorageService: storage, TrashService } = f
  db.exec("INSERT INTO local_articles (id, title, dateAdded, deletedAt, hasPrimaryAttachment) VALUES " +
    "(324, 'Shared title', 3, 0, 1), (326, 'Shared title', 5, 0, 0), (325, 'Next', 4, 0, 1)")
  db.prepare('UPDATE local_articles SET dateAdded = dateAdded + ?').run(Date.now() - 100)
  DB.readLiteratureItemFromRow = rs => row(rs.getLong(rs.getColumnIndex('id')))
  const closed = [], messages = [], reads = [], notifications = []
  const methods = (start, end) => part(index, '  private ' + start, '  private ' + end)
  const Page = load('class Page {\n' +
    methods('get isLibraryView(', 'async onBibKeyVersionChanged(') +
    methods('clearLibrarySelection(', 'visibleLibrarySelection(') +
    methods('async loadLocalArticles(', 'loadMoreLocalArticles(') +
    methods('async deleteLocalArticle(', 'handleTrashArticleClick(') + '}', 'Page', {
      DBHelper: DB, TrashService, LocalArticle: class { id = 0 }, $r: key => key, AppStorage: {get: () => ({})},
      LOCAL_ARTICLE_PAGE_SIZE: 200, hilog: {error() {}}, DOMAIN: 0, TAG: '',
      TabManager: {closeTab: id => closed.push(id), getPdfTabs: () => [], updateTabLabel() {}}
    })
  const List = load(part(table, 'class LiteratureListDataSource', '@Component') + 'class List {\n' +
    part(table, '  private onArticlesChanged(', '  private visibleRowKey(') +
    part(table, '  private updateDisplayedArticles(', '  @Builder') +
    '  articleSource = new LiteratureListDataSource()\n}', 'List', { DBHelper: DB })
  const list = Object.assign(new List(), { firstVisible: 0, sortField: 'dateAdded', sortAscending: false,
    displayedArticles: [], searchQuery: '' })
  list.articleSource.registerDataChangeListener({onDataReloaded() {
    notifications.push(Array.from({ length: list.articleSource.totalCount() }, (_, i) => list.articleSource.getData(i).id))
  }})
  const page = Object.assign(new Page(), { activeTabType: view === 'col_6' ? 'collection' : 'library',
    activeTabId: view, tabRestored: true, localLoadToken: 0, localLoadingMore: false, localHasMore: false,
    localSearchQuery: '', selectedLocalArticleId: 326, selectedLocalArticle: row(326), isRightOpen: true,
    rightPaneMode: 'detail', globalPreviewId: 326, detailFloats: () => true, showToast: text => messages.push(text),
    getCurrentCollectionId: () => view === 'col_6' ? 6 : 0, refreshArticleSnapshot: id => reads.push(id) })
  let version = 0
  Object.defineProperties(page, {
    localArticles: {get: () => list.articles, set(rows) { list.articles = rows; list.onArticlesChanged() }},
    localDataVersion: {get: () => version, set(value) { version = value; if (watch) page.onLocalDataVersionChanged() }}
  })
  page.localArticles = [row(326), row(325), row(324)]
  const mirror = Promise.withResolvers()
  let syncCalls = 0
  storage.syncLibraryStructure = () => { syncCalls++; return mirror.promise }
  t.after(() => mirror.resolve(true))
  return { ...f, page, list, closed, messages, notifications, reads, mirror, syncCalls: () => syncCalls }
}

for (const view of ['col_recent', 'col_reading', 'library', 'col_6', 'col_unfiled']) {
  test('committed trash move reaches the lazy rows before directory sync in ' + view, async t => {
    const f = setup(t, view)
    const {page, mirror, closed, notifications, messages} = f
    const moving = page.deleteLocalArticle(326)
    await tick()
    assert.ok(f.row(326).deletedAt > 0)
    assert.equal(f.row(324).deletedAt, 0)
    assert.equal(f.row(324).hasPrimaryAttachment, 1)
    assert.equal(f.syncCalls(), 1)
    assert.deepEqual(notifications.at(-1), [325, 324])
    assert.equal(page.selectedLocalArticleId, 0)
    assert.equal(page.isRightOpen, false)
    assert.equal(page.globalPreviewId, 0)
    assert.deepEqual(closed, ['pdf_326'])
    assert.equal(page.localDataVersion, 1)
    mirror.resolve(true)
    await moving
    assert.deepEqual(f.events, [326])
    assert.equal(page.localDataVersion, 1)
    assert.deepEqual(messages, ['app.string.msg_moved_to_trash'])
    assert.equal(page.localMutationRunning, false)
  })
}

test('a previous recent-items query cannot restore the row, even if the fresh query has not returned', async t => {
  const f = setup(t, 'col_recent', true)
  const {page, DBHelper: db, mirror} = f
  const old = Promise.withResolvers(), fresh = Promise.withResolvers()
  const staleRows = page.localArticles.slice()
  const query = db.queryRecentLocalArticles.bind(db)
  let loads = 0
  db.queryRecentLocalArticles = () => ++loads === 1 ? old.promise : fresh.promise
  const stale = page.loadLocalArticles()
  const moving = page.deleteLocalArticle(326)
  await tick()
  old.resolve(staleRows)
  await stale
  assert.deepEqual(ids(page.localArticles), [325, 324])
  assert.equal(loads, 2)
  fresh.resolve(await query(50))
  await tick()
  assert.deepEqual(ids(page.localArticles), [325, 324])
  mirror.resolve(false)
  await moving
  assert.deepEqual(f.messages, ['app.string.msg_moved_to_trash_external'])
  assert.equal(loads, 2)
})

for (const blocker of ['recovery', 'transaction']) {
  test('failed ' + blocker + ' leaves the list, details and PDF intact', async t => {
    const f = setup(t)
    if (blocker === 'recovery') f.StorageService.ensureRecoverableItemFiles = async () => false
    else f.DBHelper.recordCloudSyncEvent = async () => { throw Error('disk full') }
    f.mirror.resolve(true)
    await f.page.deleteLocalArticle(326)
    assert.equal(f.row(326).deletedAt, 0)
    assert.equal(f.page.localDataVersion, 0)
    assert.equal(f.page.selectedLocalArticleId, 326)
    assert.equal(f.page.isRightOpen, true)
    assert.deepEqual(f.notifications, [[326, 325, 324]])
    assert.deepEqual(f.closed, [])
    assert.deepEqual(f.messages, ['app.string.msg_move_to_trash_failed'])
    assert.equal(f.page.localMutationRunning, false)
  })
}

test('switching selection during recovery keeps the newly selected article and search', async t => {
  const f = setup(t)
  const gate = Promise.withResolvers()
  f.StorageService.ensureRecoverableItemFiles = () => gate.promise
  const moving = f.page.deleteLocalArticle(326)
  await tick()
  assert.equal(f.page.localDataVersion, 0)
  assert.deepEqual(f.notifications.at(-1), [326, 325, 324])
  f.page.selectedLocalArticleId = 324
  f.page.selectedLocalArticle = f.row(324)
  f.page.localSearchQuery = f.list.searchQuery = 'shared'
  gate.resolve(true)
  await tick()
  assert.deepEqual(f.notifications.at(-1), [324])
  assert.equal(f.page.selectedLocalArticleId, 324)
  assert.equal(f.page.selectedLocalArticle.hasPrimaryAttachment, 1)
  assert.equal(f.page.localSearchQuery, 'shared')
  assert.equal(f.page.isRightOpen, true)
  f.mirror.resolve(true)
  await moving
})

test('opening the trash before sync completes must keep its copy visible and selected', async t => {
  const f = setup(t)
  const moving = f.page.deleteLocalArticle(326)
  await tick()
  f.page.activeTabId = 'col_trash'
  f.page.localArticles = [f.row(326)]
  f.page.selectedLocalArticleId = 326
  f.page.selectedLocalArticle = f.row(326)
  f.mirror.resolve(true)
  await moving
  assert.deepEqual(ids(f.page.localArticles), [326])
  assert.equal(f.page.selectedLocalArticleId, 326)
  assert.ok(f.page.selectedLocalArticle.deletedAt > 0)
})

test('post-commit directory error reports a pending mirror instead of an unsuccessful move', async t => {
  const f = setup(t)
  const moving = f.page.deleteLocalArticle(326)
  await tick()
  f.mirror.reject(Error('mirror unavailable'))
  await moving
  assert.ok(f.row(326).deletedAt > 0)
  assert.deepEqual(f.notifications.at(-1), [325, 324])
  assert.deepEqual(f.messages, ['app.string.msg_moved_to_trash_external'])
  assert.equal(f.page.localMutationRunning, false)
})

test('a detached observer cannot skip external directory maintenance after commit', async t => {
  const f = setup(t)
  let calls = 0
  f.mirror.resolve(true)
  const ok = await f.TrashService.moveToTrash(326, {}, () => { calls++; throw Error('unmounted') })
  assert.ok(ok)
  assert.equal(calls, 1)
  assert.equal(f.syncCalls(), 1)
  assert.ok(f.row(326).deletedAt > 0)
})

test('a paged search stays on its current rows, refills and continues without gaps or duplicates', async t => {
  const f = setup(t, 'library', true)
  const { db, page, list } = f
  db.exec("WITH RECURSIVE seq(id) AS (VALUES(1000) UNION ALL SELECT id+1 FROM seq WHERE id<1430) " +
    "INSERT INTO local_articles(id, title, dateAdded, deletedAt) SELECT id, 'Shared title', id, 0 FROM seq")
  page.localSearchQuery = list.searchQuery = 'shared'
  await page.loadLocalArticles()
  await page.loadLocalArticles(false)
  assert.equal(page.localArticles.length, 400)
  const before = ids(page.localArticles)
  const target = before[225]
  const moving = page.deleteLocalArticle(target)
  await tick()
  assert.ok(f.row(target).deletedAt > 0)
  assert.deepEqual(ids(page.localArticles).slice(0, 399), before.filter(id => id !== target))
  assert.equal(page.localHasMore, true)
  assert.equal(page.localLoadingMore, false)
  assert.equal(page.localSearchQuery, 'shared')
  assert.equal(page.selectedLocalArticleId, 326)
  await page.loadLocalArticles(false)
  assert.deepEqual(ids(page.localArticles), db.prepare("SELECT id FROM local_articles " +
    "WHERE deletedAt=0 AND title LIKE '%Shared%' ORDER BY dateAdded DESC,id DESC").all().map(r => r.id))
  assert.equal(page.localHasMore, false)
  f.mirror.resolve(true)
  await moving
})

test('switching to trash during PDF recovery never filters its rows as active literature', async t => {
  const f = setup(t)
  const gate = Promise.withResolvers()
  f.StorageService.ensureRecoverableItemFiles = () => gate.promise
  const moving = f.page.deleteLocalArticle(326)
  f.page.activeTabId = 'col_trash'
  f.page.localArticles = [{...f.row(326), deletedAt: 9}]
  f.page.selectedLocalArticleId = 326
  gate.resolve(true)
  await tick()
  assert.deepEqual(ids(f.page.localArticles), [326])
  assert.equal(f.page.selectedLocalArticleId, 326)
  assert.equal(f.page.localDataVersion, 1)
  f.mirror.resolve(true)
  await moving
})

test('two taps while recovery is in progress produce only one refresh and one database event', async t => {
  const f = setup(t)
  const gate = Promise.withResolvers()
  f.StorageService.ensureRecoverableItemFiles = () => gate.promise
  const moving = f.page.deleteLocalArticle(326)
  await f.page.deleteLocalArticle(326)
  gate.resolve(true)
  await tick()
  assert.deepEqual(f.events, [326])
  assert.deepEqual(f.notifications, [[326, 325, 324], [325, 324]])
  assert.equal(f.syncCalls(), 1)
  f.mirror.resolve(true)
  await moving
  assert.equal(f.page.localDataVersion, 1)
})
