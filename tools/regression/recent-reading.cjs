'use strict'
// Run the production reader, list and database against an isolated in-memory RDB.
const { test } = require('node:test')
const assert = require('node:assert/strict')
const { readFileSync } = require('node:fs')
const { join } = require('node:path')
const { DatabaseSync } = require('node:sqlite')
const suite = name => readFileSync(join(__dirname, name + '.cjs'), 'utf8')
const browser = suite('browser')
const { load, source, part, setup } = Function('require', '__dirname',
  browser.split('for (const first of')[0] + '\nreturn {load,source,part,setup}')(require, __dirname)
const ReadStatus = { Unread: 0, Reading: 1, Read: 2 }
const PdfReadingState = load(source('model/PdfReadingState'), {}, 'PdfReadingState')
const sqlite = Function('setup', 'load', 'source', 'DatabaseSync', 'noop',
  browser.slice(browser.indexOf('function sqlite(t)'), browser.indexOf("test('attachment, path")) +
  '\nreturn sqlite')(setup, (code, env, type) => load(code, {
    ReadStatus, PdfReadingState, util: {generateRandomUUID: () => require('node:crypto').randomUUID()}, ...env
  }, type),
  source, DatabaseSync, () => {})
const openReader = Function('require', '__dirname', suite('reader-load').split("test('jump supersedes")[0] +
  '\nreturn fixture')(require, __dirname)
const tick = () => new Promise(setImmediate)
const ids = rows => rows.map(row => row.id)
const pageMethods = (a, b) => part('pages/Index', '  private ' + a, '  private ' + b)
const readerMethods = (a, b) => part('components/PdfReaderView', '  private ' + a, '  private ' + b)
const recent = 'col_reading'

function workspace(t) {
  const { db, D, env, bag } = sqlite(t)
  db.exec(load(part('model/DBHelper', 'const SQL_CREATE_REMOTE_DELETES:',
    'const SQL_CREATE_CLOUD_SYNC_TOMBSTONES_TABLE:'), {}, 'SQL_CREATE_REMOTE_DELETES'))
  db.exec("DELETE FROM local_articles; INSERT INTO local_articles (id,title,dateAdded,dateModified,readStatus) " +
    "VALUES(12,'Test',10,11,0),(20,'Test',20,21,1),(22,'Other',30,31,2);" +
    "INSERT INTO attachments(id,itemId,isPrimary) VALUES('p1',12,1)")
  // The browser adapter models INSERT. The reading table also uses the platform's
  // three-argument ON_CONFLICT_REPLACE call to keep one position per article.
  const insert = D.store.insert
  const query = D.store.querySql
  D.store.querySql = (...args) => {
    const result = query(...args)
    result.getDouble = result.getLong
    return result
  }
  D.store.insert = function (table, values, ...conflict) {
    if (!conflict.length) return insert(table, values)
    return db.prepare('INSERT OR REPLACE INTO ' + table + '(' + Object.keys(values).join(',') +
      ') VALUES (' + Object.keys(values).map(() => '?').join(',') + ')').run(...Object.values(values)).lastInsertRowid
  }
  const browserTabs = {activateOrOpen: () => true, getActiveTabId: () => 'web', setDownloadSource() {}}
  const deps = {...env, DBHelper: D, ReadStatus, PdfReadingState, DOMAIN: 1, TAG: 'recent',
    LOCAL_ARTICLE_PAGE_SIZE: 200, LocalArticle: env.LiteratureItem, BrowserTabManager: browserTabs,
    TabManager: {getActiveTab: () => null, getCurrentContext: () => ({type:'websites'}), getPdfTabs: () => []}}
  const Page = load('class Page {\n' + [
    pageMethods('get isLibraryView(', 'async onBibKeyVersionChanged('),
    pageMethods('async loadLocalArticles(', 'loadMoreLocalArticles('),
    pageMethods('async handleLocalArticleClick(', 'async readableLocalPdf('),
    pageMethods('statusReadRequests:', 'async markLocalArticleReadStatus('),
    pageMethods('handleSmartImported(', 'async checkWebViewFallback('),
    pageMethods('openUrl(', 'handleThemeModeChange(')
  ].join('\n') + '}', deps, 'Page')
  const page = Object.assign(new Page(), {activeTabId: 'library', activeTabType: 'library', tabRestored: true,
    localSearchQuery: '', localYearOrder: 0, selectionToken: 0, selectedLocalArticleId: 0,
    localLoadToken: 0, localDataVersion: 0, localArticles: [], showToast() {}, refreshArticleSnapshot() {}})
  // Connect the actual @StorageLink/@Watch bindings used on the device.
  const watchers = new Map(Array.from(source('pages/Index').matchAll(
    /@Storage(?:Link|Prop)\('(\w+)'\)\s+@Watch\('(\w+)'\)/g), m => [m[1], m[2]]))
  const publish = env.AppStorage.setOrCreate
  env.AppStorage.setOrCreate = (key, value) => {
    publish(key, value)
    const method = watchers.get(key)
    if (method && page[method]) page[method]()
  }
  const showRecent = async () => {
    page.activeTabId = recent
    await page.loadLocalArticles()
    return ids(page.localArticles)
  }
  const progress = () => db.prepare('SELECT * FROM pdf_reading_states ORDER BY articleId').all()
  const visible = async () => ids(await D.queryRecentlyReadArticles(50))
  const save = (id, at = Date.now(), page = 1, attachment = id === 12 ? 'p1' : '') =>
    D.savePdfReadingState({articleId:id, currentPage:page, totalPages:45, lastReadTime:at}, attachment)
  return {db, D, page, env, deps, bag, showRecent, progress, visible, save, browserTabs}
}

test('a manual detail open of an unread paper populates Recently Read without inventing PDF progress', async t => {
  const f = workspace(t)
  await f.page.handleLocalArticleClick(12)
  assert.equal(f.page.selectedLocalArticleId, 12)
  assert.equal(f.page.selectedLocalArticle.readStatus, 1)
  assert.deepEqual(await f.showRecent(), [12])
  assert.deepEqual(f.progress(), [])
})

test('reopening a previously read paper updates recency without editing metadata or scheduling sync', async t => {
  const f = workspace(t)
  const previous = Date.now() - 86400000
  await f.save(22, previous, 9)
  const before = f.progress()
  await f.page.handleLocalArticleClick(20)
  assert.deepEqual(await f.visible(), [20, 22])
  await new Promise(resolve => setTimeout(resolve, 8))
  await f.page.handleLocalArticleClick(22)
  assert.deepEqual(await f.visible(), [22, 20])
  assert.deepEqual(f.progress(), before)
  assert.deepEqual(f.db.prepare('SELECT dateModified FROM local_articles ORDER BY id').all().map(r => r.dateModified), [11,21,31])
  assert.equal(f.bag.cloudSyncDataVersion, undefined)
  assert.equal(f.db.prepare('SELECT count(*) AS n FROM cloud_sync_events').get().n, 0)
})

test('editing, automatic import selection, stale selection and a missing item are not visits', async t => {
  const f = workspace(t)
  f.page.handleSmartImported(20)
  await tick()
  assert.equal(f.page.selectedLocalArticleId, 20)
  await f.page.handleLocalArticleClick(22, false)
  await f.page.handleLocalArticleClick(999)
  const old = f.page.handleLocalArticleClick(12)
  await f.page.handleLocalArticleClick(20, false)
  await old
  assert.deepEqual(await f.visible(), [])
})

test('a library website visit counts only after a successful open and is distinct from RSS navigation', async t => {
  const f = workspace(t)
  f.page.openUrl('https://example.test/rss', 'RSS')
  f.browserTabs.activateOrOpen = () => false
  f.page.openUrl('https://example.test/blocked', 'blocked', 12)
  await tick()
  assert.deepEqual(await f.visible(), [])
  f.browserTabs.activateOrOpen = () => true
  f.page.openUrl('https://example.test/paper', 'Test', 20)
  await tick()
  assert.deepEqual(await f.visible(), [20])
  assert.deepEqual(f.progress(), [])
})

test('late PDF commit updates an already visible zero without leaving the page or forcing cloud sync', async t => {
  const f = workspace(t)
  assert.deepEqual(await f.showRecent(), [])
  const publish = f.env.AppStorage.setOrCreate
  f.env.AppStorage.setOrCreate = (key, value) => {
    assert.equal(f.db.isTransaction, false, 'the row must be committed before publishing')
    publish(key, value)
  }
  await f.save(12)
  await tick()
  assert.deepEqual(await f.visible(), [12])
  assert.deepEqual(ids(f.page.localArticles), [12])
  assert.equal(f.page.localDataVersion, 0)
  assert.equal(f.bag.cloudSyncDataVersion, undefined)
  assert.equal(f.db.prepare('SELECT COUNT(*) AS n FROM cloud_sync_events').get().n, 0)
})

test('the newer committed result wins against a late empty query and never reloads a different library view', async t => {
  const f = workspace(t)
  const gate = Promise.withResolvers()
  const query = f.D.queryRecentlyReadArticles.bind(f.D)
  let loads = 0
  f.D.queryRecentlyReadArticles = n => ++loads === 1 ? gate.promise : query(n)
  const first = f.showRecent()
  await f.save(12)
  await tick()
  gate.resolve([])
  await first
  assert.deepEqual(ids(f.page.localArticles), [12])
  f.page.activeTabId = 'col_recent'
  f.page.localArticles = [{id:999}]
  await f.save(20)
  await tick()
  assert.equal(loads, 2)
  assert.deepEqual(ids(f.page.localArticles), [999])
})

test('wrong PDF versions, deleted articles and rolled back writes cannot publish a recent read', async t => {
  const f = workspace(t)
  await f.showRecent()
  const token = f.page.localLoadToken
  await f.save(12, Date.now(), 1, 'old')
  f.db.exec('UPDATE local_articles SET deletedAt=123 WHERE id=20')
  await f.save(20)
  f.db.exec("CREATE TRIGGER fail BEFORE INSERT ON pdf_reading_states BEGIN SELECT RAISE(ABORT,'fail'); END")
  await assert.rejects(f.save(12))
  assert.deepEqual(f.progress(), [])
  assert.equal(f.page.localLoadToken, token)
  assert.deepEqual(ids(f.page.localArticles), [])
})

test('30-day cutoff, 50-row cap, unique IDs, read order and trash filtering survive mixed sources', async t => {
  const f = workspace(t)
  const now = Date.now()
  await f.save(12, now - 31 * 86400000)
  assert.deepEqual(await f.visible(), [])
  const article = f.db.prepare('INSERT INTO local_articles(id) VALUES(?)')
  for (let id = 101; id <= 155; id++) {
    article.run(id)
    await f.save(id, now - 1000 - id)
  }
  await f.page.handleLocalArticleClick(155)
  const results = await f.showRecent()
  assert.equal(results.length, 50)
  assert.equal(new Set(results).size, 50)
  assert.deepEqual(results.slice(0, 4), [155,101,102,103])
  f.db.exec('UPDATE local_articles SET deletedAt=123 WHERE id=155')
  assert.deepEqual((await f.visible()).slice(0, 2), [101,102])
  f.db.exec('UPDATE local_articles SET deletedAt=0 WHERE id=155')
  assert.equal((await f.visible())[0], 155)
})

// Feed the real transfer result into the same viewerReady watcher as ArkUI.
// The ArkWeb fixture can finish, fail, or be invalidated while streaming.
async function readerFor(f, options) {
  const now = {value: Date.now()}
  const cached = []
  const transfer = await openReader().open(options)
  const reader = load('class Reader {\n' +
    readerMethods('goToPage(', 'runJs(') +
    readerMethods('async pollSelection(', 'clampPopupX(') +
    readerMethods('readingRecord(', 'releaseViewerDocument(') + '}',
    {...f.deps, Date:{now: () => now.value}, PreferencesUtil: {
      setPdfReadPage: (...args) => cached.push(args), setPdfSidebar() {}}}, 'Reader')
  const model = Object.assign(new reader(), transfer, {lastSavedPage:-1, currentTime:now, focusChanges:0,
    applyReaderFocus() { this.focusChanges++ }, consumeSelection() {}, runViewerScript() {},
    runJs: async () => JSON.stringify({page:model.currentPage}), getUIContext:()=>({})})
  const session = Object.assign(model.annotationBridge.session, {articleId:12, cancelScheduledSave() {},
    accept() {}, flush: async () => {}, needsSave: () => false, updateStatus() {}})
  const changed = source('components/PdfReaderView').match(/@Watch\('(\w+)'\) viewerReady:/)[1]
  if (model.viewerReady) model[changed]()
  await tick()
  return {model, session, cached}
}

for (const count of [1, 45]) {
  test('first visible frame saves a ' + count + '-page PDF without a poll or a page turn', async t => {
    const f = workspace(t)
    const {model} = await readerFor(f, {count})
    assert.equal(model.viewerReady, true)
    assert.equal(model.focusChanges, 1)
    assert.deepEqual(await f.showRecent(), [12])
    assert.equal(f.progress()[0].currentPage, Math.min(2, count))
    assert.equal(f.progress()[0].totalPages, count)
    const position = f.progress()
    await model.pollSelection()
    await tick()
    assert.deepEqual(f.progress(), position, 'the same page is not saved twice')
    assert.equal(f.bag.cloudSyncDataVersion, undefined)
  })
}

for (const failure of ['fail', 'cancel']) {
  test('a PDF transfer with ' + failure + ' never adds a read', async t => {
    const f = workspace(t)
    const { model } = await readerFor(f, {[failure]:true})
    assert.ok(!model.viewerReady)
    assert.deepEqual(await f.showRecent(), [])
    assert.deepEqual(f.progress(), [])
  })
}

test('a transient write error is retried on the same page, then tracking continues normally', async t => {
  const f = workspace(t)
  let attempts = 0
  const insert = f.D.store.insert
  f.D.store.insert = (...args) => {
    if (args[0] === 'pdf_reading_states' && ++attempts === 1) throw Error('temporary I/O failure')
    return insert(...args)
  }
  const {model} = await readerFor(f, {count:45})
  assert.deepEqual(f.progress(), [])
  await model.pollSelection()
  await tick()
  assert.equal(attempts, 1, 'the selection timer must not cause a write storm')
  model.currentTime.value += 5000
  await model.pollSelection()
  await tick()
  assert.equal(attempts, 2)
  assert.deepEqual(await f.showRecent(), [12])
  model.currentPage = 4
  await model.pollSelection()
  await tick()
  assert.equal(f.progress()[0].currentPage, 4)
  assert.equal(f.progress().length, 1)
})

for (const detached of [false, true]) {
  test('closing a reader after the empty list loads refreshes that list, detached=' + detached, async t => {
    const f = workspace(t)
    const {model, session} = await readerFor(f, {count:1})
    // Simulate an initial write lost during interruption. Only the closing write succeeds.
    f.db.exec('DELETE FROM pdf_reading_states')
    const gate = Promise.withResolvers()
    model.runJs = () => gate.promise
    const closing = model.finishReader(session, model.readingRecord(1), true)
    assert.deepEqual(await f.showRecent(), [])
    if (detached) gate.reject(Error('ArkWeb detached'))
    else gate.resolve(JSON.stringify({id:session.id, revision:1, json:'[]', page:1}))
    await closing
    await tick()
    assert.deepEqual(await f.visible(), [12])
    assert.deepEqual(ids(f.page.localArticles), [12])
  })
}

test('an observer failure cannot turn committed progress into a storage failure', async t => {
  const f = workspace(t)
  f.env.AppStorage.setOrCreate = () => { throw Error('detached UI') }
  await f.save(12)
  assert.deepEqual(await f.visible(), [12])
})

test('unavailable history storage must not break opening or mark a different row as read', async t => {
  const f = workspace(t)
  f.db.exec("CREATE TRIGGER readonly BEFORE INSERT ON citeora_app_metadata BEGIN SELECT RAISE(ABORT,'storage'); END")
  await f.page.handleLocalArticleClick(20)
  assert.equal(f.page.selectedLocalArticleId, 20)
  assert.equal(f.page.isRightOpen, true)
  assert.equal(f.page.localDataVersion, 0)
  assert.deepEqual(f.progress(), [])
})

test('opening visible rows keeps keyboard navigation and double-click targets stable until returning', async t => {
  const f = workspace(t)
  for (const id of [12, 20, 22]) await f.save(id, Date.now() - id * 1000)
  assert.deepEqual(await f.showRecent(), [12, 20, 22])
  const cursor = []
  let selected = 0
  for (let i = 0; i < 3; i++) {
    const before = ids(f.page.localArticles)
    const next = before.indexOf(selected) + 1
    selected = before[next]
    cursor.push(selected)
    await f.page.handleLocalArticleClick(selected)
    await tick()
    assert.equal(f.page.localArticles[next].id, selected, 'the second click still targets this article')
  }
  assert.deepEqual(cursor, [12, 20, 22])
  assert.equal((await f.showRecent())[0], 22)
})

test('global search preview can add a missing article while the recent list is visible', async t => {
  const f = workspace(t)
  await f.showRecent()
  await f.page.handleLocalArticleClick(20, true, true)
  await tick()
  assert.deepEqual(ids(f.page.localArticles), [20])
})

test('permanent removal clears the local visit so a later item cannot inherit it', async t => {
  const f = workspace(t)
  await f.page.handleLocalArticleClick(20)
  assert.deepEqual(await f.visible(), [20])
  f.db.exec('UPDATE local_articles SET deletedAt=123 WHERE id=20')
  assert.ok(await f.D.permanentlyDeleteLiteratureItem(20, 123))
  f.db.exec("INSERT INTO local_articles (id,title) VALUES (20,'Different paper')")
  assert.deepEqual(await f.visible(), [])
})

test('detaching after a page turn preserves the latest observed position before the next viewer poll', async t => {
  const f = workspace(t)
  const {model, session, cached} = await readerFor(f, {count:45})
  model.runJs = async () => '{"page":8}'
  await model.pollSelection()
  await tick()
  assert.equal(f.progress()[0].currentPage, 8)
  model.runJs = async () => { throw Error('detached') }
  await model.finishReader(session, model.readingRecord(model.currentPage), true)
  assert.equal(f.progress()[0].currentPage, 8)
  assert.deepEqual(cached.at(-1), [12, 8, 'p1'])
})

test('a delayed selection reply does not undo an explicit page jump', async t => {
  const f = workspace(t)
  const {model, session} = await readerFor(f, {count:45})
  const gate = Promise.withResolvers()
  model.runJs = () => gate.promise
  const pending = model.pollSelection()
  model.goToPage(17)
  gate.resolve('{"page":4}')
  await pending
  await tick()
  assert.equal(model.currentPage, 17)
  assert.notEqual(f.progress()[0].currentPage, 4)
  model.runJs = async () => { throw Error('detached') }
  await model.finishReader(session, model.readingRecord(model.currentPage), true)
  assert.equal(f.progress()[0].currentPage, 17)
})

test('a rejected stale attachment cannot overwrite the tab overview cache or new PDF page', async t => {
  const f = workspace(t)
  f.db.exec("UPDATE attachments SET id='p2' WHERE itemId=12")
  await f.save(12, Date.now(), 10, 'p2')
  const {model, session, cached} = await readerFor(f, {count:45})
  model.runJs = async () => JSON.stringify({id:session.id, revision:1, json:'[]', page:9})
  await model.finishReader(session, model.readingRecord(2), true)
  assert.equal(f.progress()[0].currentPage, 10)
  assert.deepEqual(cached, [])
})

test('a delayed closing snapshot cannot roll back a newer committed reading position', async t => {
  const f = workspace(t)
  const {model, session, cached} = await readerFor(f, {count:45})
  const gate = Promise.withResolvers()
  const snapshot = model.readingRecord(2)
  model.runJs = () => gate.promise
  const closing = model.finishReader(session, snapshot, true)
  const expected = await f.D.queryPdfReadingState(12)
  const next = Object.assign(expected.clone(), {currentPage:10, lastReadTime:snapshot.lastReadTime + 100})
  const updated = await f.D.replaceImportedReadingState(12, expected, next, 'p1')
  assert.equal(updated.currentPage, 10)
  const before = cached.length
  gate.resolve(JSON.stringify({id:session.id, revision:1, json:'[]', page:2}))
  await closing
  assert.equal(f.progress()[0].currentPage, 10)
  assert.equal(f.progress()[0].lastReadTime, next.lastReadTime)
  assert.equal(cached.length, before)
})

test('a late first-frame response from a prior document cannot change the new session page', async () => {
  const r = await openReader().open({count:45})
  const send = r.runJs.bind(r)
  r.viewerReady = false
  let delivered = false
  r.runJs = async script => {
    const value = await send(script)
    if (script.includes('__pdfReady')) {
      delivered = true
      r.loadToken++
      r.loadedArticleId = 20
      r.currentPage = 7
      r.annotationBridge.session = {id:99, articleId:20}
    }
    return value
  }
  await r.sendPdfToViewer()
  assert.equal(delivered, true)
  assert.equal(r.currentPage, 7)
  assert.equal(r.viewerReady, false)
})
