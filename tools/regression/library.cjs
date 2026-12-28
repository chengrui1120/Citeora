'use strict'
// Run with Node 22.13+ via node --test tools/regression/*.cjs
const { test } = require('node:test')
const assert = require('node:assert/strict')
const { DatabaseSync } = require('node:sqlite')
const { stripTypeScriptTypes } = require('node:module')
const { readFileSync } = require('node:fs')
const { join } = require('node:path')

const source = name => readFileSync(join(__dirname, '../../entry/src/main/ets', name + '.ets'), 'utf8')
const load = (code, env, result) => Function(...Object.keys(env), stripTypeScriptTypes(
  code.replace(/^import .*$/gm, '').replace(/^export /gm, '')
) + '\nreturn ' + result)(...Object.values(env))
const index = source('pages/Index')
function methods(start, end) {
  const a = index.indexOf('  private ' + start)
  const b = index.indexOf('  private ' + end, a + 1)
  assert.ok(a > 0 && b > a, start)
  return index.slice(a, b)
}
const pageCode = ['class Page {',
  methods('findLocalArticleById(', 'onSelectedLocalArticleIdChanged('),
  methods('get isLibraryView(', 'onLocalDataVersionChanged('),
  methods('handleSmartImported(', 'async handleWebsiteImport('),
  methods('async handleLocalArticleUpdated(', 'editLocalArticle('),
  methods('onFeedDataVersionChanged(', 'async loadAggregateFeedData('),
  methods('async checkRssSelection(', 'async loadMoreRssArticles('),
  methods('async refreshCurrentFeed(', 'async autoRefresh('),
  methods('cancelLocalSearch(', 'async deleteLocalArticle('),
  methods('clearArticleReadTimer(', 'async handleArticleDoubleClick('), '}'].join('\n')
const noop = () => {}
const hilog = { error: noop, warn: noop, info: noop }
const ReadStatus = { Unread: 0, Reading: 1, Read: 2 }
class RdbPredicates {
  constructor(table) { this.table = table }
  filters = {}
  equalTo(key, value) { this.filters[key] = value; return this }
  greaterThan(key, value) { this.gt = [key, value]; return this }
  and() { return this }
}

function fixture(t, syncBusy = false) {
  const db = new DatabaseSync(':memory:')
  t.after(() => db.close())
  const tables = ['ITEM_SYNC_KEYS','EXTERNAL_MANAGED_PATHS','LOCAL_ARTICLES','COLLECTION_ARTICLES','TAGS','ARTICLE_TAGS','NOTES','PDF_ANNOTATIONS',
    'AI_CHATS','AI_MESSAGES','PDF_READING_STATES','ATTACHMENTS','FEEDS','ARTICLES','RSS_SEEN_ARTICLES','CLOUD_SYNC_EVENTS','READ_SNAPSHOTS','FEED_REVISIONS','NOTE_REVISIONS','APP_METADATA']
  const { DBHelper, schema } = load(source('model/DBHelper'),
    { hilog, ReadStatus, util:{generateRandomUUID:()=>require('node:crypto').randomUUID()},
      fileUri:{FileUri:class {constructor(uri){this.path=decodeURIComponent(new URL(uri).pathname)}}},
      Sha256Compat:load(source('utils/Sha256Compat'),{util:{TextEncoder:class {encodeInto(s){return Buffer.from(s)}}}},'Sha256Compat'), RssArticle:class {}, ServiceMsg:{format:key=>key}, relationalStore: { RdbPredicates, SecurityLevel: {}, ConflictResolution: {} } },
    '{DBHelper, schema:[' + tables.map(name => 'SQL_CREATE_' + name + '_TABLE').join(',') +
    ',SQL_CREATE_RSS_ALIASES_TABLE,SQL_DELETE_RSS_ALIASES,SQL_CREATE_RSS_RDF_KEYS,SQL_RESET_RSS_RDF_KEYS,SQL_CREATE_RSS_PENDING_TABLE,'+
    'SQL_CREATE_RSS_DEFERRED_TABLE,SQL_APPLY_RSS_PENDING,SQL_APPLY_RSS_PROMOTED,' +
    'SQL_RESET_RSS_PENDING,SQL_CREATE_REMOTE_DELETES]}')
  db.exec(schema.join(';') + ';ALTER TABLE local_articles ADD COLUMN hasPrimaryAttachment INTEGER DEFAULT 0;' +
    'ALTER TABLE rss_feeds ADD COLUMN etag TEXT DEFAULT ""; ALTER TABLE rss_feeds ADD COLUMN lastModified TEXT DEFAULT "";' +
    'ALTER TABLE rss_feeds ADD COLUMN dateModified INTEGER DEFAULT 0')
  // Adapt the platform query result and predicates. The app builds the SQL and value buckets.
  const row = id => db.prepare('SELECT * FROM local_articles WHERE id=?').get(id)
  const article = id => Object.assign({}, row(id), { clone() { return { ...this } } })
  const events = []
  const fields = obj => Object.keys(obj).map(k => k + '=?')
  const where = p => fields(p.filters).join(' AND ') + (p.gt ? ' AND '+p.gt[0]+'>?' : '')
  const args = p => [...Object.values(p.filters), ...(p.gt ? [p.gt[1]] : [])]
  Object.assign(DBHelper, {
    store: {
      beginTransaction: () => db.exec('BEGIN'), commit: () => db.exec('COMMIT'), rollBack: () => db.exec('ROLLBACK'),
      querySql: (sql, bind=[]) => {
        const rows = db.prepare(sql).all(...bind)
        let index = -1
        const columns = Object.keys(rows[0] ?? {})
        return { goToNextRow: () => ++index < rows.length, close: noop,
          getColumnIndex: key => columns.indexOf(key), getLong: i => rows[index][columns[i]], getString: i => rows[index][columns[i]],
          isColumnNull: i => rows[index][columns[i]] == null }
      },
      executeSql: (sql, bind=[]) => db.prepare(sql).run(...bind),
      insert: (table, values) => db.prepare('INSERT OR REPLACE INTO '+table+' ('+Object.keys(values).join(',')+
        ') VALUES ('+Object.keys(values).map(() => '?').join(',')+')').run(...Object.values(values)).lastInsertRowid,
      update: (values, p) => db.prepare('UPDATE '+p.table+' SET '+fields(values).join(',')+' WHERE '+where(p))
        .run(...Object.values(values),...args(p)).changes,
      delete: p => db.prepare('DELETE FROM '+p.table+' WHERE '+where(p)).run(...args(p)).changes
    },
    queryLiteratureItemsFromSql: async (sql, args) => db.prepare(sql).all(...args),
    queryLiteratureItemById: async id => row(id) ?? null,
    queryActiveLiteratureItemById: async id => row(id)?.deletedAt === 0 ? article(id) : null,
    queryLocalArticleById: async id => article(id),
    queryPrimaryAttachment: async () => null,
    recordCloudSyncEvent: async id => events.push(id)
  })
  const StorageService = { syncLibraryStructure: noop, ensureRecoverableItemFiles: async () => true,
    hasPdfEnvelope:()=>false,
    deleteItemFiles: async () => true }
  const RssParser = load(source('services/RssParser'), { DBHelper, hilog, RssArticle: class {} }, 'RssParser')
  const BrowserTabManager = load(source('services/BrowserTabManager'), { hilog }, 'BrowserTabManager')
  const TrashService = load(source('services/TrashService'), { DBHelper, hilog,
    StorageService, PdfTextCache: { remove: noop, pruneOrphans: () => 0 } }, 'TrashService')
  const Page = load(pageCode, { DBHelper, hilog, ReadStatus, fs:{stat:p=>StorageService.stat(p)}, TAG: '', DOMAIN: 0, LOCAL_ARTICLE_PAGE_SIZE: 200,
    StorageService, BrowserTabManager, RssParser, RssArticle: class {}, RssFeed: class {}, RSS_ARTICLE_PAGE_SIZE: 200,
    AppStorage: { get: () => ({}) }, PreferencesUtil: { isCloudSyncConfigured: () => true },
    WorkspaceTab: { pdf: noop }, TabManager: { openTab: noop, updateTabLabel: noop }, $r: x => x,
    CloudSyncService: { isSyncInProgress: () => syncBusy, ensureItemPdfReady: async item => {
      db.prepare("UPDATE local_articles SET hasPrimaryAttachment=1,title='edited' WHERE id=?").run(item.id)
      return 'local.pdf'
    } }
  }, 'Page')
  const page = Object.assign(new Page(), { activeTabType: 'library', activeTabId: 'library', feedRefreshToken:0,
    selectionToken: 0, localLoadToken: 0, localArticles: [], localDataVersion: 0, showToast: noop,
    getCurrentCollectionId: () => 0, localSearchQuery: 'needle' })
  return { db, DBHelper, TrashService, page, events, row, StorageService, RssParser, BrowserTabManager }
}

test('library finds item 201 and pages beyond 500 matches with tied timestamps', async t => {
  const { db, page } = fixture(t)
  const insert = db.prepare('INSERT INTO local_articles(title,dateAdded) VALUES(?,10)')
  for (let i = 1; i <= 601; i++) insert.run(i === 401 ? 'unique needle' : 'needle')
  page.localSearchQuery = 'UNIQUE'
  await page.loadLocalArticles()
  assert.deepEqual(page.localArticles.map(x => x.id), [401])
  page.localSearchQuery = 'needle'
  await page.loadLocalArticles()
  for (let i = 0; i < 3; i++) await page.loadLocalArticles(false)
  assert.equal(page.localHasMore, false)
  assert.deepEqual(page.localArticles.map(x => x.id), Array.from({length:601}, (_,i) => 601-i))
})

test('literal search respects category, unfiled, trash, Unicode and deletedAt order', async t => {
  const { db, DBHelper } = fixture(t)
  db.exec("INSERT INTO local_articles(title,author,deletedAt) VALUES ('100%_','ÖZTÜRK',0),('100XX','王',0),('100%_','',2),('100%_','',1); INSERT INTO collection_articles VALUES(7,1)")
  const ids = async (q, col=0, trash=false, last=null, n=200) =>
    (await DBHelper.searchLibraryPage(q, col, trash, last, n)).map(x => x.id)
  assert.deepEqual(await ids('%_', 7), [1])
  assert.deepEqual(await ids('%_', 9), [])
  assert.deepEqual(await ids('100', -1), [2])
  assert.deepEqual(await ids('王'), [2])
  assert.deepEqual(await ids('öztürk', 0, false, null, 1), [1])
  assert.deepEqual(await ids('%_', 0, true), [3,4])
  assert.deepEqual(await ids('%_', 0, true, {id:3,deletedAt:2}), [4])
})

test('global selection loads the correct off-page article and discards stale lookups', async t => {
  const { db, DBHelper, page } = fixture(t)
  db.exec("INSERT INTO local_articles(id,title) VALUES (1,'old'), (201,'target')")
  page.selectedLocalArticle = { id:1 }
  await page.handleLocalArticleClick(201, true)
  assert.equal(page.selectedLocalArticle.id, 201)
  assert.equal(page.selectedLocalArticleId, 201)
  assert.equal(page.isRightOpen, true)
  const original = DBHelper.queryActiveLiteratureItemById
  let release
  DBHelper.queryActiveLiteratureItemById = id => id === 1 ? new Promise(res => { release = res }) : original(id)
  const delayed = page.handleLocalArticleClick(1,true)
  await page.handleLocalArticleClick(201,true)
  release(await original(1))
  await delayed
  assert.equal(page.selectedLocalArticle.id, 201)
})

test('aggregate RSS click supplies the selected article to the same detail panel as a single feed', t => {
  const { page } = fixture(t)
  const condition = index.match(/else if \(\(this\.activeTabType === 'feed'[^{}]+(?=\) \{\s*ArticleDetail\()/)
  assert.ok(condition)
  const visible = Function('return ' + condition[0].slice('else if ('.length))
  page.articles = [{id:7, isRead:true, clone(){return {id:this.id}}}]
  for (const view of ['subscription','feed']) {
    page.activeTabType = view
    page.selectedArticleId = 0
    assert.equal(visible.call(page), false)
    page.handleArticleClick(7)
    assert.equal(visible.call(page), true)
    assert.equal(page.selectedArticle.id, 7)
  }
  page.activeTabType = 'library'
  assert.equal(visible.call(page), false)
})

test('cleanup visits every row once even when the entire first page is blocked', async t => {
  const { db, TrashService } = fixture(t)
  const insert = db.prepare('INSERT INTO local_articles(deletedAt) VALUES(?)')
  for (let i=0;i<101;i++) insert.run(42)
  const seen = []
  TrashService.permanentlyDelete = async id => {
    seen.push(id)
    if (id === 100) throw new Error('locked')
    if (id !== 1) return false
    db.prepare('DELETE FROM local_articles WHERE id=?').run(id)
    return true
  }
  const result = await TrashService.emptyTrash({})
  assert.equal(result.failed,100)
  assert.equal(result.deleted,1)
  assert.equal(new Set(seen).size,101)
  assert.equal(seen.length,101)
})

test('one failed deletion counted once, expired cleanup preserves fresh trash and active items', async t => {
  const { db, TrashService } = fixture(t)
  db.exec('INSERT INTO local_articles(deletedAt) VALUES (1),(2),(0)')
  const seen = []
  TrashService.permanentlyDelete = async id => {
    seen.push(id)
    if (id === 1) return false
    db.prepare('DELETE FROM local_articles WHERE id=?').run(id)
    return true
  }
  assert.equal((await TrashService.emptyTrash({})).failed,1)
  db.prepare('INSERT INTO local_articles(deletedAt) VALUES(?)').run(Date.now())
  seen.length = 0
  assert.equal((await TrashService.cleanupExpired({})).failed,1)
  assert.deepEqual(seen,[1])
})

test('busy cloud target does not fall through to a web page or start another download', async t => {
  const {db,page,row}=fixture(t,true)
  db.exec("INSERT INTO local_articles(title,link) VALUES ('old','https://example.org/article')")
  const notices=[]
  page.showToast=msg=>notices.push(msg)
  page.openUrl=()=>assert.fail('unexpected web navigation')
  await page.handleLocalArticleDoubleClick(1)
  assert.deepEqual(notices,['app.string.cloud_sync_busy'])
  assert.equal(row(1).title,'old')
  assert.equal(row(1).readStatus,0)
})

test('opening a newly downloaded PDF cannot undo attachment and metadata updates or mark a read item as reading', async t => {
  const { db, page, DBHelper, events, row } = fixture(t)
  db.exec("INSERT INTO local_articles(title) VALUES ('old')")
  await page.handleLocalArticleDoubleClick(1)
  assert.equal(row(1).hasPrimaryAttachment, 1)
  assert.equal(row(1).title,'edited')
  assert.equal(row(1).readStatus,1)
  await DBHelper.updateLiteratureReadStatus(1,2)
  await DBHelper.updateLiteratureReadStatus(1,1,true)
  assert.equal(row(1).readStatus,2)
  assert.deepEqual(events,[1,1])
})

test('snapshot restoration restores timestamps, trash and attachment state without a new edit event', async t => {
  const { db, DBHelper, events, row } = fixture(t)
  db.exec("INSERT INTO local_articles(title,filePath,deletedAt,dateModified,hasPrimaryAttachment) VALUES ('old','a',5,7,1)")
  const before = row(1)
  db.exec("UPDATE local_articles SET title='new',filePath='',deletedAt=0,dateModified=11,hasPrimaryAttachment=0")
  await DBHelper.restoreLiteratureItemSnapshot(before, row(1))
  assert.deepEqual(row(1),before)
  assert.deepEqual(events,[])
})

test('browser completion belongs to the initiating tab and hex id, even after switching tabs', t => {
  const { BrowserTabManager: tabs } = fixture(t)
  const browser = source('components/WebViewBrowser')
  const part = (a,b) => browser.slice(browser.indexOf('  private '+a+'('),browser.indexOf('  private '+b+'('))
  const storage = {}
  const smart=source('services/SmartImportService')
  const BrowserImportRequest=load(smart.slice(smart.indexOf('export class BrowserImportRequest'),
    smart.indexOf('export class SmartImportResult')),{},'BrowserImportRequest')
  const Browser = load('class Browser {\n' + part('completePdfFetch','navigateBackAfterPdfFetch') +
    part('onFetchPdfTriggered','handleBrowserContextMenu') + '\n}', {
      hilog, BrowserTabManager:tabs, BrowserImportRequest, DOMAIN:0,TAG:'',
      AppStorage:{get:k=>storage[k],setOrCreate:(k,v)=>{storage[k]=v}}
    }, 'Browser')
  const completed = []
  const begin = (id,article,hex) => {
    const view = Object.assign(new Browser(),{browserTabId:id, isActive:true, fetchPdfTrigger:1,
      fetchPdfUrl:'https://example.org/'+id, normalizeNavigableUrl:s=>s, downloadDelegateRegistered:true,
      webController:{loadUrl:noop},navigateBackAfterPdfFetch:noop,onPdfFetchError:noop,
      onPdfFetchComplete:(file,token,owner)=>completed.push([token,owner])})
    view.currentUrl='https://example.org/article/'+id
    view.fetchPdfTrigger=tabs.queuePdf(id,view.currentUrl,article,view.fetchPdfUrl,hex)
    view.onFetchPdfTriggered()
    return view
  }
  const a=begin('A',1,'11111111')
  a.isActive=false
  const b=begin('B',2,'22222222')
  b.completePdfFetch('A.pdf','11111111')
  assert.deepEqual(completed,[])
  b.completePdfFetch('B.pdf','22222222')
  a.completePdfFetch('A.pdf','11111111')
  a.completePdfFetch('A.pdf','11111111')
  assert.deepEqual(completed,[['22222222',2],['11111111',1]])
  const c=begin('C',3,'33333333')
  c.failPdfFetch('interrupted')
  assert.equal(c.downloadArticleId,0)
  assert.equal(tabs.takeDownloadSource('C'),0)
})


test('permanent deletion rechecks attachment registration inside the delete transaction', async t=>{
  const {db,DBHelper:b,TrashService,StorageService,row}=fixture(t)
  db.exec("INSERT INTO local_articles(title,deletedAt) VALUES ('trash',42)")
  StorageService.ensureRecoverableItemFiles=async()=>true
  let queries=0
  b.queryAttachmentsByItemId=async()=>{
    if(++queries===1)return []
    return [{id:'feed1234',itemId:1,fileName:'new.pdf'}]
  }
  let touched=false
  StorageService.deleteItemFiles=async()=>{touched=true;return true}
  assert.equal(await TrashService.permanentlyDelete(1,{},false),false)
  assert.equal(queries,2)
  assert.equal(touched,false)
  assert.equal(row(1).deletedAt,42)
})

test('restore during cleanup preserves the item and its dependents, even if trashed again', async t => {
  const { db, DBHelper, TrashService, StorageService, row } = fixture(t)
  db.exec("INSERT INTO local_articles(title,deletedAt) VALUES ('trash',42); INSERT INTO collection_articles VALUES(3,1)")
  DBHelper.queryAttachmentsByItemId = async () => []
  let files = 0
  StorageService.deleteItemFiles = async () => { files++; return true }
  let resume
  StorageService.ensureRecoverableItemFiles = () => new Promise(resolve => { resume = resolve })
  const deletion = TrashService.permanentlyDelete(1,{},false)
  await Promise.resolve()
  await DBHelper.restoreLiteratureItemFromTrash(1)
  resume(true)
  assert.equal(await deletion,false)
  assert.equal(row(1).deletedAt,0)
  assert.equal(db.prepare('SELECT COUNT(*) AS n FROM collection_articles').get().n,1)
  await DBHelper.moveLiteratureItemToTrash(1)
  StorageService.ensureRecoverableItemFiles = async () => true
  assert.equal(await TrashService.permanentlyDelete(1,{},false,42),false)
  assert.equal(files,0)
  assert.equal(await TrashService.permanentlyDelete(1,{},false),true)
  assert.equal(files,1)
  assert.equal(row(1),undefined)
  assert.equal(db.prepare('SELECT COUNT(*) AS n FROM collection_articles').get().n,0)
})

test('stale import snapshot refuses a same-timestamp edit and leaves the write queue usable', async t => {
  const { db, DBHelper, row } = fixture(t)
  db.exec("INSERT INTO local_articles(title,dateModified) VALUES ('old',10)")
  const before = row(1)
  db.exec("UPDATE local_articles SET title='import',dateModified=20")
  const imported = row(1)
  db.exec("UPDATE local_articles SET title='user'")
  await assert.rejects(DBHelper.restoreLiteratureItemSnapshot(before,imported))
  assert.equal(row(1).title,'user')
  await DBHelper.updateLiteratureReadStatus(1,2)
  assert.equal(row(1).readStatus,2)
})

test('smart import selects the new row before list reload, without claiming a later download', async t => {
  const { db, page, DBHelper, BrowserTabManager: tabs } = fixture(t)
  db.exec("INSERT INTO local_articles(title,readStatus) VALUES ('import',1)")
  const messages = []
  page.showToast = msg => messages.push(msg)
  page.importRequest = 0
  tabs.activeTabId = 'tabA'
  DBHelper.queryPrimaryAttachment = async () => null
  page.handleSmartImported(1)
  await new Promise(resolve => setImmediate(resolve))
  assert.equal(page.selectedLocalArticleId,1)
  assert.equal(page.selectedLocalArticle.title,'import')
  assert.deepEqual(messages,[])
  assert.equal(tabs.takeDownloadSource('tabA'),0)
  tabs.setDownloadSource('tabA',1)
  tabs.setDownloadSource('tabB',2)
  assert.equal(tabs.takeDownloadSource('tabB'),2)
  assert.equal(tabs.takeDownloadSource('tabB'),0)
  assert.equal(tabs.takeDownloadSource('tabA'),1)
})

test('slow edit callback cannot replace the newly selected article or duplicate a list row', async t => {
  const { db, page } = fixture(t)
  db.exec("INSERT INTO local_articles(title) VALUES ('A edited'),('B')")
  page.selectedLocalArticleId = 1
  page.localArticles = [{id:1},{id:2}]
  const saving = page.handleLocalArticleUpdated()
  page.selectedLocalArticleId = 2
  page.selectedLocalArticle = {id:2,title:'B'}
  page.selectionToken++
  await saving
  assert.equal(page.selectedLocalArticle.title,'B')
  assert.deepEqual(page.localArticles.map(x => x.id),[1,2])
  assert.equal(page.localArticles[0].title,'A edited')
})

test('clicking unread item on page two updates the row without dropping pagination', async t => {
  const { db, page, row } = fixture(t)
  const insert = db.prepare("INSERT INTO local_articles(title,dateAdded) VALUES ('needle',12)")
  for (let i=0;i<410;i++) insert.run()
  await page.loadLocalArticles()
  await page.loadLocalArticles(false)
  const target = page.localArticles[211]
  target.clone = function(){return {...this}}
  await page.handleLocalArticleClick(target.id)
  assert.equal(row(target.id).readStatus,1)
  assert.equal(page.localDataVersion,0)
  assert.equal(page.localArticles.length,400)
  assert.equal(page.localHasMore,true)
  await page.markLocalArticleReadStatus(target.id,2)
  assert.equal(page.localArticles[211].readStatus,2)
  await page.loadLocalArticles(false)
  assert.equal(page.localArticles.length,410)
})

test('delayed RSS refresh cannot overwrite edits, insert after deletion or use a changed URL', async t => {
  const { db, DBHelper, RssParser } = fixture(t)
  db.exec("INSERT INTO rss_feeds(url,title) VALUES ('url','original')")
  const feed = () => db.prepare('SELECT * FROM rss_feeds WHERE id=1').get()
  const parser = new RssParser()
  let resume
  parser.fetchFeed = () => new Promise(resolve => { resume=resolve })
  const article = {title:'New',guid:'unique',author:'',publishDate:'',publication:'',summary:'',doi:'',keywords:'',link:'',pdfLink:''}
  const response = {articles:[article],etag:'new',lastModified:'modified'}
  let refreshing = parser.syncFeedOnce(feed())
  await DBHelper.updateFeed({...feed(),title:'edited',refreshIntervalMinutes:123})
  resume({notModified:true})
  await refreshing
  assert.equal(feed().refreshIntervalMinutes,123)
  assert.equal(feed().title,'edited')
  assert.equal(feed().notModifiedStreak,1)
  refreshing=parser.syncFeedOnce(feed())
  await DBHelper.updateFeed({...feed(),url:'new-url'})
  resume(response)
  assert.equal(await refreshing,0)
  assert.equal(feed().etag,'')
  refreshing=parser.syncFeedOnce(feed())
  resume(response)
  assert.equal(await refreshing,1)
  assert.equal(feed().etag,'new')
  refreshing=parser.syncFeedOnce(feed())
  await DBHelper.deleteFeed(1)
  resume({...response,articles:[{...article,title:'late',guid:'late'}]})
  assert.equal(await refreshing,0)
  assert.equal(feed(),undefined)
  assert.equal(db.prepare('SELECT count(*) n FROM rss_articles').get().n,0)
})

test('single feed refresh finishing after a switch keeps the aggregate list intact', async t => {
  const { page, DBHelper, RssParser } = fixture(t)
  Object.assign(page,{activeTabType:'feed',selectedFeedId:1,rssLoadToken:0})
  let resume
  const wait = new Promise(resolve=>{resume=resolve})
  RssParser.prototype.syncFeed=()=>wait
  Object.assign(DBHelper,{queryAllFeeds:async()=>[{id:1}],queryAllFeedsArticlesPage:async()=>[{id:99}],
    cleanupExpiredArticles:async()=>{}})
  const refresh = page.refreshCurrentFeed()
  await Promise.resolve()
  page.selectedFeedId=0
  page.activeTabType='subscription'
  await page.loadAggregateArticles()
  resume(0)
  await refresh
  assert.deepEqual(page.articles,[{id:99}])
})


test('event failure rolls back insertion and failed imports leave no pending events for removed rows', async t => {
  const {db,DBHelper,row}=fixture(t)
  db.exec("INSERT INTO local_articles(title) VALUES ('seed'); CREATE TRIGGER deny BEFORE INSERT ON cloud_sync_events " +
    "BEGIN SELECT RAISE(ABORT,'event failure'); END")
  const item={...row(1),title:'new'}
  await assert.rejects(DBHelper.insertLocalArticle(item))
  assert.equal(db.prepare('SELECT count(*) n FROM local_articles').get().n,1)
  db.exec('DROP TRIGGER deny')
  const id=await DBHelper.insertLocalArticle(item)
  db.prepare("INSERT INTO cloud_sync_events(itemId,operation,attachmentId) VALUES (?,'create','abcd1234'),(1,'delete','')").run(id)
  assert.equal(db.prepare('SELECT count(*) n FROM cloud_sync_events').get().n,3)
  assert.equal(await DBHelper.permanentlyDeleteLiteratureItem(id,undefined,row(id)),true)
  assert.deepEqual(db.prepare('SELECT itemId FROM cloud_sync_events').all().map(r=>r.itemId),[1])
})

test('rollback claims only unchanged inserted rows, including same-clock edits', async t => {
  const {db, DBHelper, row} = fixture(t)
  db.exec("INSERT INTO local_articles(title,dateModified) VALUES ('A',10),('B',10); INSERT INTO notes(articleId,content) VALUES(1,'user note')")
  const expected = row(1)
  db.exec("UPDATE local_articles SET title='edited' WHERE id=1")
  assert.equal(await DBHelper.permanentlyDeleteLiteratureItem(1,undefined,expected),false)
  assert.equal(row(1).title,'edited')
  assert.equal(db.prepare('SELECT COUNT(*) n FROM notes WHERE articleId=1').get().n,1)
  assert.equal(await DBHelper.permanentlyDeleteLiteratureItem(2,undefined,row(2)),true)
  assert.equal(row(2),undefined)
})

test('identity lookup refuses conflicting DOIs, shared links and ambiguous metadata', async t => {
  const {db, DBHelper} = fixture(t)
  db.exec("INSERT INTO local_articles(title,author,year,doi,link) VALUES ('A','Smith',2020,'https://doi.org/10/old','url')")
  const find = values => DBHelper.findLiteratureItemIdByIdentity({ title:'A',author:'Smith',year:2020,doi:'',link:'',...values })
  assert.equal(await find({doi:'10/new',link:'new'}),0)
  assert.equal(await find({doi:'10/new',link:'url'}),0)
  assert.equal(await find({doi:'10/OLD',title:'renamed'}),1)
  assert.equal(await find({title:'Other',link:'url'}),0)
  assert.equal(await find({link:'url'}),1)
  assert.equal(await find({}),1)
  db.exec("INSERT INTO local_articles(title,author,year,doi) VALUES ('A','Smith',2020,'10/new')")
  assert.equal(await find({}),0)
  assert.equal(await find({doi:'10/new'}),2)
})

test('permanent trash cleanup retains the deletion clock but rollback of an insert does not',async t=>{
  const {db,DBHelper:b,row}=fixture(t)
  db.exec("INSERT INTO local_articles(title,doi,deletedAt) VALUES ('purged','DOI: 10.1/A',30),('rollback','10.1/B',0);"+
    "INSERT INTO local_articles(title,author,year,link,deletedAt) VALUES ('Paper','A, B',2023,'https://test',35)")
  assert.equal(await b.permanentlyDeleteLiteratureItem(1,25),false)
  assert.equal(await b.permanentlyDeleteLiteratureItem(2,undefined,row(2)),true)
  assert.deepEqual(await b.queryRemoteDeletes(),[])
  db.exec("CREATE TRIGGER busy BEFORE INSERT ON archive_remote_deletes BEGIN SELECT RAISE(ABORT,'busy');END")
  await assert.rejects(b.permanentlyDeleteLiteratureItem(1,30),/busy/)
  assert.equal(row(1).deletedAt,30)
  db.exec('DROP TRIGGER busy')
  assert.equal(await b.permanentlyDeleteLiteratureItem(1,30),true)
  assert.equal(await b.permanentlyDeleteLiteratureItem(3,35),true)
  const svc=load(source('services/LibraryTransferService').replace(/^import [\s\S]*? from '[^'\r\n]+'\s*$/gm,''),{DBHelper:b},'LibraryTransferService')
  const entries=(await b.queryRemoteDeletes()).map(s=>JSON.parse(s))
  const clocks=new Map(entries.map(entry=>[svc.deletionIdentity(entry),entry]))
  assert.equal(svc.matchTombstone({doi:'10.1/a'},clocks).deletedAt,30)
  assert.equal(svc.matchTombstone({title:'Paper',author:'A, B',year:2023,link:'https://test'},clocks).deletedAt,35)
  assert.ok(b.validItemOrigin(entries[1].origin))
  assert.deepEqual(entries.map(entry=>svc.deletionKey(entry)),db.prepare('SELECT identityKey FROM archive_remote_deletes ORDER BY identityKey').all().map(r=>r.identityKey))
})

test('revival retires old pending events atomically without swallowing later edits or attachments',async t=>{
  const {db,DBHelper:b}=fixture(t)
  db.exec("INSERT INTO cloud_sync_events(itemId,operation,attachmentId) VALUES(1,'annotation',''),(1,'delete',''),(1,'create','a')")
  const watermark=await b.pendingRestoreBoundary(1)
  assert.equal(watermark,2)
  const commit=(changes=new Map())=>b.commitArchiveSubscriptions([],[],[],changes,[],new Map(),new Map([[1,watermark]]))
  await assert.rejects(commit(new Map([[1,[{digest:'bad',through:1}]]])))
  assert.ok(await b.hasPendingCloudSyncEventForItem(1,'annotation'))
  assert.equal(await b.hasPendingCloudSyncEventForItem(1,'annotation',false,watermark),false)
  db.exec("INSERT INTO cloud_sync_events(itemId,operation) VALUES (1,'annotation')")
  await commit()
  assert.deepEqual(db.prepare("SELECT id FROM cloud_sync_events WHERE status='pending' ORDER BY id").all().map(r=>r.id),[3,4])
})

test('cleanup winning the race cannot emit a successful restore event', async t => {
  const {db, TrashService, DBHelper, events} = fixture(t)
  db.exec("INSERT INTO local_articles(title,deletedAt) VALUES('A',10),('B',11)")
  assert.equal(await DBHelper.permanentlyDeleteLiteratureItem(1,10),true)
  await assert.rejects(TrashService.restore(1,{}), /no longer available/)
  assert.deepEqual(events,[])
  await TrashService.restore(2,{})
  assert.deepEqual(events,[2])
  await assert.rejects(TrashService.restore(2,{}))
  assert.deepEqual(events,[2])
})

test('aggregate sync finishing during the current single-feed query cannot cancel it', async t => {
  const {page, DBHelper, RssParser} = fixture(t)
  Object.assign(page,{activeTabType:'subscription',selectedFeedId:0,rssLoadToken:0,articles:[{id:1},{id:2}],tabRestored:true})
  let resume, finish
  RssParser.prototype.syncAllFeeds=()=>new Promise(resolve=>{resume=resolve})
  DBHelper.queryArticlesByFeedIdPage=()=>new Promise(resolve=>{finish=resolve})
  DBHelper.queryAllFeedsArticlesPage=async()=>[{id:1},{id:2}]
  const refreshing=page.refreshCurrentFeed()
  page.activeTabType='feed'
  page.selectedFeedId=2
  const loading=page.loadArticles(2)
  resume()
  await refreshing
  finish([{id:2}])
  await loading
  assert.deepEqual(page.articles,[{id:2}])
})

test('late feed title lookup cannot replace or invalidate the aggregate page', async t => {
  const {page,DBHelper}=fixture(t)
  Object.assign(page,{activeTabType:'feed',selectedFeedId:1,feedViewToken:0,rssLoadToken:0,articles:[{id:1}]})
  let release,finish
  DBHelper.queryAllFeeds=()=>new Promise(resolve=>{release=resolve})
  DBHelper.queryAllFeedsArticlesPage=()=>new Promise(resolve=>{finish=resolve})
  DBHelper.queryArticlesByFeedIdPage=async()=>[{id:1}]
  const stale=page.loadFeedData(1)
  Object.assign(page,{activeTabType:'subscription',selectedFeedId:0,selectedFeedTitle:'All'})
  const current=page.loadAggregateArticles()
  release([{id:1,title:'old'}])
  await stale
  finish([{id:1},{id:2}])
  await current
  assert.equal(page.selectedFeedTitle,'All')
  assert.deepEqual(page.articles,[{id:1},{id:2}])
})

test('creating a tag after a switch only updates the initiating article', async () => {
  const detail=source('components/LocalArticleDetail')
  const calls=[]
  let resume
  const DBHelper={queryTagByName:()=>new Promise(resolve=>{resume=resolve}),insertTag:()=>5,
    addArticleTag:(id,tag)=>calls.push([id,tag])}
  const Detail=load('class Detail {'+detail.slice(detail.indexOf('  private async handleCreateTag('),
    detail.indexOf('  private async deleteNote('))+'}',{DBHelper,hilog,TAG:'',DOMAIN:0},'Detail')
  const view=Object.assign(new Detail(),{article:{id:1},onArticleUpdated:id=>calls.push(id),
    loadTagsAndNotes:()=>calls.push('reloaded')})
  const creating=view.handleCreateTag('label')
  view.article={id:2}
  resume(null)
  await creating
  assert.deepEqual(calls,[[1,5],1])
})

test('automatic 409/503 cooldown survives pending changes and stays scoped to the target', async () => {
  for(const status of [409,503]) {
    let target='one',now=1000
    const timers=[]
    const Page=load('class Page {'+methods('scheduleAutoCloudSync(', 'onDbInitError(')+'}',{
      DBHelper:{hasPendingCloudSyncEvents:async()=>true}, AppStorage:{get:()=>({})},
      PreferencesUtil:{isCloudSyncConfigured:()=>true,cloudTargetPrefix:()=>target,getCloudPushBlockedUntil:()=>0},
      CloudSyncService:{isSyncInProgress:()=>false,cancelDeferredPullRetry:noop,
        uploadArchive:async()=>({success:false,message:'HTTP '+status})},
      Date:{now:()=>now},setTimeout:(_,ms)=>timers.push(ms),clearTimeout:noop,hilog,TAG:'',DOMAIN:0
    },'Page')
    const page=Object.assign(new Page(),{autoCloudSyncTimerId:-1,dbReady:1,prefsReady:1})
    await page.runAutoCloudSync()
    now+=5000
    page.scheduleAutoCloudSync(3500)
    target='two'
    page.scheduleAutoCloudSync(3500)
    assert.deepEqual(timers,[1800000,1795000,3500])
  }
})

test('PDF-ready rechecks mounted rows without pagination and ignores stale lookups', async () => {
  const row=source('components/LocalArticleTable')
  const callbacks=[],resolvers=[]
  const start=row.indexOf('  private onPdfReady()')
  const Row=load('class Row {'+row.slice(start,row.indexOf('  build() {',start))+'}',{
    AppStorage:{get:()=>({})},DBHelper:{queryPrimaryAttachment:()=>new Promise(r=>resolvers.push(r))},
    StorageService:{resolveAttachmentPath:a=>a.path}, setTimeout:cb=>callbacks.push(cb), clearTimeout:noop
  },'Row')
  const view=Object.assign(new Row(),{article:{id:1,hasPrimaryAttachment:false},pdfCheck:0,pdfTimer:-1})
  view.aboutToAppear()
  view.onPdfReady()
  view.onPdfReady()
  assert.equal(callbacks.length,1)
  callbacks[0]()
  resolvers[1]({path:'local.pdf'})
  await Promise.resolve()
  assert.equal(view.pdfOnDevice,true)
  view.article={id:2}
  view.onArticleChanged()
  resolvers[0]({path:'old.pdf'})
  await Promise.resolve()
  assert.equal(view.pdfOnDevice,false)
})

test('duplicate no-DOI matches never invite an insert on the import path',async t=>{
  const {db,DBHelper}=fixture(t)
  db.exec("INSERT INTO local_articles(title,author,year,doi,link) VALUES ('A','Smith',2020,'',''),('A','Smith',2020,'','')")
  const row={title:'A',author:'Smith',year:2020,doi:'',link:''}
  for(let i=0;i<3;i++) await assert.rejects(DBHelper.findLiteratureItemIdByIdentity(row,true),/lt_ambiguous_item/)
  assert.equal(await DBHelper.findLiteratureItemIdByIdentity(row),0)
  assert.equal(db.prepare('SELECT count(*) AS n FROM local_articles').get().n,2)
})

test('deleting a detail note requires matching both the article and the note in SQLite',async t=>{
  const {db,DBHelper}=fixture(t)
  db.exec("INSERT INTO notes(articleId,content) VALUES(1,'user note')")
  const count=()=>db.prepare('SELECT count(*) n FROM notes').get().n
  await DBHelper.deleteNote(1,false,2)
  assert.equal(count(),1)
  await DBHelper.deleteNote(1,false,1)
  assert.equal(count(),0)
})

test('a dismissed note dialog handles a failed save even after losing its UI context',async()=>{
  const component=source('components/AddNoteDialog')
  const method=component.slice(component.indexOf('private async saveNote('))
  const log=[]
  const Dialog=load('class Dialog { '+method,{DOMAIN:0,TAG:'note',hilog:{
    error:()=>log.push('save failed'),warn:()=>log.push('closed')},
    DBHelper:{insertNote:async()=>{throw Error('offline')}}},'Dialog')
  const dialog=new Dialog()
  Object.assign(dialog,{editingNote:null,noteContent:'draft',getUIContext(){throw Error('gone')},
    onSave:()=>log.push('success')})
  await dialog.saveNote()
  assert.deepEqual(log,['save failed','closed'])
  assert.equal(dialog.noteContent,'draft')
})

test('changing detail selection clears notes immediately and rejects old edit and delete callbacks',async()=>{
  const code=source('components/LocalArticleDetail')
  let finish
  const calls=[]
  const Detail=load('class Detail {'+code.slice(code.indexOf('  private onArticleChanged('),code.indexOf('  build() {'))+
    code.slice(code.indexOf('  private editNote('),code.indexOf('  private formatTimestamp('))+'}',{
    hilog,TAG:'',DOMAIN:0,DBHelper:{queryTagsByArticleId:()=>new Promise(r=>{finish=r}),queryNotesByArticleId:()=>[],
      queryPrimaryAttachment:()=>null,deleteNote:(...args)=>calls.push(args)}},'Detail')
  const old={id:11,articleId:1}
  const view=Object.assign(new Detail(),{cancelInlineEdit:noop,article:{id:2},selectedArticleId:2,detailLoadToken:0,
    articleNotes:[old],articleTags:[{}],primaryAttachment:{},onArticleUpdated:noop})
  view.onArticleChanged()
  assert.deepEqual(view.articleNotes,[])
  assert.deepEqual(view.articleTags,[])
  assert.equal(view.primaryAttachment,null)
  view.editNote(old)
  assert.equal(view.showNoteDialog,false)
  await view.deleteNote(old)
  assert.deepEqual(calls,[])
  finish([])
  const current={id:12,articleId:2,content:'latest'}
  view.editNote(current)
  assert.equal(view.editingNote,current)
  view.loadTagsAndNotes=noop
  await view.deleteNote(current)
  assert.deepEqual(calls,[[12,true,2,'latest']])
})

test('provider 60 minute block outlasts the automatic 30 minute retry, including a skipped success',async()=>{
  let until=0,now=100,attempts=0
  const timers=[]
  const Page=load('class Page {'+methods('scheduleAutoCloudSync(', 'onDbInitError(')+'}',{
    DBHelper:{hasPendingCloudSyncEvents:async()=>true},AppStorage:{get:()=>({})},
    PreferencesUtil:{isCloudSyncConfigured:()=>true,cloudTargetPrefix:()=>1,getCloudPushBlockedUntil:()=>until},
    CloudSyncService:{isSyncInProgress:()=>false,cancelDeferredPullRetry:noop,uploadArchive:async()=>{
      attempts++
      if(attempts===1){until=now+3600000;return {success:false,message:'HTTP 409'}}
      if(attempts===2) until=now+5000
      return {success:true}
    }},Date:{now:()=>now},setTimeout:(_,ms)=>timers.push(ms),clearTimeout:noop,hilog,TAG:'',DOMAIN:0
  },'Page')
  const page=Object.assign(new Page(),{autoCloudSyncTimerId:-1,dbReady:1,prefsReady:1})
  await page.runAutoCloudSync()
  now+=1800000
  await page.runAutoCloudSync()
  assert.equal(attempts,1)
  now=until
  await page.runAutoCloudSync()
  now=until
  await page.runAutoCloudSync()
  assert.equal(attempts,3)
  assert.deepEqual(timers,[3600000,1800000,5000])
})

test('mark-all-read updates only the initiating feed when selection changes in flight',async()=>{
  let finish
  const calls=[]
  const Page=load('class Page {'+methods('setFeedUnreadCount(', 'decrementUnreadCount(')+
    methods('async markAllRead(', 'markSingleArticleRead(')+'}',{DBHelper:{
      markAllReadByFeedId:id=>new Promise(r=>{calls.push(id);finish=r})}},'Page')
  const selected={id:12,feedId:2,isRead:false,clone(){return {...this}}}
  const page=Object.assign(new Page(),{selectedFeedId:1,feedViewToken:1,feedDataVersion:0,isAggregateFeedView:()=>false,
    feedUnreadCounts:{feed_1:5,feed_2:9}})
  const marking=page.markAllRead()
  Object.assign(page,{selectedFeedId:2,feedViewToken:2,selectedArticleId:12,articles:[selected],selectedArticle:selected})
  finish()
  await marking
  assert.deepEqual(calls,[1])
  assert.equal(page.selectedArticle.isRead,false)
  assert.equal(page.articles[0].isRead,false)
  assert.deepEqual(page.feedUnreadCounts,{feed_1:0,feed_2:9})
  const normal=page.markAllRead()
  finish()
  await normal
  assert.equal(page.selectedArticle.isRead,true)
  assert.equal(page.feedUnreadCounts.feed_2,0)
})

test('SQLite identity matching folds accented case before checking ambiguity',async t=>{
  const {db,DBHelper}=fixture(t)
  const insert=db.prepare('INSERT INTO local_articles(title,author,year) VALUES(?,?,2020)')
  const row={title:'\u00c9tude clinique',author:'M\u00fcller',year:2020,doi:'',link:''}
  insert.run(row.title,row.author)
  for(const title of [row.title,row.title.toLowerCase(),row.title.toUpperCase()]){
    assert.equal(await DBHelper.findLiteratureItemIdByIdentity({...row,title},true),1)
  }
  insert.run(row.title.toUpperCase(),row.author.toUpperCase())
  await assert.rejects(DBHelper.findLiteratureItemIdByIdentity(row,true),/lt_ambiguous_item/)
})

test('zero timestamps are real keyset rows for export, collections and unfiled items',async t=>{
  const {db,DBHelper}=fixture(t)
  db.exec("INSERT INTO local_articles(title,dateAdded) VALUES ('A',0),('B',0),('C',10)")
  for (const query of [DBHelper.queryLiteratureItemsKeysetPage,DBHelper.queryUnfiledLiteratureItemsKeysetPage,
    (...a)=>DBHelper.queryLiteratureItemsByCollectionIdKeysetPage(1,...a)]) {
    if(query!==DBHelper.queryLiteratureItemsKeysetPage && query!==DBHelper.queryUnfiledLiteratureItemsKeysetPage)
      db.exec('INSERT INTO collection_articles(collectionId,articleId) VALUES(1,1),(1,2),(1,3)')
    const page=await query(0,0,2)
    assert.deepEqual(page.map(r=>r.id),[3,2])
    assert.deepEqual((await query(0,2,2)).map(r=>r.id),[1])
    assert.deepEqual(await query(0,1,2),[])
  }
})

test('import field update and pending event are committed or rolled back together',async t=>{
  const {db,DBHelper,row}=fixture(t)
  db.exec("INSERT INTO local_articles(title,summary,dateModified) VALUES ('A','',10); CREATE TRIGGER deny BEFORE INSERT ON cloud_sync_events BEGIN SELECT RAISE(ABORT,'reject event'); END")
  const before=row(1)
  await assert.rejects(DBHelper.mergeEmptyFields(before,['summary'],['imported']))
  assert.deepEqual(row(1),before)
  db.exec('DROP TRIGGER deny')
  const events=[]
  const after=await DBHelper.mergeEmptyFields(before,['summary'],['imported'],events)
  assert.equal(after.summary,'imported')
  assert.equal(db.prepare('SELECT count(*) n FROM cloud_sync_events').get().n,1)
  db.exec("INSERT INTO cloud_sync_events(itemId,operation) VALUES(1,'update')")
  await DBHelper.restoreLiteratureItemSnapshot(before,after,events[0])
  assert.equal(row(1).summary,'')
  assert.equal(db.prepare('SELECT count(*) n FROM cloud_sync_events WHERE id<>?').get(events[0]).n,1)
  assert.equal(db.prepare('SELECT count(*) n FROM cloud_sync_events WHERE id=?').get(events[0]).n,0)
})

function notePanel(db) {
  const code=source('components/NotesSidePanel')
  const Note=load(source('model/Note'),{},'Note')
  const View=load(code.slice(code.indexOf('class PendingNote'),code.indexOf('@Component'))+
    'class Panel {'+code.slice(code.indexOf('  aboutToAppear('),code.indexOf('  @Builder'))+'}',
    {DBHelper:db,Note,hilog,TAG:'',DOMAIN:0,AUTOSAVE_DELAY_MS:2000},'Panel')
  const panel=Object.assign(new View(),{currentArticleId:1,loadedArticleId:-1,saveTimerId:-1,pendingDirty:false,
    loadVersion:0,noteWrites:Promise.resolve()})
  return {panel,note:(id,articleId)=>Object.assign(new Note(),{id,articleId,content:'text'+id})}
}

test('sidebar clears stale notes on switch and ignores delayed delete and ABA query callbacks',async()=>{
  const reads=[],deletes=[]
  const {panel:p,note}=notePanel({queryNotesByArticleId:id=>new Promise(resolve=>reads.push(resolve)),
    deleteNote:async(...args)=>deletes.push(args)})
  const select=async id=>{p.currentArticleId=id; const job=p.loadFor(id);await Promise.resolve();return {job}}
  const first=await select(1)
  reads[0]([note(10,1)])
  await first.job
  const second=await select(2)
  p.startEditing()
  p.deleteNoteDoc(1,10)
  assert.deepEqual([p.hasNote,p.editing,p.note.id],[false,false,0])
  const third=await select(1)
  const fourth=await select(2)
  reads[3]([note(23,2)])
  await fourth.job
  reads[1]([note(21,2)])
  reads[2]([note(12,1)])
  await Promise.all([second.job,third.job])
  p.deleteNoteDoc(1,10)
  assert.deepEqual(deletes,[])
  assert.equal(p.note.id,23)
  p.deleteNoteDoc(2,23)
  await p.noteWrites
  assert.deepEqual(deletes,[[23,true,2,'text23']])
})

test('sidebar pending insert stays with A, serializes another edit and cannot replace B',async()=>{
  let finish
  const calls=[]
  const {panel:p,note}=notePanel({queryNotesByArticleId:async id=>id===2?[note(22,2)]:[],
    insertNote:(article,content)=>new Promise(r=>{finish=r;calls.push([article,content])}),
    updateNote:async n=>calls.push([n.id,n.articleId,n.content])})
  await p.loadFor(1)
  p.startEditing()
  p.onEditText('first')
  p.flushSave()
  await Promise.resolve()
  p.onEditText('last')
  p.currentArticleId=2
  const loading=p.loadFor(2)
  finish(11)
  await loading
  assert.deepEqual(calls,[[1,'first'],[11,1,'last']])
  assert.deepEqual([p.note.id,p.note.articleId,p.loadedArticleId],[22,2,2])
})

function rssReplica(t) {
  const {db,DBHelper:b}=fixture(t)
  db.exec("INSERT INTO rss_feeds(url,title) VALUES ('feed','feed'); INSERT INTO rss_articles(feedId,guid) VALUES(1,'a'),(1,'untouched')")
  b.queryAllFeeds=async()=>[{url:'feed',id:1}]
  b.queryArticleIdByKey=async(id,key)=>db.prepare('SELECT id FROM rss_articles WHERE feedId=? AND guid=?').get(id,key)?.id??0
  let notifications=0
  b.notifyLibraryChangedForSync=()=>notifications++
  const publish=async()=>{const state={feedUrl:'feed',addedKeys:[],removedKeys:[]};await b.exportReadState(1,state,0);return state}
  const pull=state=>b.commitArchiveSubscriptions([],[],[state])
  const row=()=>db.prepare('SELECT isRead,readModifiedAt FROM rss_articles WHERE id=1').get()
  return {db,b,publish,pull,row,notices:()=>notifications}
}

test('full RSS snapshots propagate explicit unreads, reject older replay and omit untouched articles',async t=>{
  const a=rssReplica(t), b=rssReplica(t)
  await a.b.updateArticleReadStatus(1,true)
  const read=await a.publish()
  assert.deepEqual(read.addedKeys,['a'])
  await b.pull(read)
  assert.equal(b.row().isRead,1)
  await a.b.updateArticleReadStatus(1,false)
  await a.pull(read)
  const unread=await a.publish()
  assert.deepEqual(unread.removedKeys,['a'])
  assert.ok(unread.removedAt[0]>read.addedAt[0])
  await b.pull(unread)
  await b.pull(read)
  await b.pull({feedUrl:'feed',addedKeys:['a'],removedKeys:[]})
  assert.equal(b.row().isRead,0)
  await b.b.markAllRssArticlesRead()
  assert.equal(b.notices(),1)
  const refreshed=await b.publish()
  assert.deepEqual(refreshed.addedKeys,['a','untouched'])
  await a.pull(refreshed)
  assert.equal(a.row().isRead,1)
  assert.ok(b.db.prepare('SELECT dateModified FROM rss_feeds').get().dateModified>0)
  await a.b.updateArticleReadStatus(0,false)
  assert.equal(a.row().isRead,1)
})

test('RSS clock migration promotes only existing keys from the old read snapshot',async t=>{
  const a=rssReplica(t)
  a.db.exec("DROP TRIGGER rss_apply_pending_read_v2; DROP TRIGGER rss_apply_promoted_guid; ALTER TABLE rss_articles DROP COLUMN readModifiedAt; INSERT INTO read_state_snapshots VALUES(1,'a'),(1,'expired')")
  a.b.columnExists=(table,col)=>table!=='rss_articles'||a.db.prepare('PRAGMA table_info(rss_articles)').all().some(x=>x.name===col)
  await a.b.migrateFeedColumns()
  const state=await a.publish()
  assert.deepEqual(state.removedKeys,['a'])
  await a.b.markAllReadByFeedId(1)
  await a.b.migrateFeedColumns()
  assert.equal(a.row().isRead,1)
})

test('sidebar failure cannot expose stale actions and retry only opens the selected article',async()=>{
  let attempt=0
  const {panel:p,note}=notePanel({queryNotesByArticleId:async id=>{
    if(!attempt++)throw Error('unavailable')
    return [note(12,id)]
  }})
  await p.loadFor(1)
  p.startEditing()
  assert.deepEqual([p.loadFailed,p.hasNote,p.editing],[true,false,false])
  await p.loadFor(1)
  p.startEditing()
  assert.deepEqual([p.loadFailed,p.hasNote,p.editing,p.note.id],[false,true,true,12])
})

test('database rollback protects an edited item and waits for file verification under the writer lock',async t=>{
  const {db,DBHelper:b,row}=fixture(t)
  db.exec("INSERT INTO local_articles(title,dateModified) VALUES ('old',10)")
  const old=row(1)
  db.exec("UPDATE local_articles SET title='updated' WHERE id=1")
  let calls=0
  assert.equal(await b.permanentlyDeleteLiteratureItem(1,undefined,old,async()=>{calls++;return true}),false)
  assert.equal(calls,0)
  let release,started
  const ready=new Promise(r=>{started=r})
  const removing=b.permanentlyDeleteLiteratureItem(1,undefined,row(1),()=>new Promise(r=>{release=r;started()}))
  await ready
  const edit=b.safeExecuteSql("UPDATE local_articles SET title='new edit' WHERE id=1")
  await new Promise(r=>setImmediate(r))
  assert.equal(row(1).title,'updated')
  release(false)
  assert.equal(await removing,false)
  await edit
  assert.equal(row(1).title,'new edit')
})

test('sidebar keeps failed edits after switching or recreating the view and offers retry',async()=>{
  for(const initial of [true,false]) {
    let saved='',fail=true
    const save=async content=>{if(fail)throw Error('offline');saved=content;return 1}
    const {panel:p,note}=notePanel({queryNotesByArticleId:async id=>id===1&&initial?[note(1,1)]:[],
      updateNote:async n=>save(n.content),insertNote:async(id,content)=>save(content)})
    await p.loadFor(1)
    p.startEditing()
    p.onEditText('draft A')
    p.currentArticleId=2
    await p.loadFor(2)
    assert.equal(p.note.content,'')
    const q=Object.assign(new p.constructor(),{currentArticleId:1,loadedArticleId:-1,saveTimerId:-1,
      pendingDirty:false,loadVersion:0,noteWrites:Promise.resolve()})
    await q.loadFor(1)
    assert.equal(q.editText,'draft A')
    assert.ok(q.saveFailed && q.pendingDirty && q.editing)
    fail=false
    q.finishEditing()
    await q.noteWrites
    assert.equal(saved,'draft A')
    assert.equal(q.saveFailed,false)
  }
})

test('note merge validates all fragments, rolls back partial deletes, and failed event cannot duplicate a note',async t=>{
  const {db,DBHelper:b}=fixture(t)
  db.exec("INSERT INTO local_articles(id,title) VALUES (1,'a')")
  db.exec("ALTER TABLE notes ADD COLUMN type TEXT DEFAULT 'item'")
  const insert=(content)=>b.insertNote(1,content,1,1,'item')
  const notes=()=>db.prepare('SELECT * FROM notes ORDER BY id').all()
  db.exec("CREATE TRIGGER busy BEFORE INSERT ON cloud_sync_events BEGIN SELECT RAISE(ABORT,'busy'); END")
  await assert.rejects(insert('A'),/busy/)
  assert.equal(notes().length,0)
  db.exec('DROP TRIGGER busy')
  await insert('A')
  await insert('B')
  await insert('C')
  const before=notes(),merged={...before[0],content:'ABC'}
  db.exec("CREATE TRIGGER busy BEFORE DELETE ON notes WHEN OLD.content='C' BEGIN SELECT RAISE(ABORT,'busy'); END")
  await assert.rejects(b.updateNote(merged,before),/busy/)
  assert.deepEqual(notes(),before)
  db.exec("DROP TRIGGER busy;UPDATE notes SET content='D' WHERE content='B'")
  await assert.rejects(b.updateNote(merged,before),/changed/)
  db.exec("DELETE FROM notes WHERE content='A'")
  await assert.rejects(b.updateNote(merged,before),/changed/)
  assert.deepEqual(notes().map(n=>n.content),['D','C'])
  await b.updateNote({...notes()[0],content:'DC'},notes())
  assert.deepEqual(notes().map(n=>n.content),['DC'])
})

test('a new device re-exports delayed read clocks and consumes them once on RSS refresh',async t=>{
  const a=rssReplica(t), b=rssReplica(t)
  await a.b.updateArticleReadStatus(1,true)
  const first=await a.publish()
  b.db.exec('DELETE FROM rss_articles')
  await b.pull(first)
  assert.deepEqual(await b.publish(),first)
  await a.b.updateArticleReadStatus(1,false)
  const latest=await a.publish()
  await b.pull(latest)
  await b.pull(first)
  await b.pull({...first,addedAt:latest.removedAt})
  await b.pull({feedUrl:'feed',addedKeys:['a','b'],removedKeys:[]})
  assert.deepEqual((await b.publish()).removedKeys,['a'])
  b.db.exec("INSERT INTO rss_articles(feedId,guid,contentFingerprint) VALUES(1,'a','x'), (1,'new-guid','b')")
  const rows=b.db.prepare('SELECT isRead,readModifiedAt FROM rss_articles ORDER BY id').all()
  assert.deepEqual(rows.map(x=>[x.isRead,x.readModifiedAt]),[[0,latest.removedAt[0]],[1,0]])
  assert.equal(b.db.prepare('SELECT count(*) AS n FROM rss_pending_reads').get().n,0)
})

test('pending reads respect feed ownership, URL changes and subscription deletion',async t=>{
  const b=rssReplica(t)
  const state={feedUrl:'feed',addedKeys:['other'],removedKeys:[],addedAt:[55]}
  await b.pull(state)
  b.db.exec("INSERT INTO rss_articles(feedId,guid) VALUES(2,'other')")
  assert.equal(b.db.prepare("SELECT isRead FROM rss_articles WHERE feedId=2").get().isRead,0)
  b.db.exec("UPDATE rss_feeds SET url='new' WHERE id=1")
  assert.deepEqual((await b.publish()).addedKeys,[])
  await b.pull(state)
  await b.b.deleteFeed(1)
  assert.equal(b.db.prepare('SELECT count(*) AS n FROM rss_pending_reads').get().n,0)
})

test('restored feed skips foreign validators even after a second pull before first refresh',async t=>{
  const {db,DBHelper:b}=fixture(t)
  const incoming=()=>({url:'new',title:'x',description:'',link:'',autoRefreshInterval:0,
    unreadRetentionDays:30,readRetentionDays:3,refreshIntervalMinutes:60,etag:'other',lastModified:'foreign',notModifiedStreak:3})
  b.queryAllFeeds=async()=>db.prepare('SELECT * FROM rss_feeds').all()
  for(let i=0;i<2;i++)await b.commitArchiveSubscriptions([incoming()],[],[])
  const feed=(await b.queryAllFeeds())[0]
  assert.deepEqual([feed.etag,feed.lastModified,feed.lastSyncTime],['','',0])
})

test('RSS feed and aggregate load all zero timestamps exactly once across the 200 row boundary',async t=>{
  const {db,DBHelper:b}=fixture(t)
  const insert=db.prepare('INSERT INTO rss_articles(feedId,guid,dateAdded) VALUES(1,?,?)')
  for(let i=0;i<209;i++)insert.run(String(i),i===0?100:0)
  for(const get of [(d,id)=>b.queryArticlesByFeedIdPage(1,d,id,201),(d,id)=>b.queryAllFeedsArticlesPage(d,id,201)]) {
    const first=await get(0,0), second=await get(first[199].dateAdded,first[199].id)
    assert.deepEqual([first.length,second.length],[201,9])
    assert.equal(new Set([...first.slice(0,200),...second].map(x=>x.id)).size,209)
  }
})

test('identity compares canonical accents and whitespace on either side, preserving ambiguity and DOI checks',async t=>{
  const {db,DBHelper:b}=fixture(t)
  const item={title:'\u00c9tude clinique',author:'M\u00fcller',year:2023,doi:'',link:''}
  const insert=db.prepare('INSERT INTO local_articles(title,author,year,doi) VALUES(?,?,2023,?)')
  insert.run(item.title.normalize('NFD').replace(' ','  \t'),item.author.normalize('NFD'),'10/one')
  assert.equal(await b.findLiteratureItemIdByIdentity(item,true),1)
  assert.equal(await b.findLiteratureItemIdByIdentity({...item,doi:'10/two'},true),0)
  insert.run(item.title,item.author,'')
  await assert.rejects(b.findLiteratureItemIdByIdentity(item,true),/ambiguous/)
  insert.run('Test  Title','X','')
  assert.equal(await b.findLiteratureItemIdByIdentity({...item,title:'Test Title',author:'X'},true),3)
})

test('conditional rollback checks the complete note and protects pending independent annotations',async t=>{
  const {db,DBHelper:b,row}=fixture(t)
  db.exec("ALTER TABLE notes ADD COLUMN type TEXT DEFAULT 'item'; INSERT INTO local_articles(title) VALUES ('X'); INSERT INTO notes(articleId,type,content,dateAdded,dateModified) VALUES(1,'item','new',10,11)")
  const expected=db.prepare('SELECT * FROM notes').get()
  assert.equal(await b.deleteUnchangedImportedNote({...expected,content:'old'}),false)
  assert.equal(await b.deleteUnchangedImportedNote({...expected,articleId:2}),false)
  assert.equal(await b.deleteUnchangedImportedNote(expected),true)
  db.exec("INSERT INTO cloud_sync_events(itemId,operation,createdAt,status) VALUES(1,'annotation',10,'pending')")
  assert.equal(await b.permanentlyDeleteLiteratureItem(1,undefined,row(1)),false)
})

function persistedNotePanel(t) {
  const {db,DBHelper:b}=fixture(t)
  db.exec("INSERT INTO local_articles(id,title) VALUES (1,'a'),(2,'b'); ALTER TABLE notes ADD COLUMN type TEXT DEFAULT 'item'")
  const notes=()=>db.prepare('SELECT * FROM notes WHERE articleId=1 ORDER BY dateModified DESC,id DESC').all()
  const {panel:p,note}=notePanel(b)
  b.queryNotesByArticleId=async id=>id===1?notes().map(row=>Object.assign(note(row.id,1),row)):[]
  const switchTo=async id=>{p.currentArticleId=id;await p.loadFor(id)}
  return {db,b,p,notes,switchTo}
}

test('switching away from a restored note draft cannot overwrite an intervening AI summary',async t=>{
  const {db,b,p,notes,switchTo}=persistedNotePanel(t)
  await b.insertNote(1,'original')
  await switchTo(1)
  db.exec("CREATE TRIGGER offline BEFORE UPDATE ON notes BEGIN SELECT RAISE(ABORT,'offline'); END")
  p.startEditing()
  p.onEditText('sidebar edit')
  await switchTo(2)
  db.exec('DROP TRIGGER offline')
  await switchTo(1)
  assert.equal(p.editText,'sidebar edit')
  const rows=await b.queryNotesByArticleId(1)
  const summary=rows[0].clone()
  summary.content+=' + AI summary'
  await b.updateNote(summary,rows)
  await switchTo(2)
  assert.deepEqual(notes().map(n=>n.content),['original + AI summary'])
  await switchTo(1)
  assert.ok(p.saveFailed)
  assert.equal(p.editText,'sidebar edit')
  p.finishEditing()
  await p.noteWrites
  assert.deepEqual(notes().map(n=>n.content).sort(),['original + AI summary','sidebar edit'])
})

test('queued note retry uses the committed first edit even after a switch and never duplicates text',async t=>{
  for(const initial of [true,false]){
    const {db,b,p,notes,switchTo}=persistedNotePanel(t)
    if(initial)await b.insertNote(1,'initial')
    await switchTo(1)
    db.exec("CREATE TRIGGER offline BEFORE UPDATE ON notes WHEN NEW.content='first - second' BEGIN SELECT RAISE(ABORT,'offline'); END")
    let release
    p.noteWrites=new Promise(resolve=>{release=resolve})
    p.startEditing()
    p.onEditText('first')
    p.flushSave()
    p.onEditText('first - second')
    const away=switchTo(2)
    release()
    await away
    assert.deepEqual(notes().map(n=>n.content),['first'])
    db.exec('DROP TRIGGER offline')
    await switchTo(1)
    assert.equal(p.editText,'first - second')
    assert.equal(p.note.id,notes()[0].id)
    p.finishEditing()
    await p.noteWrites
    await switchTo(2)
    await switchTo(1)
    assert.equal(p.note.content,'first - second')
    assert.deepEqual(notes().map(n=>n.content),['first - second'])
  }
})

test('mark all covers delayed RSS unreads in the correct feed without marking unknown future articles',async t=>{
  const f=rssReplica(t)
  await f.pull({feedUrl:'feed',addedKeys:[],removedKeys:['later'],removedAt:[100]})
  f.db.exec("INSERT INTO rss_pending_reads VALUES(2,'other',0,200)")
  await f.b.markAllReadByFeedId(1)
  const state=await f.publish()
  assert.ok(state.addedKeys.includes('later'))
  assert.ok(state.addedAt[state.addedKeys.indexOf('later')]>100)
  assert.equal(f.db.prepare('SELECT isRead FROM rss_pending_reads WHERE feedId=2').get().isRead,0)
  await f.b.markAllRssArticlesRead()
  f.db.exec("INSERT INTO rss_articles(feedId,guid) VALUES(1,'later'),(2,'other'),(1,'future')")
  assert.deepEqual(f.db.prepare('SELECT isRead FROM rss_articles ORDER BY id').all().map(x=>x.isRead),[1,1,1,1,0])
})

test('live, pending and mixed read states produce identical wire order and paired timestamps',async t=>{
  const replicas=[]
  for(const n of [0,1,3]){
    const f=rssReplica(t)
    f.db.exec('DELETE FROM rss_articles')
    for(const guid of ['z','q','a'].slice(0,n)) f.db.prepare('INSERT INTO rss_articles(feedId,guid) VALUES(1,?)').run(guid)
    await f.pull({feedUrl:'feed',addedKeys:['z','a'],addedAt:[7,6],removedKeys:['q'],removedAt:[5]})
    replicas.push(await f.publish())
  }
  assert.deepEqual(replicas[0],replicas[1])
  assert.deepEqual(replicas[0],replicas[2])
  assert.deepEqual(replicas[0].addedAt,[6,7])
})

test('double click recovers a zero byte primary and leaves an intact local PDF offline',async t=>{
  for(const size of [0,32,100,101,5000]){
    const {db,page,row,DBHelper:b,StorageService:storage}=fixture(t)
    db.exec("INSERT INTO local_articles(title) VALUES ('original')")
    b.queryPrimaryAttachment=()=>({id:'a'})
    storage.resolveAttachmentPath=()=>'/local.pdf'
    storage.stat=path=>({size})
    const notices=[]
    page.showToast=m=>notices.push(m)
    await page.handleLocalArticleDoubleClick(1)
    assert.equal(row(1).title,size>100?'original':'edited')
    assert.equal(notices.includes('app.string.msg_cloud_pdf_fetching'),size<=100)
  }
})

test('double click opens a readable legacy file before checking cloud availability',async t=>{
  for(const hasPrimary of [false,true])for(const size of [100,501]){
    const {db,page,row,DBHelper:b,StorageService:storage}=fixture(t,true)
    db.exec("INSERT INTO local_articles(title,filePath,link) VALUES ('original','legacy.pdf','https://example.org')")
    b.queryPrimaryAttachment=()=>hasPrimary?{id:'primary'}:null
    storage.resolveAttachmentPath=()=>'/broken.pdf'
    storage.resolveLegacyFilePath=p=>'/'+p
    storage.stat=p=>({size:p==='/legacy.pdf'?size:50})
    page.openUrl=()=>assert.fail('unexpected web navigation')
    const notices=[]
    page.showToast=m=>notices.push(m)
    await page.handleLocalArticleDoubleClick(1)
    assert.deepEqual(notices,size>100?[]:['app.string.cloud_sync_busy'])
    assert.equal(row(1).readStatus,size>100?1:0)
  }
})

test('retry on the same note keeps both the unsaved draft and the newer AI edit',async t=>{
  const {b,p,notes,switchTo}=persistedNotePanel(t)
  await b.insertNote(1,'original')
  await switchTo(1)
  p.startEditing()
  p.onEditText('personal')
  await b.updateNote({...notes()[0],content:'original + summary'})
  p.finishEditing()
  await p.noteWrites
  assert.equal(p.saveFailed,true)
  p.finishEditing()
  await p.noteWrites
  assert.equal(p.saveFailed,false)
  assert.deepEqual(notes().map(n=>n.content).sort(),['original + summary','personal'])
  await switchTo(2)
  await switchTo(1)
  assert.ok(p.note.content.includes('original + summary')&&p.note.content.includes('personal'))
})

test('deleting from an outdated sidebar does not erase a newer note',async t=>{
  const {b,p,notes,switchTo}=persistedNotePanel(t)
  const id=await b.insertNote(1,'old')
  await switchTo(1)
  await b.updateNote({...notes()[0],content:'changed externally'})
  p.deleteNoteDoc(1,id)
  await p.noteWrites
  assert.deepEqual(notes().map(n=>n.content),['changed externally'])
})

test('delete, parent timestamp and sync event are a single transaction',async t=>{
  const {b,db,notes}=persistedNotePanel(t)
  const id=await b.insertNote(1,'original')
  db.exec("DELETE FROM cloud_sync_events; UPDATE local_articles SET dateModified=1; CREATE TRIGGER blocked BEFORE INSERT ON cloud_sync_events BEGIN SELECT RAISE(ABORT,'offline'); END")
  await assert.rejects(b.deleteNote(id,true,1,'original'),/offline/)
  assert.equal(notes().length,1)
  assert.equal(db.prepare('SELECT dateModified FROM local_articles WHERE id=1').get().dateModified,1)
  db.exec('DROP TRIGGER blocked')
  await b.deleteNote(id,true,1,'original')
  assert.equal(notes().length,0)
  assert.equal(db.prepare('SELECT count(*) n FROM cloud_sync_events').get().n,1)
})

test('streaming append reads the latest text inside the writer queue, including competing appends',async t=>{
  const {b,db,notes}=persistedNotePanel(t)
  await b.insertNote(1,'original')
  await Promise.all([b.updateNote({...notes()[0],content:'personal'}),b.appendToItemNote(1,'AI'),b.appendToItemNote(1,'follow-up')])
  assert.deepEqual(notes().map(n=>n.content),['personal\n\nAI\n\nfollow-up'])
  db.exec("CREATE TRIGGER blocked BEFORE INSERT ON cloud_sync_events BEGIN SELECT RAISE(ABORT,'offline'); END")
  await assert.rejects(b.appendToItemNote(1,'extra'),/offline/)
  assert.equal(notes()[0].content,'personal\n\nAI\n\nfollow-up')
  db.exec('DROP TRIGGER blocked')
  await Promise.all([b.appendToItemNote(2,'first'),b.appendToItemNote(2,'second')])
  assert.deepEqual(db.prepare('SELECT content FROM notes WHERE articleId=2').all().map(n=>n.content),['first\n\nsecond'])
})

test('re-import after merging notes recognizes only whole fragments',async t=>{
  const {b,notes,switchTo}=persistedNotePanel(t)
  const svc=load(source('services/LibraryTransferService').replace(/^import [\s\S]*? from '[^'\r\n]+'\s*$/gm,''),{},'LibraryTransferService')
  await b.insertNote(1,'original + edited',1,45)
  for(let i=0;i<3;i++){
    if(!svc.hasNote(notes(),'original')&&!b.isRetiredNote('original',15,await b.queryNoteRevisions(1)))await b.insertNote(1,'original',1,15)
    await switchTo(1)
    await switchTo(2)
  }
  assert.deepEqual(notes().map(n=>n.content),['original + edited\n\noriginal'])
  assert.equal(svc.hasNote(notes(),'edited'),false)
  assert.equal(svc.hasNote(notes(),'original + edited'),false)
  assert.equal(b.isRetiredNote('original + edited',45,await b.queryNoteRevisions(1)),true)
})

test('a changed feed URL isolates live and pending reads, seen keys and snapshots, even with a recycled GUID',async t=>{
  const {db,b,publish}=rssReplica(t)
  await b.updateArticleReadStatus(1,true)
  db.exec("INSERT INTO rss_pending_reads VALUES(1,'later',1,10); INSERT INTO rss_seen_articles(feedId,identityKey,lastSeenAt) VALUES(1,'a',10); INSERT INTO read_state_snapshots VALUES(1,'a'); INSERT INTO rss_articles(feedId,guid,isRead) VALUES(2,'a',1)")
  const feed=()=>db.prepare('SELECT * FROM rss_feeds WHERE id=1').get()
  await b.updateFeed({...feed(),title:'rename'})
  assert.equal((await publish()).addedKeys.length,2)
  await b.updateFeed({...feed(),url:'another'})
  assert.deepEqual((await publish()).addedKeys,[])
  for(const table of ['rss_seen_articles','read_state_snapshots','rss_pending_reads'])assert.equal(db.prepare('SELECT count(*) n FROM '+table+' WHERE feedId=1').get().n,0)
  db.exec("INSERT INTO rss_articles(feedId,guid) VALUES(1,'a')")
  assert.deepEqual(db.prepare("SELECT isRead FROM rss_articles WHERE guid='a' ORDER BY feedId").all().map(r=>r.isRead),[0,1])
  db.exec("UPDATE rss_articles SET isRead=1 WHERE feedId=1")
  assert.deepEqual((await publish()).addedKeys,[]) // an exporter still holding the old URL
  const fresh={feedUrl:'another',addedKeys:[],removedKeys:[]}
  await b.exportReadState(1,fresh,0)
  assert.deepEqual(fresh.addedKeys,['a'])
})

test('summary replacement protects manual suffixes, follow-ups, edited blocks and unbounded legacy text',async t=>{
  const {db,b}=persistedNotePanel(t)
  const Sha256Compat=load(source('utils/Sha256Compat'),{util:{TextEncoder:class {encodeInto(s){return new TextEncoder().encode(s)}}}},'Sha256Compat')
  const llm=source('services/llm/LlmService')
  const llmPart=llm.slice(llm.indexOf('  static sourceLine('),llm.indexOf('  static activeEndpoint('))
  const L=load('class LlmService{'+llmPart+'}',{Sha256Compat,PreferencesUtil:{getAiModel:()=>'demo'}},'LlmService')
  const title='## AI \u603b\u7ed3'
  const manual='## Personal notes\nUSER EDIT'
  const old=L.noteBlock(title,'first\n\nsecond')
  const follow=L.noteBlock('## Follow-up','answer')
  const updated=L.stripAiSummaries('intro\n\n'+old+'\n\n'+manual+'\n\n'+follow+'\n\n'+old)
  assert.ok(updated.includes(manual)&&updated.includes(follow)&&updated.startsWith('intro'))
  assert.ok(!updated.includes('second'))
  assert.ok(L.stripAiSummaries(old.replace('second','manual')).includes('manual'))
  const legacy='<!--AI-META:{"time":1}-->\n'+title+'\n'+L.sourceLine()+'\n\nold answer\n\n'+manual
  assert.equal(L.stripAiSummaries(legacy),legacy)
  db.exec("INSERT INTO ai_chats(articleId) VALUES(1),(2); INSERT INTO ai_messages(chatId,kind,content) VALUES(1,'summary','old answer'),(2,'summary','other')")
  const history=await b.previousAiSummaries(1)
  assert.deepEqual(history,['old answer'])
  assert.equal(L.stripAiSummaries(legacy,history),manual)
})

test('AI streaming dialog uses the atomic append for summaries and follow-ups',async t=>{
  const {b,notes}=persistedNotePanel(t)
  const src=source('components/AiStreamDialog')
  const D=load('class Dialog{'+src.slice(src.indexOf('  private async appendToNote('),src.indexOf('  build()'))+'}',
    {DBHelper:b,LlmService:{noteBlock:(h,body)=>h+' '+body},hilog,TAG:'',DOMAIN:0},'Dialog')
  const d=Object.assign(new D(),{articleId:1})
  await b.insertNote(1,'my text')
  await Promise.all([d.appendToNote('summary','one'),d.appendToNote('question','two')])
  assert.equal(notes()[0].content,'my text\n\nsummary one\n\nquestion two')
  b.appendToItemNote=async()=>{throw new Error('busy')}
  assert.equal(await d.appendToNote('a','b'),false)
  assert.match(d.errorMsg,/busy/)
})

test('note rendering hides AI bookkeeping outside code and keeps manual headings and hashtags',()=>{
  const md=source('utils/MarkdownLite')
  const parse=load(md.slice(0,md.indexOf('@Component')),{},'parseBlocks')
  const meta='<!--AI-META:{"time":1,"length":20,"digest":"abc"}-->'
  const blocks=parse(['intro',meta,'## AI result','#### Details','#tag','~~~','```',meta,'```'].join('\n'))
  assert.deepEqual(blocks.flatMap(b=>b.lines),['intro','AI result','#### Details','#tag','~~~',meta])
  assert.equal(blocks.at(-1).kind,'code')
})

test('RSS replacement survives old snapshots, reaches a peer and allows explicit resubscription',async t=>{
  const source=rssReplica(t),peer=rssReplica(t)
  for(const f of [source,peer]){
    f.b.queryAllFeeds=async()=>f.db.prepare('SELECT * FROM rss_feeds ORDER BY id').all()
  }
  const old=(await source.b.queryAllFeeds())[0]
  const changed={...old,url:'new-url'}
  await source.b.updateFeed(changed)
  await source.b.commitArchiveSubscriptions([{...old}],[],[])
  assert.deepEqual((await source.b.queryAllFeeds()).map(f=>f.url),['new-url'])
  const revisions=await source.b.queryRetiredFeeds()
  await peer.b.commitArchiveSubscriptions([changed],[],[],new Map(),revisions)
  assert.deepEqual((await peer.b.queryAllFeeds()).map(f=>f.url),['new-url'])
  assert.equal(peer.db.prepare('SELECT count(*) n FROM rss_articles').get().n,0)
  await peer.b.insertFeed({...old})
  await peer.b.commitArchiveSubscriptions([changed],[],[],new Map(),revisions)
  assert.deepEqual((await peer.b.queryAllFeeds()).map(f=>f.url),['new-url','feed'])
})

test('RSS refresh drops details of a retired article only, preserving a valid off-page selection',async t=>{
  const {db,DBHelper:b,page}=fixture(t)
  db.exec("INSERT INTO rss_feeds(url,title) VALUES('old','feed'); INSERT INTO rss_articles(feedId,guid,title) VALUES(1,'old-guid','old-title')")
  Object.assign(page,{selectedFeedId:1,activeTabType:'feed',tabRestored:true,selectedArticleId:1,
    selectedArticle:{id:1,feedId:1,title:'old-title'},articles:[{id:1}],rssLoadToken:1,articleReadTimerId:-1})
  b.queryArticleById=id=>db.prepare('SELECT * FROM rss_articles WHERE id=?').get(id)??null
  b.queryArticlesByFeedIdPage=()=>[]
  await page.loadArticles(1)
  assert.equal(page.selectedArticleId,1)
  const feed=db.prepare('SELECT * FROM rss_feeds WHERE id=1').get()
  await b.updateFeed({...feed,url:'new'})
  await page.loadArticles(1)
  assert.equal(page.selectedArticleId,0)
  assert.notEqual(page.selectedArticle.title,'old-title')
})

test('late note writers may not change a trashed article or publish sync events',async t=>{
  const {db,b,notes}=persistedNotePanel(t)
  await b.insertNote(1,'original')
  db.exec('DELETE FROM cloud_sync_events;UPDATE local_articles SET deletedAt=50,dateModified=40 WHERE id=1')
  await assert.rejects(b.appendToItemNote(1,'late reply'))
  await assert.rejects(b.updateNote({...notes()[0],content:'stale edit'}))
  assert.deepEqual(notes().map(n=>n.content),['original'])
  assert.equal(db.prepare('SELECT dateModified FROM local_articles WHERE id=1').get().dateModified,40)
  assert.equal(db.prepare('SELECT count(*) n FROM cloud_sync_events').get().n,0)
})

test('an unrelated paragraph or generated summary must not suppress an independent note',()=>{
  const svc=load(source('services/LibraryTransferService').replace(/^import [\s\S]*? from '[^'\r\n]+'\s*$/gm,''),{},'LibraryTransferService')
  for(const body of ['intro\n\nTODO\n\nmore','<!--AI-META:{}-->\n## AI\n\nTODO']){
    assert.equal(svc.hasNote([{content:body}],'TODO'),false)
  }
})

test('whitespace-bearing merged note replays once and deletion crosses devices without discarding newer edits',async t=>{
  const a=persistedNotePanel(t),b=persistedNotePanel(t),c=persistedNotePanel(t)
  await a.b.insertNote(1,'other',1,100)
  for(let pass=0;pass<3;pass++){
    if(!a.b.isRetiredNote(' who ',5,await a.b.queryNoteRevisions(1))) await a.b.insertNote(1,' who ',1,5)
    await a.switchTo(1);await a.switchTo(2)
  }
  assert.deepEqual(a.notes().map(n=>n.content),['other\n\n who '])
  const merged=a.notes()[0]
  await b.b.insertNote(1,merged.content,merged.dateAdded,merged.dateModified)
  await c.b.insertNote(1,merged.content,merged.dateAdded,merged.dateModified+1)
  await a.b.deleteNote(merged.id,true,1,merged.content)
  const history=await a.b.queryNoteRevisions(1)
  assert.equal(a.b.isRetiredNote(merged.content,merged.dateModified,history),true)
  for(const f of [b,c])await f.b.commitArchiveSubscriptions([],[],[],new Map([[1,history]]))
  assert.equal(b.notes().length,0)
  assert.equal(c.notes().length,1)
  assert.deepEqual(await b.b.queryNoteRevisions(1),history)
})

test('revision changes roll back on a failed note delete or corrupt incoming archive',async t=>{
  const {db,b,notes}=persistedNotePanel(t)
  const id=await b.insertNote(1,'preserved')
  await assert.rejects(b.deleteNote(id,true,1,'stale'),/changed/)
  assert.deepEqual(await b.queryNoteRevisions(1),[])
  await assert.rejects(b.commitArchiveSubscriptions([],[],[],new Map([[1,[{digest:'invalid',through:10}]]])))
  assert.deepEqual(await b.queryNoteRevisions(1),[])
  assert.equal(notes()[0].content,'preserved')
})

test('archive replay retains a re-created note even with the same text and a previous deletion',async t=>{
  const a=persistedNotePanel(t),b=persistedNotePanel(t)
  for(const f of [a,b])await f.b.insertNote(1,'same',10,20)
  await a.b.deleteNote(a.notes()[0].id,true,1,'same')
  await a.b.insertNote(1,'same',30,40)
  const svc=load(source('services/LibraryTransferService').replace(/^import [\s\S]*? from '[^'\r\n]+'\s*$/gm,''),
    {DBHelper:b.b,Note:class {}},'LibraryTransferService')
  const replay=async record=>{
    const session={noteRevisions:new Map(),noteUpdates:new Map(),createdWrites:new Map(),insertedNoteOwners:new Set()}
    await svc.importItemRelations(record,1,new Map(),null,session)
    await b.b.commitArchiveSubscriptions([],[],[],session.noteRevisions,[],new Map(),new Map(),session.noteUpdates)
  }
  const archive={notes:a.notes(),noteRevisions:await a.b.queryNoteRevisions(1)}
  await replay(archive)
  assert.deepEqual(b.notes().map(n=>n.dateModified),[40])
  await replay(archive)
  assert.deepEqual(b.notes().map(n=>n.dateModified),[40])
  await b.b.deleteNote(b.notes()[0].id,true,1,'same')
  await replay(archive)
  await replay({notes:[{content:'same'}]})
  assert.equal(b.notes().length,0)
  await b.b.insertNote(1,'intro\n\nTODO\n\nmore',10,30)
  await replay({notes:[{content:'TODO',dateModified:10}]})
  assert.deepEqual(b.notes().map(n=>n.content),['intro\n\nTODO\n\nmore','TODO'])
})

test('identical text retains the newest clock against a third replica and projects deletes before publication',async t=>{
  const a=persistedNotePanel(t),b=persistedNotePanel(t),c=persistedNotePanel(t)
  const id=await b.b.insertNote(1,'same',10,20)
  const old=await a.b.insertNote(1,'same',1,10)
  await a.b.deleteNote(old,true,1,'same')
  await a.b.insertNote(1,'same',30,40)
  let mirror,ok=true
  const {svc,Execution}=load(source('services/LibraryTransferService').replace(/^import [\s\S]*? from '[^'\r\n]+'\s*$/gm,''),
    {DBHelper:b.b,Note:class {},StorageService:{isExternalStorage:()=>false,syncLibraryStructure:async(_,project)=>{
      const rows=await b.b.queryNotesByArticleId(1)
      mirror=project?project(1,rows):rows
      return ok
    }},ServiceMsg:{format:k=>k}},'({svc:LibraryTransferService,Execution:ImportExecutionState})')
  const replay=async f=>{
    const x=new Execution()
    await svc.importItemRelations({notes:f.notes(),noteRevisions:await f.b.queryNoteRevisions(1)},1,new Map(),null,x.session)
    return svc.finalizeImportExecution(x,{})
  }
  ok=false
  assert.equal((await replay(a)).success,false)
  assert.equal(b.notes()[0].dateModified,20)
  ok=true
  assert.equal((await replay(a)).success,true)
  assert.deepEqual(b.notes().map(n=>[n.id,n.dateModified]),[[id,40]])
  assert.equal(mirror[0].dateModified,40)
  await c.b.deleteNote(await c.b.insertNote(1,'same',10,20),true,1,'same')
  await replay(c)
  assert.equal(b.notes()[0].dateModified,40)
  await a.b.deleteNote(a.notes()[0].id,true,1,'same')
  assert.equal((await replay(a)).success,true)
  assert.equal(mirror.length,0)
  assert.equal(b.notes().length,0)
})

test('silent archive writes and note deletions must not mutate a trashed parent',async t=>{
  const {b,db,notes}=persistedNotePanel(t)
  await b.insertNote(1,'existing',1,2,'item',false)
  db.exec('UPDATE local_articles SET deletedAt=80 WHERE id=1')
  await assert.rejects(b.insertNote(1,'late',1,10,'item',false),/Missing parent/)
  await assert.rejects(b.commitArchiveSubscriptions([],[],[],new Map([[1,[{digest:b.noteDigest('existing'),through:2}]]])),/Missing parent/)
  assert.deepEqual(notes().map(n=>n.content),['existing'])
  assert.equal(db.prepare('SELECT COUNT(*) n FROM cloud_sync_events').get().n,0)
})

test('re-subscribing rejects prior generation settings and pending reads but accepts the current generation',async t=>{
  const {db,b}=rssReplica(t)
  b.queryAllFeeds=async()=>db.prepare('SELECT * FROM rss_feeds ORDER BY id').all()
  const old=(await b.queryAllFeeds())[0]
  await b.deleteFeed(old.id)
  await b.insertFeed({...old,title:'fresh',readRetentionDays:30})
  const state={feedUrl:'feed',addedKeys:['x'],removedKeys:[],addedAt:[10]}
  for(const history of [[],[{url:'feed',active:true,changedAt:10}]]){
    await b.commitArchiveSubscriptions([{...old,title:'old',readRetentionDays:1}],[],[state],new Map(),history)
    assert.deepEqual((await b.queryAllFeeds()).map(f=>[f.title,f.readRetentionDays]),[['fresh',30]])
    assert.equal(db.prepare('select count(*) n from rss_pending_reads').get().n,0)
  }
  const current=await b.queryRetiredFeeds()
  assert.ok(current[0].resetAt>0)
  await b.commitArchiveSubscriptions([{...old,title:'current'}],[],[
    {...state,addedAt:[current[0].changedAt]}],new Map(),current)
  assert.equal((await b.queryAllFeeds())[0].title,'current')
  assert.equal(db.prepare('select count(*) n from rss_pending_reads').get().n,1)
})

test('independent active RSS subscriptions exchange recent reads without replacing newer settings',async t=>{
  const a=rssReplica(t),b=rssReplica(t)
  for(const f of [a,b]) f.b.queryAllFeeds=async()=>f.db.prepare('SELECT * FROM rss_feeds').all()
  a.db.exec("INSERT INTO feed_revisions VALUES ('feed',100,1,0);UPDATE rss_feeds SET title='older'")
  b.db.exec("INSERT INTO feed_revisions VALUES ('feed',200,1,0);UPDATE rss_feeds SET title='current'")
  await a.b.updateArticleReadStatus(1,true)
  const reads=await a.publish()
  const replay=async state=>b.b.commitArchiveSubscriptions(await a.b.queryAllFeeds(),[],[state],
    new Map(),await a.b.queryRetiredFeeds())
  await replay(reads)
  assert.equal(b.row().isRead,1)
  await a.b.updateArticleReadStatus(1,false)
  await replay(await a.publish())
  await replay(reads)
  assert.equal(b.row().isRead,0)
  assert.equal((await b.b.queryAllFeeds())[0].title,'current')
  // A read timestamp alone cannot bring back a retired subscription's choices.
  b.db.exec("UPDATE feed_revisions SET resetAt=150")
  await replay({...reads,addedAt:[Date.now()+500]})
  assert.equal(b.row().isRead,0)
})

test('a new subscription protects its initial settings from older edits without blocking newer edits',async t=>{
  const a=rssReplica(t),b=rssReplica(t)
  for(const f of [a,b]) f.b.queryAllFeeds=async()=>f.db.prepare('SELECT * FROM rss_feeds').all()
  const old=(await a.b.queryAllFeeds())[0]
  a.db.exec("INSERT INTO feed_revisions VALUES('feed',100,1,0);UPDATE rss_feeds SET title='early',settingsAt=200,readRetentionDays=1")
  b.db.exec('DELETE FROM rss_feeds')
  await b.b.insertFeed({...old,title:'later',readRetentionDays:36})
  const registration=(await b.b.queryRetiredFeeds())[0].changedAt
  const current=(await b.b.queryAllFeeds())[0]
  assert.equal(current.settingsAt,registration)
  const earlier=(await a.b.queryAllFeeds())[0]
  const replay=async row=>b.b.commitArchiveSubscriptions([row],[],[],new Map(),await a.b.queryRetiredFeeds())
  await replay(earlier)
  await a.b.commitArchiveSubscriptions([current],[],[],new Map(),await b.b.queryRetiredFeeds())
  for(const f of [a,b]){
    const row=(await f.b.queryAllFeeds())[0]
    assert.deepEqual([row.title,row.readRetentionDays],['later',36])
  }
  // Upgraded feeds may have an existing registration but no explicit edit clock.
  b.db.exec('UPDATE rss_feeds SET settingsAt=0')
  await b.b.commitArchiveSubscriptions([earlier],[],[],new Map(),[{url:'feed',active:true,changedAt:100}])
  assert.equal((await b.b.queryAllFeeds())[0].title,'later')
  await replay({...earlier,title:'latest',settingsAt:registration+1})
  assert.equal((await b.b.queryAllFeeds())[0].title,'latest')
})

test('same URL edits survive stale RSS snapshots without re-registering or suppressing reads',async t=>{
  const a=rssReplica(t),b=rssReplica(t)
  for(const f of [a,b]){
    f.b.queryAllFeeds=async()=>f.db.prepare('SELECT * FROM rss_feeds').all()
    f.db.exec("INSERT INTO feed_revisions VALUES ('feed',100,1,0)")
  }
  const before=(await a.b.queryAllFeeds())[0]
  const rev=await a.b.queryRetiredFeeds()
  const edited={...before,title:'edited',readRetentionDays:42,refreshIntervalMinutes:120}
  await a.b.updateFeed(edited)
  const first=(await a.b.queryAllFeeds())[0]
  await a.b.updateFeed({...edited,title:'last'})
  await b.b.updateArticleReadStatus(1,true)
  for(const old of [first,before]){
    await a.b.commitArchiveSubscriptions([old],[],[await b.publish()],new Map(),rev)
    const latest=(await a.b.queryAllFeeds())[0]
    assert.deepEqual([latest.title,latest.readRetentionDays,latest.refreshIntervalMinutes],['last',42,120])
    assert.ok(latest.settingsAt>first.settingsAt)
    assert.deepEqual(await a.b.queryRetiredFeeds(),rev)
    assert.equal(a.row().isRead,1)
    await b.b.commitArchiveSubscriptions([latest],[],[],new Map(),rev)
    assert.equal((await b.b.queryAllFeeds())[0].title,'last')
  }
  await a.b.commitArchiveSubscriptions([],[],[],new Map(),[{url:'feed',active:false,changedAt:150}])
  assert.equal((await a.b.queryAllFeeds()).length,0)
})

test('settings clock migration is idempotent and older active peers still relay unsubscribe barriers',async t=>{
  const {db,b,row}=rssReplica(t)
  b.queryAllFeeds=async()=>db.prepare('SELECT * FROM rss_feeds').all()
  db.exec("ALTER TABLE rss_feeds DROP COLUMN settingsAt; INSERT INTO feed_revisions VALUES('feed',300,1,0)")
  db.exec("CREATE TABLE websites(id INTEGER);CREATE TABLE collections(id INTEGER)")
  await b.migrateFeedColumns()
  assert.equal((await b.queryAllFeeds())[0].settingsAt,0)
  await b.updateFeed({...((await b.queryAllFeeds())[0]),title:'mine'})
  await b.migrateFeedColumns()
  const edit=(await b.queryAllFeeds())[0].settingsAt
  assert.ok(edit>0)
  const replay=(time,reset,stamp)=>b.commitArchiveSubscriptions([],[],[
    {feedUrl:'feed',addedKeys:['a'],removedKeys:[],addedAt:[stamp]}],new Map(),
    [{url:'feed',active:true,changedAt:time,resetAt:reset}])
  await replay(200,150,100)
  assert.equal(row().isRead,0)
  assert.deepEqual(await b.queryRetiredFeeds(),[{url:'feed',changedAt:300,active:true,resetAt:150}])
  await replay(120,0,400)
  assert.equal(row().isRead,0)
  await replay(200,150,401)
  assert.equal(row().isRead,1)
  assert.equal((await b.queryAllFeeds())[0].settingsAt,edit)
})

test('a delayed initial load cannot overwrite a renamed title on the same feed',async t=>{
  const {page,DBHelper:b}=fixture(t)
  Object.assign(page,{activeTabType:'feed',selectedFeedId:1,feedDataVersion:1,feedViewToken:1,
    tabRestored:true,rssLoadToken:1})
  let release
  b.queryAllFeeds=()=>new Promise(resolve=>release=resolve)
  b.queryArticlesByFeedIdPage=async()=>[{id:20}]
  const pending=page.loadFeedData(1)
  page.feedDataVersion=2
  b.queryAllFeeds=async()=>[{id:1,title:'Edited'}]
  page.onFeedDataVersionChanged()
  await new Promise(resolve=>setImmediate(resolve))
  assert.equal(page.selectedFeedTitle,'Edited')
  release([{id:1,title:'Before'}])
  await pending
  assert.equal(page.selectedFeedTitle,'Edited')
  assert.equal(page.isLoadingArticles,false)
})

test('renaming an empty feed during the initial title or article query still performs one network refresh',async t=>{
  for(const stage of ['title','articles']){
    const {page,DBHelper:b}=fixture(t)
    Object.assign(page,{activeTabType:'feed',selectedFeedId:1,feedDataVersion:1,feedViewToken:1,
      tabRestored:true,rssLoadToken:1,articles:[]})
    let release,count=0
    page.refreshCurrentFeed=async()=>{count++}
    b.queryAllFeeds=async()=>[{id:1,title:'Before'}]
    b.queryArticlesByFeedIdPage=async()=>[]
    b[stage==='title'?'queryAllFeeds':'queryArticlesByFeedIdPage']=()=>new Promise(resolve=>release=resolve)
    const pending=page.loadFeedData(1)
    await new Promise(resolve=>setImmediate(resolve))
    page.feedDataVersion++
    b.queryAllFeeds=async()=>[{id:1,title:'Edited'}]
    b.queryArticlesByFeedIdPage=async()=>[]
    page.onFeedDataVersionChanged()
    release(stage==='title'?[{id:1,title:'Before'}]:[])
    await pending
    await new Promise(resolve=>setImmediate(resolve))
    assert.equal(page.selectedFeedTitle,'Edited')
    assert.equal(page.isLoadingArticles,false)
    assert.equal(count,1)
  }
})

test('feed title refresh honors the selection and ignores late results of prior edits',async t=>{
  const {page,DBHelper:b}=fixture(t)
  Object.assign(page,{selectedFeedId:1,activeTabType:'feed',selectedFeedTitle:'old',feedDataVersion:2})
  let release
  b.queryAllFeeds=()=>new Promise(r=>release=r)
  const late=page.refreshFeedTitle(1,2)
  page.feedDataVersion=3
  b.queryAllFeeds=async()=>[{id:1,title:'current'}]
  await page.refreshFeedTitle(1,3)
  release([{id:1,title:'previous'}])
  await late
  assert.equal(page.selectedFeedTitle,'current')
  page.selectedFeedId=2
  b.queryAllFeeds=async()=>[{id:1,title:'stale'}]
  await page.refreshFeedTitle(1,3)
  assert.equal(page.selectedFeedTitle,'current')
})

test('a peer that missed an unsubscribe cannot re-export old reads after seeing the new subscription',async t=>{
  const a=rssReplica(t),b=rssReplica(t)
  for(const f of [a,b]) f.b.queryAllFeeds=async()=>f.db.prepare('SELECT * FROM rss_feeds').all()
  const old=(await a.b.queryAllFeeds())[0]
  await a.b.deleteFeed(old.id)
  await a.b.insertFeed({...old,title:'fresh'})
  const revisions=await a.b.queryRetiredFeeds()
  const recent=revisions[0].changedAt+10
  b.db.exec("UPDATE rss_articles SET readModifiedAt=10,isRead=1;INSERT INTO rss_pending_reads VALUES(1,'stale',1,10)")
  b.db.prepare("UPDATE rss_articles SET readModifiedAt=? WHERE guid='untouched'").run(recent)
  const replay=()=>b.b.commitArchiveSubscriptions(awaitedFeeds,[],[
    {feedUrl:'feed',addedKeys:['stale','a'],removedKeys:[],addedAt:[10,11]}],new Map(),revisions)
  const awaitedFeeds=await a.b.queryAllFeeds()
  await replay()
  await replay()
  assert.equal(b.row().isRead,0)
  assert.equal(b.db.prepare('SELECT COUNT(*) n FROM rss_pending_reads').get().n,0)
  assert.deepEqual((await b.publish()).addedKeys,['untouched'])
  assert.deepEqual(await b.b.queryRetiredFeeds(),revisions)
})

test('upgrading a previous feed revision table preserves active and deleted URLs on repeated launch',async t=>{
  const {db,DBHelper:b}=fixture(t)
  db.exec("DROP TRIGGER rss_apply_pending_read_v2; DROP TRIGGER rss_apply_promoted_guid; ALTER TABLE feed_revisions DROP COLUMN resetAt;INSERT INTO feed_revisions VALUES('retired',42,0),('active',55,1)")
  const ddl=source('model/DBHelper').match(/'(ALTER TABLE feed_revisions ADD COLUMN resetAt [^']+)'/)[1]
  assert.equal(await b.addColumnIfMissing('feed_revisions','resetAt',ddl),true)
  assert.equal(await b.addColumnIfMissing('feed_revisions','resetAt',ddl),false)
  assert.deepEqual(await b.queryRetiredFeeds(),[
    {url:'active',changedAt:55,active:true,resetAt:0},{url:'retired',changedAt:42,active:false,resetAt:0}
  ])
  await b.stampFeedUnlocked('retired',true)
  assert.equal((await b.queryRetiredFeeds())[1].resetAt,42)
})

test('editing a subscription passes the title actually committed to the tab callback',async t=>{
  const {db,b}=rssReplica(t)
  b.queryAllFeeds=async()=>db.prepare('SELECT * FROM rss_feeds').all()
  const src=source('components/EditFeedDialog')
  const View=load('class View {\n'+src.slice(src.indexOf('  private async confirmSave()'),src.indexOf('\n}',src.indexOf('  private async confirmSave()')))+'\n}',{DBHelper:b},'View')
  const events=[]
  const view=Object.assign(new View(),{getFeedId:()=>1,nameInput:'  Edited  ',urlInput:'feed',
    unreadRetentionDays:30,readRetentionDays:3,refreshIntervalMinutes:60,
    controller:{close:()=>events.push('closed')},
    onFeedUpdated:(id,title)=>events.push([id,title,db.prepare('SELECT title FROM rss_feeds WHERE id=?').get(id).title])})
  await view.confirmSave()
  assert.deepEqual(events,[[1,'Edited','Edited'],'closed'])
})

test('concurrent note removal aborts the projected commit and restores the directory from current rows', async t => {
  const {b,notes} = persistedNotePanel(t)
  const id = await b.insertNote(1,'same',10,20)
  let mirror
  const storage = {isExternalStorage:()=>false, syncLibraryStructure:async (_,project) => {
    const rows = await b.queryNotesByArticleId(1)
    mirror = project ? project(1,rows) : rows
    if (project) {
      assert.equal(mirror[0].dateModified,40)
      await b.deleteNote(id,true,1,'same')
    }
    return true
  }}
  const {svc,Exec} = load(source('services/LibraryTransferService').replace(/^import [\s\S]*? from '[^'\r\n]+'\s*$/gm,''),
    {DBHelper:b,Note:class {},StorageService:storage,ServiceMsg:{format:k=>k}},
    '({svc:LibraryTransferService,Exec:ImportExecutionState})')
  const x = new Exec()
  await svc.importItemRelations({notes:[{content:'same',dateAdded:30,dateModified:40}],
    noteRevisions:[{digest:b.noteDigest('same'),through:10}]},1,new Map(),null,x.session)
  await assert.rejects(svc.finalizeImportExecution(x,{}), /Note changed during import/)
  assert.ok(await svc.rollbackImportSession(x.session,{}))
  assert.deepEqual(notes(),[])
  assert.deepEqual(mirror,[])
  assert.deepEqual((await b.queryNoteRevisions(1)).map(r=>r.through),[20])
})

test('a missing or truncated PDF cannot retain removed notes in managed metadata', async t => {
  for (const size of [null,50,100,234]) {
    const {b,notes} = persistedNotePanel(t)
    await b.insertNote(1,'removed',10,20)
    const files = new Map([['/mock/old',notes().map(n=>n.content)],['/mock/foreign',['unrelated']]])
    const attachment = {id:'abcdefab',itemId:1,fileName:'x.pdf',isPrimary:true,fileSize:320}
    let dirs = []
    Object.assign(b,{
      queryAllCollections:()=>[],queryLiteratureItemsKeysetPage:(before,last)=>!last?[{id:1,dateAdded:10}]:[],
      queryAttachmentsByItemIds:()=>new Map([[1,[attachment]]]),queryCollectionIdsByArticleIds:()=>new Map(),
      queryTagsByArticleIds:()=>new Map(),queryNotesByArticleIds:async()=>new Map([[1,await b.queryNotesByArticleId(1)]]),
      queryTrashedLiteratureItemsPage:()=>[],queryAllAttachmentsAfterId:id=>!id?[attachment]:[],
      replaceExternalManagedPaths:(root,collections,items)=>dirs=items,
      queryExternalManagedPathsSync:(_,kind)=>kind==='item'?dirs:[]
    })
    const env = {DBHelper:b,fs:{accessSync:()=>false,statSync:()=>({size}),readTextSync:()=>JSON.stringify({
      item:{id:1},attachments:[],notes:[{content:'removed'}]})},hilog,
      PreferencesUtil:{getStorageUri:()=>'/mock',getExternalViewRoot:()=>'/mock',setExternalManagedPathsAndWait:noop},
      ServiceMsg:{format:k=>k}}
    const st = load(source('services/StorageService'),env,'StorageService')
    Object.assign(st,{isExternalStorage:()=>true,normalizeFolderUri:v=>v,externalPermissionHealthy:true,
      getActiveRootPath:()=>'/mock',buildCollectionPathIndex:()=>new Map(),
      getManagedItemDirectories:()=>['old','foreign'],getManagedCollectionDirectories:()=>[],
      readManagedDirectoryItemId:(_,path)=>path==='old'?1:2,
      managedDirectoryBelongsToItem:(_,path,id)=>path==='old'&&id===1,
      getItemFolderName:()=>'old',resolveAttachmentPath:()=>size===null?'':'/mock/x.pdf',
      writeMetadataFile:(path,a,x,y,z,t,n)=>{files.set(path,n.map(r=>r.content));return true},
      publishMetadata:(path,raw)=>{
        const marker=JSON.parse(raw)
        assert.deepEqual(marker.attachments,[])
        files.set(path,marker.notes.map(r=>r.content))
        return true
      },
      removeDirectoryTree:()=>true,cleanupManagedExternalView:()=>true})
    const {svc,Exec} = load(source('services/LibraryTransferService').replace(/^import [\s\S]*? from '[^'\r\n]+'\s*$/gm,''),
      {...env,StorageService:st,Note:class {}},'({svc:LibraryTransferService,Exec:ImportExecutionState})')
    const x = new Exec()
    await svc.importItemRelations({notes:[],noteRevisions:[{digest:b.noteDigest('removed'),through:20}]},
      1,new Map(),null,x.session)
    const result = await svc.finalizeImportExecution(x,{filesDir:'/private'})
    assert.ok(result.success,result.message)
    assert.deepEqual(notes(),[])
    assert.deepEqual(files.get('/mock/old'),[])
    assert.deepEqual(files.get('/mock/foreign'),['unrelated'])
    assert.equal(attachment.fileSize,320)
    assert.deepEqual(dirs,['old','foreign'])
  }
})

test('removing a sibling after note projection protects the concurrent edit and republishes current rows', async t => {
  const {b,notes} = persistedNotePanel(t)
  await b.insertNote(1,'same',10,20)
  const other = await b.insertNote(1,'other',10,15)
  let mirror
  const storage = {isExternalStorage:()=>false, syncLibraryStructure:async (_,project) => {
    const rows = await b.queryNotesByArticleId(1)
    mirror = project ? project(1,rows) : rows
    if (project) {
      assert.deepEqual(mirror.map(n=>n.dateModified),[40,15])
      await b.deleteNote(other,true,1,'other')
    }
    return true
  }}
  const {svc,Exec} = load(source('services/LibraryTransferService').replace(/^import [\s\S]*? from '[^'\r\n]+'\s*$/gm,''),
    {DBHelper:b,Note:class {},StorageService:storage,ServiceMsg:{format:k=>k}},
    '({svc:LibraryTransferService,Exec:ImportExecutionState})')
  const x = new Exec()
  await svc.importItemRelations({notes:[{content:'same',dateAdded:30,dateModified:40}]},1,new Map(),null,x.session)
  await assert.rejects(svc.finalizeImportExecution(x,{}), /Note changed during import/)
  assert.ok(await svc.rollbackImportSession(x.session,{}))
  for (const list of [notes(),mirror]) assert.deepEqual(list.map(n=>[n.content,n.dateModified]),[['same',20]])
})

function memoryMetadataFiles(fault) {
  const docs = new Map()
  const fs = {OpenMode:{WRITE_ONLY:1,CREATE:2,NOFOLLOW:4},accessSync:p=>docs.has(p),statSync:p=>{
      if(!docs.has(p))throw Object.assign(Error('missing'),{code:13900002})
      return {size:docs.get(p).length}
    },
    lstatSync:p=>({isSymbolicLink:()=>false,isDirectory:()=>!docs.has(p),isFile:()=>docs.has(p)}),
    readTextSync:p=>docs.get(p),unlinkSync:p=>docs.delete(p),openSync:p=>{
      if(fault==='open')throw Error('not writable')
      return {fd:p}
    },writeSync:(fd,data)=>docs.set(fd,fault==='short'?data.slice(0,3):data),closeSync:noop,
    renameSync:(src,dst)=>{
      if(fault==='busy')throw Error('busy')
      docs.set(dst,docs.get(src))
      docs.delete(src)
    }}
  return {fs,docs}
}

test('open failure, partial writes and busy replacement retain the last complete metadata marker',()=>{
  for (const kind of ['open','short','busy','ok']) {
    const {fs,docs}=memoryMetadataFiles(kind)
    const st=load(source('services/StorageService'),{fs,hilog},'StorageService')
    const path='/managed/metadata.json'
    docs.set(path,'{"item":{"id":1}}')
    const next='{"item":{"id":1},"notes":[]}'
    assert.equal(st.publishMetadata('/managed',next),kind==='ok')
    assert.deepEqual([...docs],[[path,kind==='ok'?next:'{"item":{"id":1}}']])
    assert.equal(st.readManagedDirectoryItemId('','managed'),1)
  }
})

for(const missing of [true,false]){
test('a busy old folder cannot retain deleted notes, unrelated PDF missing: '+missing,async t=>{
  const {b,notes}=persistedNotePanel(t)
  await b.insertNote(1,'removed',10,20)
  const {fs,docs}=memoryMetadataFiles('ok')
  const old='/mock/old/one/metadata.json'
  docs.set(old,JSON.stringify({item:{id:1},notes:notes()}))
  docs.set('/mock/old/two/metadata.json',JSON.stringify({item:{id:2},notes:[]}))
  let items=['old/one','old/two'], cleanup=[]
  b.store.querySqlSync=b.store.querySql
  b.store.batchInsert=(table,rows)=>rows.forEach(row=>b.store.insert(table,row))
  const replace=b.replaceExternalManagedPaths
  await replace('/mock',[],items,new Map([['old/one',1],['old/two',2]]))
  const attachment={id:'abcdefab',itemId:2,fileName:'x.pdf',isPrimary:true,fileSize:320}
  Object.assign(b,{
    queryAllCollections:()=>[],queryLiteratureItemsKeysetPage:(_,last)=>!last?[{id:1,dateAdded:10},{id:2,dateAdded:9}]:[],
    queryAttachmentsByItemIds:()=>missing?new Map([[2,[attachment]]]):new Map(),queryCollectionIdsByArticleIds:()=>new Map(),
    queryTagsByArticleIds:()=>new Map(),queryNotesByArticleIds:async()=>new Map([[1,await b.queryNotesByArticleId(1)]]),
    queryTrashedLiteratureItemsPage:()=>[],queryAllAttachmentsAfterId:id=>!id?[attachment]:[],
    replaceExternalManagedPaths:async(...args)=>{await replace(...args);items=args[2]}
  })
  const env={DBHelper:b,fs,hilog,LiteratureItem:class {},
    PreferencesUtil:{getStorageUri:()=>'/mock',getExternalViewRoot:()=>'/mock',setExternalManagedPathsAndWait:noop},
    ServiceMsg:{format:k=>k}}
  const restart=()=>Object.assign(load(source('services/StorageService'),env,'StorageService'),
    {isExternalStorage:()=>true,normalizeFolderUri:v=>v,externalPermissionHealthy:true,
    getActiveRootPath:()=>'/mock',buildCollectionPathIndex:()=>new Map(),ensureDirectory:()=>true,
    getManagedCollectionDirectories:()=>[],
    getItemFolderName:i=>i.id===1?'one':'two',resolveAttachmentPath:()=>'/mock/x.pdf',
    removeDirectoryTree:()=>true,cleanupManagedExternalView:(_,paths)=>{cleanup=paths;return false}})
  const st=restart()
  const {svc,Exec}=load(source('services/LibraryTransferService').replace(/^import [\s\S]*? from '[^'\r\n]+'\s*$/gm,''),
    {...env,StorageService:st,Note:class {}},'({svc:LibraryTransferService,Exec:ImportExecutionState})')
  const x=new Exec()
  await svc.importItemRelations({notes:[],noteRevisions:[{digest:b.noteDigest('removed'),through:20}]},
    1,new Map(),null,x.session)
  const result=await svc.finalizeImportExecution(x,{filesDir:'/private'})
  assert.ok(result.success,result.message)
  assert.deepEqual(notes(),[])
  assert.deepEqual(JSON.parse(docs.get(old)).notes,[])
  assert.deepEqual(cleanup,missing?['old/one']:['old/one','old/two'])
  assert.equal(items.includes('old/two'),missing)
  assert.ok(!items.includes('old/one'))
  assert.ok(b.queryExternalManagedPathsSync('/mock','retired',1).includes('old/one'))
  const rename=fs.renameSync
  fs.renameSync=(src,dst)=>{if(dst===old)throw Error('locked');rename(src,dst)}
  assert.ok(await st.syncLibraryStructure({filesDir:'/private'}))
  assert.ok(cleanup.includes('old/one'),'unchanged notes require no rewrite')
  await b.insertNote(1,'recovered',50,60)
  assert.ok(await st.syncLibraryStructure({filesDir:'/private'}))
  assert.ok(!cleanup.includes('old/one'))
  assert.deepEqual(JSON.parse(docs.get(old)).notes,[])
  fs.renameSync=rename
  const fresh=restart()
  assert.ok(await fresh.syncLibraryStructure({filesDir:'/private'}))
  assert.deepEqual(JSON.parse(docs.get(old)).notes.map(n=>n.content),['recovered'])
  docs.set(old,JSON.stringify({item:{id:2},notes:['foreign']}))
  assert.ok(await fresh.syncLibraryStructure({filesDir:'/private'}))
  assert.deepEqual(JSON.parse(docs.get(old)).notes,['foreign'])
  assert.ok(!cleanup.includes('old/one'))
  assert.ok(!b.queryExternalManagedPathsSync('/mock','retired').includes('old/one'))
})
}

for(const owner of [0,1,99])test('external publication leaves unclaimed same-name PDFs intact, marker owner '+owner,async t=>{
  const {b}=persistedNotePanel(t)
  b.store.querySqlSync=b.store.querySql
  b.store.batchInsert=(table,rows)=>rows.forEach(row=>b.store.insert(table,row))
  const {fs,docs}=memoryMetadataFiles('ok')
  const row={id:'abcdefab',itemId:1,fileName:'main.pdf',isPrimary:true,fileSize:320,relativePath:'Storage/abcdefab/main.pdf'}
  const dir='/mock/未分类/abcdefab',dest=dir+'/main.pdf'
  docs.set(dest,'user'.repeat(80))
  docs.set('/private/source.pdf','file'.repeat(80))
  const marker=JSON.stringify({item:{id:owner},attachments:[],notes:[]})
  if(owner)docs.set(dir+'/metadata.json',marker)
  Object.assign(fs,{copyFile:(p,q)=>docs.set(q,docs.get(p)),
    moveFileSync:(p,q)=>{docs.set(q,docs.get(p));docs.delete(p)}})
  Object.assign(b,{
    queryAllCollections:()=>[],queryLiteratureItemsKeysetPage:(_,last)=>!last?[{id:1,dateAdded:10}]:[],
    queryAttachmentsByItemIds:()=>new Map([[1,[row]]]),queryCollectionIdsByArticleIds:()=>new Map(),
    queryTagsByArticleIds:()=>new Map(),queryNotesByArticleIds:()=>new Map(),
    queryTrashedLiteratureItemsPage:()=>[],queryAllAttachmentsAfterId:id=>!id?[row]:[]
  })
  const env={DBHelper:b,fs,hilog,LiteratureItem:class {},ServiceMsg:{format:k=>k},
    PreferencesUtil:{getStorageUri:()=>'/mock',getExternalViewRoot:()=>'/mock',getExternalItemDirs:()=>[],
      getExternalCollectionDirs:()=>[],setExternalManagedPathsAndWait:noop}}
  const st=load(source('services/StorageService'),env,'StorageService')
  Object.assign(st,{isExternalStorage:()=>true,normalizeFolderUri:v=>v,externalPermissionHealthy:true,
    getActiveRootPath:()=>'/mock',ensureDirectory:()=>true,resolveAttachmentPath:()=>'/private/source.pdf',
    removeDirectoryTree:()=>true,sha256File:p=>require('crypto').createHash('sha256').update(docs.get(p)).digest('hex'),
    filesMatchBySha256:(p,q)=>docs.get(p)===docs.get(q),
    removePrivateAttachmentCopy:()=>true,removeExternalStagingAttachmentCopy:()=>true,removeExternalTrashAttachmentCopy:()=>true})
  for(let i=0;i<2;i++){
    assert.ok(await st.syncLibraryStructure({filesDir:'/private'}))
    assert.equal(docs.get(dest),'user'.repeat(80))
    assert.equal(docs.get(dir+'/metadata.json'),owner?marker:undefined)
    const active=st.findManagedExternalAttachmentPath(row)
    assert.ok(active && active!==dest)
    assert.equal(docs.get(active),'file'.repeat(80))
    assert.equal([...docs.keys()].filter(k=>k.endsWith('/main.pdf')).length,2)
  }
})

test('a foreign marker overrides both a matching hex suffix and the old Storage wrapper',async()=>{
  const {docs,fs}=memoryMetadataFiles('ok')
  const relative='Storage/abcdefab',dir='/mock/'+relative
  fs.accessSync=p=>p===dir||docs.has(p)
  const row={id:'abcdefab',itemId:1,fileName:'main.pdf',fileSize:320,relativePath:relative+'/main.pdf'}
  docs.set(dir+'/metadata.json',JSON.stringify({item:{id:99},attachments:[{...row,itemId:99}]}))
  docs.set(dir+'/main.pdf','user'.repeat(80))
  const st=load(source('services/StorageService'),{fs,hilog,PreferencesUtil:{
    getStorageUri:()=>'/mock',getExternalViewRoot:()=>'/mock'}},'StorageService')
  Object.assign(st,{getManagedItemDirectories:()=>[relative],normalizeFolderUri:v=>v,
    externalPermissionHealthy:true,isExternalStorage:()=>true})
  assert.equal(st.resolveExternalAttachmentPath(row),'')
  assert.equal(st.getBrowsableAttachmentFolderUri(row),'')
  assert.equal(st.resolveAttachmentPathForLocation(row,'external','/mock',{filesDir:'/private'}),'')
  assert.ok(st.externalWrapperCollidesWithManagedItem('/mock','Storage',row))
  assert.ok(st.deleteManagedExternalAttachmentCopies(row))
  assert.equal(docs.get(dir+'/main.pdf'),'user'.repeat(80))
  fs.accessSync=()=>{throw Error('denied')}
  assert.ok(st.externalWrapperCollidesWithManagedItem('/mock','Storage',row))
  assert.equal(await st.chooseExternalFolder('/mock','abcdefab',1,[row],['/input.pdf'],'',new Map()),'')
})

for (const mode of ['clean','edited','new file','other file','deferred','copy','interrupted','retry reservation']) {
  test('private import rollback survives startup sweeps: '+mode,async t=>{
    const {st,restart,b,ctx,row,fs,docs}=storageMigration(t,'/private')
    const path=ctx.filesDir+'/'+row.relativePath,other=path.replace('main.pdf','new.pdf')
    const incoming=mode==='other file'?other:path
    const bytes='A'.repeat(320),edit='B'.repeat(320),held=new Map()
    const move=fs.moveFileSync,retain=b.retainMigrationFallback
    let temporary='',gone=false
    docs.set(path,bytes)
    st.isExternalStorage=()=>false
    b.queryAttachmentsByItemId=()=>gone?[]:[row]
    b.queryAttachmentById=()=>gone?null:row
    b.queryAllAttachmentsAfterId=()=>[]
    b.queryAllLiteratureItemIds=()=>[]
    fs.moveFileSync=(p,q,flag)=>{
      if(p===path){
        temporary=q
        if(mode==='deferred')throw Object.assign(Error('cannot move'),{code:13900031})
        if(mode==='copy'){docs.set(q,docs.get(p));return}
      }
      move(p,q,flag)
    }
    const sweep=()=>{
      const s=load(source('services/StorageService'),{DBHelper:b,fs,hilog},'StorageService')
      s.isExternalStorage=()=>false
      return s.cleanupOrphanedPrivateStorage(ctx)
    }
    assert.ok(await st.deleteAttachmentFiles(row,ctx,st.sha256File(path),held))
    gone=true
    if(['edited','interrupted','retry reservation'].includes(mode))docs.set(temporary,edit)
    else if(mode!=='clean')docs.set(incoming,edit)
    if(mode==='interrupted'){
      docs.set('/private/Storage/1122abcd/unrelated.pdf',bytes)
      assert.equal(await sweep(),1)
      assert.equal(docs.get(temporary),edit)
      assert.equal(await restart().recoverHeldFiles(ctx,ctx.filesDir),false)
    }else{
      if(mode==='retry reservation')b.retainMigrationFallback=()=>{throw Error('busy')}
      assert.equal(await st.finishHeldFiles(held,true,ctx),mode==='clean')
      if(mode==='retry reservation'){
        b.retainMigrationFallback=retain
        assert.equal(await sweep(),0)
        assert.equal(docs.get(path),edit)
        assert.equal(await restart().recoverHeldFiles(ctx,ctx.filesDir),false)
      }
    }
    assert.ok(![...docs.keys()].some(p=>p.includes('.citeora-recovery/')||p.includes('.citeora-rollback-')))
    for(let i=0;i<2;i++){
      await sweep()
      assert.equal(docs.get(incoming),mode==='clean'?undefined:edit)
    }
  })
}

for (const mode of ['read','reservation']) {
  test('private import rollback begins while startup sweep is waiting: '+mode,async t=>{
    const {st,restart,b,ctx,row,docs}=storageMigration(t,'/private')
    const path=ctx.filesDir+'/'+row.relativePath,held=new Map(),bytes=publicationPdf()
    const edited=bytes.replace('300 300 re','301 300 re')
    docs.set('/private/Storage/1234abcd/orphan.pdf',bytes)
    docs.set(path,bytes)
    st.isExternalStorage=()=>false
    st.removeDirectoryTree=p=>st.removeDirectoryTreeAtDepth(p,0)
    const release=st.reserveImportDirectory(row.id)
    const hint=b.archiveHint,retain=b.retainMigrationFallback,hash=st.sha256File
    let registered=false,temporary=''
    b.queryAttachmentsByItemId=()=>registered?[row]:[]
    b.queryAllAttachmentsAfterId=()=>[]
    b.queryAllLiteratureItemIds=()=>[]
    b.archiveHint=async key=>{
      const result=await hint(key)
      if(!key.endsWith('1234abcd'))return result
      registered=true
      assert.ok(await st.deleteAttachmentFiles(row,ctx,hash(path),held))
      registered=false
      temporary=JSON.parse(docs.get(held.get(path))).temporary
      docs.set(temporary,edited)
      if(mode==='read')st.sha256File=()=>{throw Error('file busy')}
      else b.retainMigrationFallback=()=>{throw Error('database busy')}
      assert.equal(await st.finishHeldFiles(held,true,ctx),false)
      release()
      st.sha256File=hash
      b.retainMigrationFallback=retain
      return result
    }
    await st.cleanupOrphanedPrivateStorage(ctx)
    assert.ok(temporary&&docs.has(held.get(path)))
    assert.equal(docs.get(mode==='read'?temporary:path),edited)
    await restart().recoverHeldFiles(ctx,ctx.filesDir)
    await st.cleanupOrphanedPrivateStorage(ctx)
    assert.equal(docs.get(path),edited)
    assert.ok(!docs.has(held.get(path)))
  })
}

for (const mode of ['once','restart','incoming','changed copy','changed source','new inode','foreign marker',
  'journal fault','journal and unlink fault','journal and edit']) {
  test('published rollback retries a provider copy: '+mode,async t=>{
    const {st,restart,b,ctx,row,index,dir,marker,dest,inc,fs,docs}=storageMigration(t)
    const bytes='A'.repeat(320),edit='B'.repeat(320),held=new Map()
    const source=mode==='incoming'?inc:dest
    if(source===dest){
      await index()
      docs.set(dir+'/metadata.json',marker)
    }
    docs.set(source,bytes)
    const move=fs.moveFileSync,unlink=fs.unlinkSync,stat=fs.statSync,rename=fs.renameSync
    let temporary='',locked=mode!=='journal fault',inode=12n,writes=0
    fs.renameSync=(p,q)=>{
      if(mode.startsWith('journal')&&q.includes('.citeora-recovery/')&&++writes===2){
        if(mode==='journal and edit')docs.set(temporary,edit)
        throw Error('journal busy')
      }
      rename(p,q)
    }
    b.queryAttachmentsByItemId=()=>[row]
    fs.statSync=p=>({...stat(p),ino:p===temporary?inode:9n})
    fs.moveFileSync=(p,q,flag)=>{
      if(p!==source)return move(p,q,flag)
      temporary=q
      docs.set(q,docs.get(p))
    }
    fs.unlinkSync=p=>{
      if(p===temporary&&locked){if(mode==='once')locked=false;throw Error('busy')}
      unlink(p)
    }
    assert.equal(await st.deleteAttachmentFiles(row,ctx,st.sha256File(source),held),false)
    if(mode.startsWith('journal'))assert.ok(writes>=2)
    assert.equal(docs.get(temporary),mode==='journal fault'?undefined:mode==='journal and edit'?edit:bytes)
    assert.equal(await st.finishHeldFiles(held,false,ctx),mode==='once'||mode==='journal fault')
    if(mode==='incoming'){
      assert.ok(await restart().syncLibraryStructure(ctx))
      assert.ok(!docs.has(inc))
      assert.equal(docs.get(dest),bytes)
      assert.equal(docs.get(temporary),bytes)
    }
    locked=false
    if(mode==='changed copy')docs.set(temporary,edit)
    if(mode==='changed source')docs.set(dest,edit)
    if(mode==='new inode')inode++
    if(mode==='foreign marker')docs.set(dir+'/metadata.json',JSON.stringify({item:{id:2},attachments:[]}))
    const clean=['once','restart','incoming','journal fault','journal and unlink fault'].includes(mode)
    for(let i=0;i<2;i++){
      if(clean)assert.ok(await restart().syncLibraryStructure(ctx))
      else assert.equal(await restart().recoverHeldFiles(ctx,'/mock'),false)
      assert.equal(docs.get(dest),mode==='changed source'?edit:bytes)
      assert.equal(docs.get(temporary),clean?undefined:mode==='changed copy'||mode==='journal and edit'?edit:bytes)
      assert.equal([...docs.keys()].some(p=>p.includes('.citeora-recovery/')),!clean)
    }
  })
}

for (const mode of ['short','empty','complete','silent short','large prefix','restart','unlink fault','collision',
  'unrelated','changed owner','new inode','changed prefix','changed source','edited before restore']) {
  test('published rollback restores a staged PDF after provider failure: '+mode,async t=>{
    const {st,restart,b,ctx,row,index,dir,marker,dest,fs,docs}=storageMigration(t)
    const payload=mode==='large prefix'?'%'+'x'.repeat(270000)+'\n0 0 300 300 re f':'0 0 300 300 re f'
    const bytes=publicationPdf('',String(payload.length),'\n',payload)
    const changed=bytes.replace('300 300 re','301 300 re'),held=new Map()
    const expected=mode==='edited before restore'?changed:bytes
    const immediate=['short','empty','complete','silent short','large prefix','edited before restore'].includes(mode)
    await index()
    docs.set(dir+'/metadata.json',marker)
    docs.set(dest,bytes)
    row.fileSize=bytes.length
    const move=fs.moveFileSync,stat=fs.statSync,unlink=fs.unlinkSync
    let temporary='',inode=99n,restores=0,interrupted=true
    if(mode==='large prefix'){
      const open=fs.openSync
      fs.openSync=(p,flags)=>flags===fs.OpenMode.READ_ONLY?{fd:{path:p,offset:0}}:open(p,flags)
    }
    b.queryAttachmentsByItemId=()=>[row]
    fs.statSync=p=>({...stat(p),ino:p===dest?inode:101n})
    fs.moveFileSync=(p,q,flag)=>{
      if(p===dest)temporary=q
      if(q===dest&&p===temporary&&interrupted){
        restores++
        if(immediate&&restores>1)return move(p,q,flag)
        const length=mode==='empty'?0:mode==='large prefix'?262187:8
        docs.set(q,mode==='unrelated'?'document':mode==='complete'?expected:expected.slice(0,length))
        if(mode==='collision')throw Object.assign(Error('exists'),{code:13900015})
        if(mode==='silent short')return
        throw Error('restore interrupted')
      }
      move(p,q,flag)
    }
    fs.unlinkSync=p=>{
      if(mode==='unlink fault'&&interrupted&&p===dest)throw Error('locked')
      unlink(p)
    }
    assert.ok(await st.deleteAttachmentFiles(row,ctx,st.sha256File(dest),held))
    if(mode==='edited before restore')docs.set(temporary,changed)
    assert.equal(await st.finishHeldFiles(held,false,ctx),immediate)
    assert.ok(restores>0)
    interrupted=false
    if(mode==='changed owner')docs.set(dir+'/metadata.json',JSON.stringify({item:{id:2},attachments:[]}))
    if(mode==='new inode')inode++
    if(mode==='changed prefix')docs.set(dest,'new edit')
    if(mode==='changed source')docs.set(temporary,changed)
    const repaired=immediate||mode==='restart'||mode==='unlink fault'
    const publicBytes=docs.get(dest),heldBytes=docs.get(temporary)
    for(let i=0;i<2;i++){
      const next=restart()
      if(repaired){
        assert.ok(await next.syncLibraryStructure(ctx))
        assert.equal(docs.get(next.resolveAttachmentPath(row,ctx)),expected)
        assert.ok(!docs.has(temporary)&&!docs.has(held.get(dest)))
      }else{
        assert.equal(await next.recoverHeldFiles(ctx,'/mock'),false)
        assert.equal(docs.get(dest),publicBytes)
        assert.equal(docs.get(temporary),heldBytes)
      }
    }
  })
}

for (const mode of ['locked','abrupt restart','fallback locked','fallback short','changed copy','new inode','foreign marker']) {
  test('provider rollback survives repeated journal replacement failures: '+mode,async t=>{
    const {st,restart,b,ctx,row,index,dir,marker,dest,fs,docs}=storageMigration(t)
    const bytes=publicationPdf(),edit=bytes.replace('300 300 re','301 300 re'),held=new Map()
    await index()
    docs.set(dir+'/metadata.json',marker)
    docs.set(dest,bytes)
    const {moveFileSync:move,renameSync:rename,unlinkSync:unlink,statSync:stat,openSync:open,writeSync:write}=fs
    let temporary='',busy=true,writes=0,inode=13n,fallbacks=0
    b.queryAttachmentsByItemId=()=>[row]
    fs.statSync=p=>({...stat(p),ino:p===temporary?inode:7n})
    fs.moveFileSync=(p,q,flag)=>{
      if(p!==dest)return move(p,q,flag)
      temporary=q
      docs.set(q,docs.get(p))
    }
    fs.renameSync=(p,q)=>{
      if(busy&&q.includes('.citeora-recovery/')&&++writes>=2&&!(mode==='fallback short'&&writes>3))
        throw Error('journal cannot be replaced')
      return rename(p,q)
    }
    fs.openSync=(p,...args)=>{
      if(mode==='fallback locked'&&p.endsWith('.proof')&&!fallbacks++)throw Error('full disk')
      return open(p,...args)
    }
    fs.writeSync=(fd,data)=>write(fd,mode==='fallback short'&&fd.endsWith('.proof')?data.slice(0,12):data)
    fs.unlinkSync=p=>{
      if(p===temporary&&busy)throw Error('copy locked')
      return unlink(p)
    }
    assert.equal(await st.deleteAttachmentFiles(row,ctx,st.sha256File(dest),held),false)
    assert.equal(writes,3)
    assert.equal(docs.get(temporary),bytes)
    if(mode!=='abrupt restart')assert.equal(await st.finishHeldFiles(held,false,ctx),false)
    assert.ok(docs.has(held.get(dest)+'.proof'))
    busy=false
    if(mode==='changed copy')docs.set(temporary,edit)
    if(mode==='new inode')inode++
    if(mode==='foreign marker')docs.set(dir+'/metadata.json',JSON.stringify({item:{id:2},attachments:[]}))
    const safe=['locked','abrupt restart','fallback locked','fallback short'].includes(mode)
    for(let i=0;i<2;i++){
      if(safe)assert.ok(await restart().syncLibraryStructure(ctx))
      else assert.equal(await restart().recoverHeldFiles(ctx,'/mock'),false)
      assert.equal(docs.get(dest),bytes)
      assert.equal(docs.get(temporary),safe?undefined:mode==='changed copy'?edit:bytes)
      assert.equal([...docs.keys()].some(p=>p.includes('.citeora-recovery/')),!safe)
    }
  })
}

for (const mode of ['previous revision','previous revision unsupported','stat once','open once','edited open once',
  'read denied','empty read','no space','locked prefix','changed prefix','changed inode']) {
  test('provider rollback distinguishes previous PDF and short restore: '+mode,async t=>{
    const {st,restart,b,ctx,row,index,dir,marker,dest,fs,docs}=storageMigration(t)
    const prior=publicationPdf(),prev=prior.match(/startxref\s+(\d+)\s+%%EOF/)[1]
    const stream='4 0 obj\n<< /Length 16 >>\nstream\n0 0 200 200 re f\nendstream\nendobj\n'
    const bytes=prior+stream+'xref\n4 1\n'+String(prior.length).padStart(10,'0')+
      ' 00000 n \ntrailer\n<< /Size 5 /Root 1 0 R /Prev '+prev+' >>\nstartxref\n'+(prior.length+stream.length)+'\n%%EOF\n'
    const expected=mode==='edited open once'?bytes.replace('200 200 re','201 200 re'):bytes
    const held=new Map(),previous=mode.startsWith('previous revision')
    const short=previous?prior:bytes.slice(0,8)
    await index()
    row.fileSize=bytes.length
    docs.set(dir+'/metadata.json',marker)
    docs.set(dest,bytes)
    b.queryAttachmentsByItemId=()=>[row]
    const {moveFileSync:move,statSync:stat,openSync:open,readSync:read,renameSync:rename,unlinkSync:unlink}=fs
    let temporary='',failed=false,busy=true,denied=0,inode=13n,removed=0
    fs.moveFileSync=(p,q,flag)=>{
      if(p===dest)temporary=q
      if(p===temporary&&q===dest&&!failed){
        failed=true
        docs.set(dest,short)
        if(mode==='previous revision unsupported')throw Object.assign(Error('unsupported'),{code:13900031})
        throw Error('response lost')
      }
      return move(p,q,flag)
    }
    fs.statSync=p=>{
      if(failed&&mode==='stat once'&&p===dest&&!denied++)throw Error('metadata busy')
      return {...stat(p),ino:p===dest?inode:7n}
    }
    fs.openSync=(p,...args)=>{
      if(failed&&mode.endsWith('open once')&&p===temporary&&!denied++)throw Error('file locked')
      return open(p,...args)
    }
    fs.readSync=(p,...args)=>{
      if(failed&&busy&&p===temporary&&mode==='read denied'){denied++;throw Error('read denied')}
      if(failed&&busy&&p===temporary&&mode==='empty read'){denied++;return 0}
      return read(p,...args)
    }
    fs.renameSync=(p,q)=>{
      if(failed&&busy&&mode==='no space'&&q.includes('.citeora-recovery/')){denied++;throw Error('disk full')}
      return rename(p,q)
    }
    fs.unlinkSync=p=>{
      if(p===dest){
        if(busy&&['locked prefix','changed prefix','changed inode'].includes(mode)){denied++;throw Error('busy')}
        removed++
      }
      return unlink(p)
    }
    assert.ok(await st.deleteAttachmentFiles(row,ctx,st.sha256File(dest),held))
    docs.set(temporary,expected)
    const immediate=['stat once','open once','edited open once','no space'].includes(mode)
    assert.equal(await st.finishHeldFiles(held,false,ctx),immediate)
    assert.ok(failed&&(previous||denied>0))
    busy=false
    if(mode==='changed prefix')docs.set(dest,'user PDF')
    if(mode==='changed inode')inode++
    const keep=previous||mode==='changed prefix'||mode==='changed inode'
    for(let i=0;i<2;i++){
      const next=restart()
      if(keep){
        assert.equal(await next.recoverHeldFiles(ctx,'/mock'),false)
        assert.equal(removed,0)
        assert.equal(docs.get(dest),mode==='changed prefix'?'user PDF':short)
        assert.equal(docs.get(temporary),expected)
      }else{
        assert.ok(await next.syncLibraryStructure(ctx))
        assert.equal(docs.get(next.resolveAttachmentPath(row,ctx)),expected)
        assert.ok(!docs.has(temporary)&&![...docs.keys()].some(p=>p.includes('.citeora-recovery/')))
      }
    }
  })
}

for(const mode of ['sequential','short reads','one byte','previous revision sequential','previous revision short reads',
  'stat twice','stat blocked','stat blocked replaced','stat blocked previous','edited locked',
  'edited locked short reads','edited locked changed','edited locked replaced','edited locked previous',
  'stat blocked both','stat blocked both changed','stat blocked both previous']){
  test('provider rollback verifies sequential reads and interrupted restoration: '+mode,async t=>{
    const {st,restart,b,ctx,row,index,dir,marker,dest,fs,docs}=storageMigration(t)
    const previous=publicationPdf(),oldOffset=previous.match(/startxref\s+(\d+)\s+%%EOF/)[1]
    const added='4 0 obj\n<< /Length 16 >>\nstream\n0 0 200 200 re f\nendstream\nendobj\n'
    const bytes=previous+added+'xref\n4 1\n'+String(previous.length).padStart(10,'0')+
      ' 00000 n \ntrailer\n<< /Size 5 /Root 1 0 R /Prev '+oldOffset+' >>\nstartxref\n'+
      (previous.length+added.length)+'\n%%EOF\n'
    const edited=mode.startsWith('edited'),prior=mode.includes('previous')
    const original=edited?bytes.replace('200 200 re','201 200 re'):bytes
    const short=prior?previous:original.slice(0,180)
    row.fileSize=bytes.length
    const held=new Map()
    await index()
    docs.set(dir+'/metadata.json',marker)
    docs.set(dest,bytes)
    b.queryAttachmentsByItemId=()=>[row]
    let failed=false,busy=true,temporary='',inode=7n,blocked=0,seeks=0,reads=0
    const {statSync:stat,lstatSync:lstat,openSync:open,readSync:read,moveFileSync:move}=fs
    fs.moveFileSync=(p,q,flag)=>{
      if(p===dest)temporary=q
      if(p===temporary&&q===dest&&!failed){
        failed=true
        docs.set(dest,short)
        throw Error('provider left both paths')
      }
      return move(p,q,flag)
    }
    fs.statSync=p=>{
      if(failed&&busy&&p===dest&&mode.startsWith('stat')&&(mode!=='stat twice'||blocked<2)){
        blocked++
        throw Error('cannot read metadata')
      }
      return {...stat(p),ino:p===dest?inode:12n}
    }
    fs.lstatSync=p=>{
      if(mode.startsWith('stat blocked both')&&failed&&busy&&p===dest)throw Error('lstat denied')
      return {...lstat(p),ino:p===dest?inode:12n}
    }
    fs.openSync=(p,flags)=>{
      if(failed&&busy&&p===temporary&&edited){blocked++;throw Error('exclusive reader')}
      if(failed&&(p===dest||p===temporary)&&(flags===fs.OpenMode.READ_ONLY||flags===fs.OpenMode.NOFOLLOW))return {fd:{path:p,offset:0}}
      return open(p,flags)
    }
    fs.readSync=(fd,buffer)=>{
      if(typeof fd!=='object')return read(fd,buffer)
      reads++
      const limit=mode==='one byte'?1:mode.includes('short reads')?64:buffer.byteLength
      const count=Buffer.from(docs.get(fd.path)).copy(Buffer.from(buffer),0,fd.offset,fd.offset+limit)
      fd.offset+=count
      return count
    }
    fs.lseek=()=>{seeks++;throw Object.assign(Error('non-seekable'),{code:13900031})}
    assert.ok(await st.deleteAttachmentFiles(row,ctx,st.sha256File(dest),held))
    docs.set(temporary,original)
    const delayed=edited||mode.startsWith('stat blocked')
    assert.equal(await st.finishHeldFiles(held,false,ctx),!prior&&!delayed)
    assert.ok(failed)
    if(mode.startsWith('stat')||edited)assert.ok(blocked>=2)
    busy=false
    if(mode.endsWith('replaced'))inode++
    if(mode==='edited locked changed')docs.set(temporary,bytes)
    if(mode==='stat blocked both changed')docs.set(dest,short.slice(0,-1)+'!')
    const keep=prior||mode.endsWith('changed')||mode.endsWith('replaced')
    for(let pass=0;pass<2;pass++){
      const next=restart()
      if(keep){
        assert.equal(await next.recoverHeldFiles(ctx,'/mock'),false)
        assert.equal(docs.get(dest),mode==='stat blocked both changed'?short.slice(0,-1)+'!':short)
        assert.equal(docs.get(temporary),mode==='edited locked changed'?bytes:original)
      }else{
        assert.ok(await next.syncLibraryStructure(ctx))
        assert.equal(docs.get(next.resolveAttachmentPath(row,ctx)),original)
        assert.ok(!docs.has(temporary)&&![...docs.keys()].some(p=>p.includes('.citeora-recovery/')))
      }
    }
    assert.equal(seeks,0)
    if(mode.includes('short reads')||mode==='one byte')assert.ok(reads>2)
  })
}

for(const mode of ['short edit','short edit locked','short changed edit','full changed','full changed edit',
  'full changed edit locked','full foreign','full new inode']){
  test('provider rollback handles a save during the reverse move: '+mode,async t=>{
    const {st,restart,b,ctx,row,index,dir,marker,dest,fs,docs}=storageMigration(t)
    const original=publicationPdf(),edit=original.replace('300 300 re','301 300 re')
    const held=new Map()
    row.fileSize=original.length
    await index()
    docs.set(dir+'/metadata.json',marker)
    docs.set(dest,original)
    b.queryAttachmentsByItemId=()=>[row]
    const {moveFileSync:move,openSync:open,statSync:stat,lstatSync:lstat}=fs
    let temporary='',failed=false,busy=true,clock=0n,inode=13n,blocked=0
    const meta=p=>({ino:p===temporary?inode:7n,ctimeNs:p===temporary?clock:1n,mtimeNs:p===temporary?clock:1n})
    fs.statSync=p=>({...stat(p),...meta(p)})
    fs.lstatSync=p=>({...lstat(p),...meta(p)})
    fs.openSync=(p,flags)=>{
      if(mode.endsWith('locked')&&busy&&failed&&p===temporary){blocked++;throw Error('editor lock')}
      return open(p,flags)
    }
    fs.moveFileSync=(p,q,flag)=>{
      if(p===dest&&q.includes('.citeora-rollback-'))temporary=q
      if(p===temporary&&q===dest&&!failed){
        failed=true
        docs.set(q,mode.startsWith('short')?original.slice(0,180):mode.includes('foreign')?edit:original)
        if(mode.includes('edit'))docs.set(p,edit)
        if(mode.includes('changed'))clock++
        if(mode.includes('new inode'))inode++
        throw Error('move interrupted')
      }
      return move(p,q,flag)
    }
    assert.ok(await st.deleteAttachmentFiles(row,ctx,st.sha256File(dest),held))
    const keep=mode==='full foreign'||mode==='full new inode'
    assert.equal(await st.finishHeldFiles(held,false,ctx),!keep&&!mode.endsWith('locked'))
    assert.ok(failed)
    if(mode.endsWith('locked'))assert.ok(blocked>0)
    busy=false
    for(let i=0;i<2;i++){
      const next=restart()
      if(keep){
        assert.equal(await next.recoverHeldFiles(ctx,'/mock'),false)
        assert.equal(docs.get(dest),mode==='full foreign'?edit:original)
        assert.equal(docs.get(temporary),original)
      }else{
        assert.ok(await next.syncLibraryStructure(ctx))
        assert.equal(docs.get(next.resolveAttachmentPath(row,ctx)),mode.includes('edit')?edit:original)
        assert.ok(!docs.has(temporary)&&!docs.has(held.get(dest)))
        if(mode.startsWith('full changed edit')){
          const saved=[...docs.keys()].filter(p=>p.includes('.citeora-recovery-'))
          assert.equal(saved.length,1)
          assert.equal(docs.get(saved[0]),original)
        }
      }
    }
  })
}

for(const mode of ['missing','malformed','unreadable','short proof','short writes','foreign proof']){
  test('provider rollback reloads a backup after immediate restart: '+mode,async t=>{
    const {st,restart,b,ctx,row,index,dir,marker,dest,fs,docs}=storageMigration(t)
    const bytes=publicationPdf(),held=new Map()
    row.fileSize=bytes.length
    await index()
    docs.set(dir+'/metadata.json',marker)
    docs.set(dest,bytes)
    b.queryAttachmentsByItemId=()=>[row]
    const {moveFileSync:move,renameSync:rename,unlinkSync:remove,writeSync:write,readTextSync:read}=fs
    let temporary='',busy=true,writes=0
    fs.moveFileSync=(p,q,flag)=>{
      if(p===dest)temporary=q
      if(p===temporary&&q===dest&&busy){
        docs.set(q,bytes.slice(0,180))
        throw Error('move interrupted')
      }
      return move(p,q,flag)
    }
    assert.ok(await st.deleteAttachmentFiles(row,ctx,st.sha256File(dest),held))
    const journal=held.get(dest),proof=journal+'.proof'
    fs.renameSync=(p,q)=>{
      if(q===journal&&busy)throw Error('cannot replace journal')
      return rename(p,q)
    }
    fs.unlinkSync=p=>{
      if(p===dest&&busy)throw Error('busy')
      return remove(p)
    }
    fs.writeSync=(fd,data)=>{
      if(fd===proof){
        writes++
        if(mode==='short proof')return write(fd,data.slice(0,60))
        if(mode==='short writes'){
          const chunk=data.slice(0,37)
          docs.set(fd,(docs.get(fd)||'')+chunk)
          return chunk.length
        }
      }
      return write(fd,data)
    }
    assert.equal(await st.finishHeldFiles(held,false,ctx),false)
    assert.ok(writes>0)
    if(mode==='short writes')assert.ok(writes>1)
    if(mode==='short proof')assert.ok(docs.has(proof+'2'))
    busy=false
    if(mode==='missing'||mode==='foreign proof')docs.delete(journal)
    if(mode==='malformed')docs.set(journal,'{')
    if(mode==='unreadable')fs.readTextSync=p=>{if(p===journal)throw Error('locked');return read(p)}
    if(mode==='foreign proof')docs.set(proof,JSON.stringify({...JSON.parse(docs.get(proof)),proofJournal:journal+'.other'}))
    for(let i=0;i<2;i++){
      const next=restart()
      if(mode==='foreign proof'){
        assert.equal(await next.recoverHeldFiles(ctx,'/mock'),false)
        assert.equal(docs.get(dest),bytes.slice(0,180))
        assert.equal(docs.get(temporary),bytes)
      }else{
        assert.ok(await next.syncLibraryStructure(ctx))
        assert.equal(docs.get(next.resolveAttachmentPath(row,ctx)),bytes)
        assert.ok(!docs.has(temporary)&&![...docs.keys()].some(p=>p.includes('.citeora-recovery/')))
      }
    }
  })
}

for(const mode of ['edit','edit locked','changed edit','foreign prefix','previous revision']){
  test('provider rollback recognizes pre-edit bytes within a short copy: '+mode,async t=>{
    const {st,restart,b,ctx,row,index,dir,marker,dest,fs,docs}=storageMigration(t)
    const first=publicationPdf(),previous=mode==='previous revision'
    const original=previous?first+'% incremental save in progress\n':first
    const edited=original.replace('300 300 re','301 300 re')
    const prefix=original.slice(0,original.indexOf('300 300 re')+8)
    const copy=previous?first:mode==='foreign prefix'?prefix.replace('300 300','399 300'):prefix
    assert.notEqual(copy,edited.slice(0,copy.length))
    const held=new Map()
    row.fileSize=original.length
    await index()
    docs.set(dir+'/metadata.json',marker)
    docs.set(dest,original)
    b.queryAttachmentsByItemId=()=>[row]
    const {moveFileSync:move,openSync:open,statSync:stat,lstatSync:lstat}=fs
    let temporary='',failed=false,busy=true,clock=0n
    const meta=p=>({ino:p===temporary?13n:7n,mtimeNs:p===temporary?clock:1n})
    fs.statSync=p=>({...stat(p),...meta(p)})
    fs.lstatSync=p=>({...lstat(p),...meta(p)})
    fs.openSync=(p,flags)=>{
      if(mode==='edit locked'&&busy&&failed&&p===temporary)throw Error('editor lock')
      return open(p,flags)
    }
    fs.moveFileSync=(p,q,flag)=>{
      if(p===dest)temporary=q
      if(p===temporary&&q===dest&&!failed){
        failed=true
        docs.set(q,copy)
        docs.set(p,edited)
        if(mode==='changed edit')clock++
        throw Error('move interrupted after copying original bytes')
      }
      return move(p,q,flag)
    }
    assert.ok(await st.deleteAttachmentFiles(row,ctx,st.sha256File(dest),held))
    const keep=previous||mode==='foreign prefix'
    assert.equal(await st.finishHeldFiles(held,false,ctx),!keep&&mode!=='edit locked')
    assert.ok(failed)
    busy=false
    for(let pass=0;pass<2;pass++){
      const next=restart()
      if(keep){
        assert.equal(await next.recoverHeldFiles(ctx,'/mock'),false)
        assert.equal(docs.get(dest),copy)
        assert.equal(docs.get(temporary),edited)
      }else{
        assert.ok(await next.syncLibraryStructure(ctx))
        assert.equal(docs.get(next.resolveAttachmentPath(row,ctx)),edited)
        assert.ok(!docs.has(temporary)&&!docs.has(held.get(dest)))
      }
    }
  })
}

for(const mode of ['read locked','read locked replaced','read locked foreign','stat locked','stat locked changed',
  'stat locked touched','proof locked','proof throws','backup locked','backup changed']){
  test('provider rollback survives persistent locks across restarts: '+mode,async t=>{
    const {st,restart,b,ctx,row,index,dir,marker,dest,fs,docs}=storageMigration(t)
    const original=publicationPdf(),edit=original.replace('300 300 re','301 300 re')
    const held=new Map(),backup=mode.startsWith('backup'),proof=mode.startsWith('proof')
    row.fileSize=original.length
    await index()
    docs.set(dir+'/metadata.json',marker)
    docs.set(dest,original)
    b.queryAttachmentsByItemId=()=>[row]
    const {moveFileSync:move,openSync:open,readSync:read,writeSync:write,renameSync:rename,
      statSync:stat,lstatSync:lstat,unlinkSync:remove}=fs
    let temporary='',failed=false,busy=true,clock=0n,inode=13n,locks=0
    const meta=p=>({ino:p===temporary?inode:7n,ctimeNs:p===temporary?clock:1n,mtimeNs:p===temporary?clock:1n})
    const latest=mode==='stat locked touched'?original:edit
    const copied=backup?original:original.slice(0,original.indexOf('300 300 re')+8)
    const backups=()=>[...docs.keys()].filter(p=>p.includes('.citeora-recovery-'))
    fs.statSync=p=>{
      if(mode.startsWith('stat')&&failed&&busy&&p===temporary){locks++;throw Error('stat locked')}
      return {...stat(p),...meta(p)}
    }
    fs.lstatSync=p=>({...lstat(p),...meta(p)})
    fs.moveFileSync=(p,q,flag)=>{
      if(p===dest&&q.includes('.citeora-rollback-'))temporary=q
      if(p===temporary&&q===dest&&!failed){
        failed=true
        docs.set(q,copied)
        docs.set(p,latest)
        if(mode.endsWith('changed')||mode.endsWith('touched'))clock++
        throw Error('interrupted copy')
      }
      if(backup&&busy&&p===dest&&q.includes('.citeora-recovery-')){
        docs.set(q,docs.get(p))
        throw Error('cannot unlink source of copy')
      }
      return move(p,q,flag)
    }
    fs.readSync=(fd,...args)=>{
      if(mode.startsWith('read')&&failed&&busy&&fd===temporary){locks++;throw Error('locked fd')}
      return read(fd,...args)
    }
    fs.unlinkSync=p=>{
      if((backup||proof)&&busy&&p===dest){locks++;throw Error('busy')}
      return remove(p)
    }
    assert.ok(await st.deleteAttachmentFiles(row,ctx,st.sha256File(dest),held))
    const journal=held.get(dest)
    fs.renameSync=(p,q)=>{
      if(proof&&busy&&q===journal)throw Error('cannot replace journal')
      return rename(p,q)
    }
    fs.openSync=(p,...args)=>{
      if(mode==='proof locked'&&p===journal+'.proof'&&busy)throw Error('first slot locked')
      return open(p,...args)
    }
    fs.writeSync=(fd,data)=>{
      if(mode==='proof throws'&&fd===journal+'.proof'&&busy){
        write(fd,data.slice(0,60))
        throw Error('interrupted proof')
      }
      return write(fd,data)
    }
    assert.equal(await st.finishHeldFiles(held,false,ctx),false)
    assert.ok(failed&&locks>0)
    assert.equal(docs.get(dest),copied)
    assert.equal(docs.get(temporary),latest)
    if(proof)assert.ok(docs.has(journal+'.proof2'))
    if(backup){
      const prior=backups()
      assert.equal(prior.length,1)
      for(let pass=0;pass<3;pass++){
        assert.equal(await restart().recoverHeldFiles(ctx,'/mock'),false)
        assert.deepEqual(backups(),prior)
        assert.equal(docs.get(prior[0]),original)
      }
      if(mode==='backup changed')docs.set(prior[0],edit)
    }
    busy=false
    if(mode.endsWith('replaced'))inode++
    if(mode.endsWith('foreign'))docs.set(dest,copied.slice(0,-1)+'!')
    for(let pass=0;pass<2;pass++){
      const next=restart()
      if(mode.endsWith('replaced')||mode.endsWith('foreign')||mode==='backup changed'){
        assert.equal(await next.recoverHeldFiles(ctx,'/mock'),false)
        assert.equal(docs.get(dest),mode.endsWith('foreign')?copied.slice(0,-1)+'!':copied)
        assert.equal(docs.get(temporary),latest)
        if(backup)assert.equal(docs.get(backups()[0]),edit)
      }else{
        assert.ok(await next.syncLibraryStructure(ctx))
        assert.equal(docs.get(next.resolveAttachmentPath(row,ctx)),latest)
        assert.ok(!docs.has(temporary)&&![...docs.keys()].some(p=>p.includes('.citeora-recovery/')))
        if(backup){
          assert.equal(backups().length,1)
          assert.equal(docs.get(backups()[0]),original)
        }
      }
    }
  })
}

for(const mode of ['lstat edited','lstat touched','lstat replaced','backup truncated','backup replaced',
  'backup changed','backup collision','swap witness','swap backup','swap prefix','swap witness same inode']){
  test('provider rollback rechecks interrupted copies before another move: '+mode,async t=>{
    const {st,restart,b,ctx,row,index,dir,marker,dest,fs,docs}=storageMigration(t)
    const original=publicationPdf(),edit=original.replace('300 300 re','301 300 re')
    const foreign=original.replace('300 300 re','399 300 re'),held=new Map()
    const latest=mode==='lstat touched'?original:edit
    const swap=mode.startsWith('swap'),backup=mode.startsWith('backup')
    row.fileSize=original.length
    await index()
    docs.set(dir+'/metadata.json',marker)
    docs.set(dest,original)
    b.queryAttachmentsByItemId=()=>[row]
    const {moveFileSync:move,statSync:stat,lstatSync:lstat,unlinkSync:remove}=fs
    let temporary='',saved='',busy=true,failed=false,clock=0n,inode=14n,savedInode=21n,blocked=0
    const meta=p=>({ino:p===temporary?inode:p===saved?savedInode:7n,mtimeNs:p===temporary?clock:1n})
    fs.statSync=p=>({...stat(p),...meta(p)})
    fs.lstatSync=p=>{
      if(mode.startsWith('lstat')&&busy&&failed&&p===temporary){blocked++;throw Error('lstat unavailable')}
      return {...lstat(p),...meta(p)}
    }
    const replace=()=>{
      docs.set(temporary,foreign)
      if(!mode.endsWith('same inode'))inode++
    }
    fs.moveFileSync=(p,q,flag)=>{
      if(p===dest&&q.includes('.citeora-rollback-'))temporary=q
      if(p===temporary&&q===dest&&!failed){
        failed=true
        if(mode.startsWith('swap witness')){
          replace()
          throw Error('open descriptor prevented move')
        }
        docs.set(q,backup||mode==='swap backup'?original:original.slice(0,180))
        docs.set(p,latest)
        clock++
        throw Error('interrupted restore')
      }
      if(p===dest&&q.includes('.citeora-recovery-')){
        saved=q
        if(backup&&busy){
          docs.set(q,original.slice(0,180))
          if(mode==='backup collision')throw Object.assign(Error('already exists'),{code:13900015})
          throw Error('interrupted backup')
        }
        if(mode==='swap backup'){move(p,q,flag);replace();return}
      }
      return move(p,q,flag)
    }
    fs.unlinkSync=p=>{
      if(mode==='swap prefix'&&p===dest){remove(p);replace();return}
      if(backup&&busy&&p===saved)throw Error('locked partial backup')
      return remove(p)
    }
    assert.ok(await st.deleteAttachmentFiles(row,ctx,st.sha256File(dest),held))
    assert.equal(await st.finishHeldFiles(held,false,ctx),false)
    assert.ok(failed)
    if(mode.startsWith('lstat'))assert.ok(blocked>0)
    if(backup)assert.equal(docs.get(saved),original.slice(0,180))
    busy=false
    if(mode==='lstat replaced')inode++
    if(mode==='backup replaced')savedInode++
    if(mode==='backup changed')docs.set(saved,original.slice(0,179)+'!')
    const recover=['lstat edited','lstat touched','backup truncated'].includes(mode)
    for(let i=0;i<2;i++){
      const next=restart()
      if(recover){
        assert.ok(await next.syncLibraryStructure(ctx))
        assert.equal(docs.get(next.resolveAttachmentPath(row,ctx)),latest)
        assert.ok(!docs.has(temporary)&&!docs.has(held.get(dest)))
        if(backup)assert.equal(docs.get(saved),original)
      }else{
        assert.equal(await next.recoverHeldFiles(ctx,'/mock'),false)
        assert.equal(docs.get(temporary),swap?foreign:latest)
        assert.notEqual(docs.get(dest),foreign)
        assert.ok(docs.has(held.get(dest)))
        if(backup){
          assert.equal(docs.get(dest),original)
          assert.equal(docs.get(saved),mode==='backup changed'?original.slice(0,179)+'!':original.slice(0,180))
        }
      }
    }
  })
}

for(const mode of ['exclusive short','exclusive edited','exclusive backup','backup stat','backup lstat','backup replaced',
  'silent swap','unopened swap','collision swap','silent unchanged']){
  test('provider rollback survives single-open and interrupted moves: '+mode,async t=>{
    const {st,restart,b,ctx,row,index,dir,marker,dest,fs,docs}=storageMigration(t)
    const original=publicationPdf(),edit=original.replace('300 300 re','301 300 re')
    const foreign=original.replace('300 300 re','399 300 re'),held=new Map()
    const exclusive=mode.startsWith('exclusive'),backup=mode.startsWith('backup'),swap=mode.endsWith('swap')
    const latest=mode==='exclusive short'||mode==='silent unchanged'?original:edit
    row.fileSize=original.length
    await index()
    docs.set(dir+'/metadata.json',marker)
    docs.set(dest,original)
    b.queryAttachmentsByItemId=()=>[row]
    const {moveFileSync:move,statSync:stat,lstatSync:lstat,openSync:open,closeSync:close}=fs
    let temporary='',saved='',busy=true,failed=false,inode=14n,savedInode=21n,blocked=0,opened=false,restoring=false
    const meta=p=>({ino:p===temporary?inode:p===saved?savedInode:7n})
    fs.statSync=p=>{
      if(backup&&busy&&p===saved&&mode!=='backup lstat'){blocked++;throw Error('stat busy')}
      return {...stat(p),...meta(p)}
    }
    fs.lstatSync=p=>{
      if(mode==='backup lstat'&&busy&&p===saved){blocked++;throw Error('lstat busy')}
      return {...lstat(p),...meta(p)}
    }
    fs.openSync=(p,...args)=>{
      if(restoring&&p===temporary&&mode==='unopened swap'&&busy){blocked++;throw Error('cannot open witness')}
      if(p===temporary&&exclusive){
        if(opened){blocked++;throw Error('single-open provider')}
        opened=true
      }
      return open(p,...args)
    }
    fs.closeSync=fd=>{
      if(fd===temporary||fd?.fd===temporary)opened=false
      return close(fd)
    }
    fs.moveFileSync=(p,q,flag)=>{
      if(p===dest&&q.includes('.citeora-rollback-'))temporary=q
      if(p===temporary&&q===dest&&!failed){
        failed=true
        if(swap){
          docs.set(p,foreign)
          inode++
          if(mode==='unopened swap')throw Error('move refused')
          if(mode==='collision swap'){
            docs.set(q,original)
            throw Object.assign(Error('occupied'),{code:13900015})
          }
          return
        }
        if(mode==='silent unchanged')return
        docs.set(q,backup||mode==='exclusive backup'?original:original.slice(0,180))
        docs.set(p,latest)
        throw Error('copy interrupted')
      }
      if(p===dest&&q.includes('.citeora-recovery-')){
        saved=q
        if(backup&&busy){
          docs.set(q,original.slice(0,180))
          throw Error('short backup')
        }
      }
      return move(p,q,flag)
    }
    assert.ok(await st.deleteAttachmentFiles(row,ctx,st.sha256File(dest),held))
    restoring=true
    assert.equal(await st.finishHeldFiles(held,false,ctx),exclusive)
    assert.ok(failed&&!opened)
    if(mode==='unopened swap'||mode==='backup stat')assert.ok(blocked>0)
    if(mode==='collision swap')docs.delete(dest)
    if(backup)assert.equal(docs.get(saved),original.slice(0,180))
    if(mode==='backup replaced')savedInode++
    busy=false
    for(let i=0;i<2;i++){
      const next=restart()
      if(swap||mode==='backup replaced'){
        assert.equal(await next.recoverHeldFiles(ctx,'/mock'),false)
        assert.equal(docs.get(temporary),swap?foreign:latest)
        assert.equal(docs.get(dest),swap?undefined:original)
        assert.ok(docs.has(held.get(dest)))
        if(backup)assert.equal(docs.get(saved),original.slice(0,180))
      }else{
        assert.ok(await next.syncLibraryStructure(ctx))
        assert.equal(docs.get(next.resolveAttachmentPath(row,ctx)),latest)
        assert.ok(!docs.has(temporary)&&!docs.has(held.get(dest)))
        if(backup||mode==='exclusive backup')assert.equal(docs.get(saved),original)
        if(exclusive)assert.equal(blocked,0)
      }
    }
  })
}

function storageMigration(t,root='/mock') {
  const Sha256Compat=load(source('utils/Sha256Compat'),{canIUse:()=>false,
    util:{TextEncoder:class {encodeInto(s){return Buffer.from(s)}}}},'Sha256Compat')
  const ctx={filesDir:'/private'}
  const dbx=fixture(t), b=dbx.DBHelper
  b.store.querySqlSync=b.store.querySql
  b.store.batchInsert=(table,rows)=>rows.forEach(row=>b.store.insert(table,row))
  const {fs,docs}=memoryMetadataFiles('ok')
  const row={id:'abcdefab',itemId:1,fileName:'main.pdf',isPrimary:true,fileSize:320,
    relativePath:'Storage/abcdefab/main.pdf',createdTime:1}
  const rel='未分类/abcdefab',dir=root+'/'+rel,dest=dir+'/main.pdf',inc=root+'/.citeora-incoming/abcdefab/main.pdf'
  const marker=JSON.stringify({item:{id:1},attachments:[row],notes:[]})
  const exists=p=>docs.has(p)||[...docs.keys()].some(q=>q.startsWith(p+'/'))
  let cursor=0
  Object.assign(fs,{WhenceType:{SEEK_SET:0},lseek:(_,n)=>cursor=n,readSync:(p,buf)=>{
    // Large-file tests also use independent descriptor cursors for
    // synchronous reads during the path-only provider's final comparison.
    if(typeof p==='object'&&typeof p.path==='string'){
      const count=Buffer.from(docs.get(p.path)).copy(Buffer.from(buf),0,p.offset)
      p.offset+=count
      return count
    }
    const bytes=Buffer.from(docs.get(p)).subarray(cursor,cursor+buf.byteLength)
    new Uint8Array(buf).set(bytes)
    cursor=0
    return bytes.length
  },accessSync:exists,statSync:p=>{
    if(!exists(p))throw Object.assign(Error('missing'),{code:13900002})
    return {size:docs.get(p)?.length}
  },
   lstatSync:p=>({isSymbolicLink:()=>false,isDirectory:()=>!docs.has(p),isFile:()=>docs.has(p),size:docs.get(p)?.length}),
   listFileSync:p=>[...new Set([...docs.keys()].filter(q=>q.startsWith(p+'/')).map(q=>q.slice(p.length+1).split('/')[0]))],
   rmdirSync:()=>{},copyFile:(p,q)=>docs.set(q,docs.get(p)),moveFileSync:(p,q,mode)=>{
     if(mode===1&&docs.has(q))throw Object.assign(Error('already exists'),{code:13900015})
     docs.set(q,docs.get(p))
     docs.delete(p)
   }})
  Object.assign(b,{
   queryAllCollections:()=>[],queryLiteratureItemsKeysetPage:(_,last)=>!last?[{id:1,dateAdded:10}]:[],
   queryAttachmentsByItemIds:()=>new Map([[1,[row]]]),queryCollectionIdsByArticleIds:()=>new Map(),
   queryTagsByArticleIds:()=>new Map(),queryNotesByArticleIds:()=>new Map(),
   queryTrashedLiteratureItemsPage:()=>[],queryAllAttachmentsAfterId:id=>!id?[row]:[],queryAllAttachments:()=>[row],
   updateAttachmentRelativePath:()=>{},updateLocalArticleFilePath:()=>{},refreshAllHasPrimaryAttachment:()=>{}
  })
  let mode='external',uri=root,view=root
  fs.stat=fs.statSync
  b.queryLiteratureItemDeletionStates=()=>new Map([[1,0]])
  b.updateAttachmentFileSize=(id,size)=>{assert.equal(id,row.id);row.fileSize=size}
  const env={DBHelper:b,fs,hilog,Sha256Compat,LiteratureItem:class {},ServiceMsg:{format:k=>k},
    PreferencesUtil:{getStorageUri:()=>uri,getExternalViewRoot:()=>view,getExternalItemDirs:()=>[],
      getStorageMode:()=>mode,setStorageModeAndWait:m=>mode=m,setStorageUriAndWait:s=>uri=s,
      setStorageNoPersist:noop,getExternalCollectionDirs:()=>[],setExternalManagedPathsAndWait:v=>view=v}}
  const restart=()=>Object.assign(load(source('services/StorageService'),env,'StorageService'),{
    isExternalStorage:()=>mode==='external',normalizeFolderUri:v=>v,externalPermissionHealthy:true,
    probeExternalRoot:()=>true,getActiveRootPath:()=>uri,ensureDirectory:()=>true,removeDirectoryTree:()=>true,
    sha256File:p=>require('crypto').createHash('sha256').update(docs.get(p)).digest('hex'),
    filesMatchBySha256:(p,q)=>docs.has(p)&&docs.get(p)===docs.get(q)})
  const index=async(paths=[rel],pending=[])=>b.replaceExternalManagedPaths(root,[],paths,new Map(paths.map(p=>[p,1])),new Map(pending.map(p=>[p,1])))

  return {st:restart(),restart,b,root,ctx,row,dir,rel,dest,inc,marker,fs,docs,index,prefs:env.PreferencesUtil}
}

test('retired mirror cleanup rechecks content after restart even when size did not change',async t=>{
  const {st,restart,b,root,ctx,marker,fs,docs,index,dest}=storageMigration(t)
  const old='old/abcdefab',pdf=root+'/'+old+'/main.pdf'
  await index([old])
  docs.set(root+'/'+old+'/metadata.json',marker)
  docs.set(pdf,'T'.repeat(320))
  const unlink=fs.unlinkSync
  fs.unlinkSync=p=>{if(p===pdf)throw Error('locked');unlink(p)}
  assert.ok(await st.syncLibraryStructure(ctx))
  assert.deepEqual(b.queryExternalManagedPathsSync(root,'retired'),[old])
  fs.unlinkSync=unlink
  docs.set(pdf,'G'.repeat(320))
  assert.ok(await restart().syncLibraryStructure(ctx))
  assert.equal(docs.get(dest),'T'.repeat(320))
  assert.equal(docs.get(pdf),'G'.repeat(320))
  docs.set(pdf,docs.get(dest))
  assert.ok(await restart().syncLibraryStructure(ctx))
  assert.ok(!docs.has(pdf))
})

function legacyMigrationFixture(t) {
  const {db,DBHelper:driver}=fixture(t)
  db.exec(load(source('model/DBHelper'),{relationalStore:{SecurityLevel:{}}},
    "SQL_CREATE_ITEM_SYNC_KEYS_TABLE+';'+SQL_CREATE_CLOUD_SYNC_OBJECTS_TABLE"))
  const LiteratureItem=load(source('model/LiteratureItem').replace('@Observed',''),{ReadStatus},'LiteratureItem')
  const D=load(source('model/DBHelper'),{hilog,ReadStatus,Attachment:class {},LiteratureItem,
    relationalStore:{RdbPredicates,SecurityLevel:{},ConflictResolution:{}}},'DBHelper')
  D.store=driver.store
  D.queryLiteratureItemsFromSql=driver.queryLiteratureItemsFromSql
  D.store.query=(p,columns)=>{
    const key=p.filters.itemId===undefined?'id':'itemId'
    return D.store.querySql('SELECT '+columns.join(',')+' FROM '+p.table+' WHERE '+key+'=?',[p.filters[key]])
  }
  const files=new Map(),stats={copies:0,scans:0,failures:0},context={filesDir:'/private'}
  const query=D.store.querySql
  D.store.querySql=(sql,args)=>{
    if (/UNION ALL/i.test(sql) && /FROM attachments/i.test(sql)) stats.scans++
    return query(sql,args)
  }
  const uriToPath=p=>p.startsWith('file://')?decodeURIComponent(p.slice(7)):p
  const canonical=p=>require('node:path').posix.resolve(context.filesDir,uriToPath(p))
  const find=p=>files.has(canonical(p))?canonical(p):''
  const fs={OpenMode:{READ_ONLY:0},statSync:p=>({size:files.get(p).length,ino:11,mtime:10,ctime:10}),
    openSync:p=>({fd:{path:p,offset:0}}),closeSync:noop,unlinkSync:p=>files.delete(p),
    readSync(fd,buf){
      const read=files.get(fd.path).copy(Buffer.from(buf),0,fd.offset)
      fd.offset+=read
      return read
    }}
  const StorageService={isExternalStorage:()=>false,uriToPath,resolveLegacyFilePath:find,resolveIncomingFilePath:find,
    legacySourceMissing:p=>!find(p),
    getFileNameFromUri:p=>p.split('/').pop(),generateHexId:()=> (++stats.copies).toString(16).padStart(8,'0'),
    hasPdfEnvelope:()=>true,syncLibraryStructure:async()=>true,discardIncomingFile:p=>files.delete(canonical(p)),
    sha256File:async p=>{
      if (stats.failures && p.includes('/Storage/')) {stats.failures--;throw Error('transient read failure')}
      return require('node:crypto').createHash('sha256').update(files.get(p)).digest('hex')
    },
    saveFileToHexStorage(id,p,fileName,itemId){
      const relativePath='Storage/'+id+'/'+fileName,bytes=Buffer.from(files.get(p))
      files.set(canonical(relativePath),bytes)
      return {id,itemId,fileName,relativePath,fileSize:bytes.length,mimeType:'application/pdf',isPrimary:true}
    }}
  const env={fs,StorageService,DBHelper:D,hilog,PreferencesUtil:{
    setMigrationV2DoneAndWait:x=>stats.done=x,isMigrationV2Done:()=>!!stats.done}}
  env.ManualPdfImportService=load(source('services/ManualPdfImportService'),env,'ManualPdfImportService')
  const M=load(source('services/MigrationService'),env,'MigrationService')
  function add(id,p,size=601,deletedAt=0) {
    const bytes=Buffer.alloc(size,32)
    bytes.write('%PDF-1.7\n')
    bytes.write('startxref\n234\n%%EOF\n',size-20)
    files.set(canonical(p),bytes)
    db.prepare("INSERT INTO local_articles(id,title,filePath,fileType,deletedAt) VALUES(?,?,?,'pdf',?)")
      .run(id,'title '+id,p,deletedAt)
  }
  return {add,files,stats,db,fs,StorageService,context,D,M,run:()=>M.runMigration(context)}
}

test('legacy migration resolves shared source aliases and scans references once across pages',async t=>{
  const {add,files,stats,db,run}=legacyMigrationFixture(t)
  const aliases=['./legacy/a 0.pdf','legacy//a 1.pdf','/private/legacy/./a 2.pdf',
    'file:///private/legacy/a%203.pdf','legacy/../legacy/a 4.pdf']
  for (let n=0;n<101;n++) add(n+1,'legacy/a '+n+'.pdf')
  aliases.forEach((p,n)=>add(n+201,p,601,1))
  assert.equal(await run(),101)
  assert.equal(db.prepare('SELECT count(*) AS n FROM attachments').get().n,101)
  assert.equal(stats.scans,1)
  for(let n=0;n<101;n++) assert.equal(files.has('/private/legacy/a '+n+'.pdf'),n<aliases.length)
})

test('legacy migration retries the same failed copy after a read error and clears its journal on commit',async t=>{
  const {add,files,stats,db,run}=legacyMigrationFixture(t)
  add(71,'legacy/read.pdf')
  stats.failures=2
  for(let n=0;n<2;n++){
    assert.equal(await run(),0)
    assert.equal(files.size,2)
    assert.equal(db.prepare('SELECT id FROM migration_pending_copies').get().id,'00000001')
    assert.equal(db.prepare('SELECT filePath FROM local_articles').get().filePath,'legacy/read.pdf')
  }
  assert.equal(await run(),1)
  assert.equal(stats.copies,1)
  assert.equal(files.size,1)
  assert.equal(db.prepare('SELECT id FROM attachments').get().id,'00000001')
  assert.equal(db.prepare('SELECT count(*) AS n FROM migration_pending_copies').get().n,0)
})

for(const changed of ['source','copy','missing','renamed']) {
  test('legacy migration releases a stale retry without overwriting conflicting bytes: '+changed,async t=>{
    const {add,files,stats,db,run}=legacyMigrationFixture(t)
    add(71,'legacy/read.pdf')
    stats.failures=1
    assert.equal(await run(),0)
    const old='/private/Storage/00000001/read.pdf',original='/private/legacy/read.pdf'
    if(changed==='missing') files.delete(old)
    else if(changed==='renamed'){
      files.set('/private/legacy/new.pdf',files.get(original))
      files.delete(original)
      db.exec("UPDATE local_articles SET filePath='legacy/new.pdf' WHERE id=71")
    }else files.get(changed==='source'?original:old)[32]=97
    assert.equal(await run(),1)
    assert.equal(stats.copies,2)
    const primary=db.prepare('SELECT * FROM attachments WHERE itemId=71').get()
    assert.equal(primary.id,'00000002')
    assert.equal(files.get('/private/'+primary.relativePath)[32],changed==='source'?97:32)
    assert.equal(db.prepare('SELECT count(*) AS n FROM migration_pending_copies').get().n,0)
    const retained=db.prepare('SELECT * FROM local_articles WHERE id<>71').get()
    if(changed==='missing') assert.equal(retained,undefined)
    else{
      assert.equal('/private/'+retained.filePath,old)
      assert.equal(retained.fileType,'pdf-fragment-known')
      assert.equal(files.get(old)[32],changed==='copy'?97:32)
    }
    assert.equal(await run(),0)
    assert.equal(stats.copies,2)
  })
}

test('legacy migration keeps a multiblock copy across a rollback and reuses it on retry',async t=>{
  const {add,files,stats,db,run}=legacyMigrationFixture(t)
  add(71,'legacy/read.pdf',529*1024)
  db.exec("CREATE TRIGGER reject BEFORE INSERT ON attachments BEGIN SELECT RAISE(ABORT,'busy'); END")
  assert.equal(await run(),0)
  assert.equal(files.size,2)
  assert.equal(db.prepare('SELECT id FROM migration_pending_copies').get().id,'00000001')
  db.exec('DROP TRIGGER reject')
  assert.equal(await run(),1)
  assert.equal(stats.copies,1)
  assert.equal(files.size,2)
  assert.equal(db.prepare('SELECT id FROM attachments').get().id,'00000001')
  assert.equal(db.prepare('SELECT count(*) AS n FROM migration_pending_copies').get().n,0)
})

test('legacy migration preserves originals when an already read 529 KiB source changes with identical stat',async t=>{
  const {add,files,fs,run}=legacyMigrationFixture(t)
  const original='/private/legacy/large.pdf'
  add(1,original,529*1024)
  add(2,'/external/small.pdf')
  const read=fs.readSync
  fs.readSync=(fd,buf)=>{
    if(fd.path.includes('/Storage/') && fd.offset===262144) files.get(original).fill(65,32,256)
    return read(fd,buf)
  }
  assert.equal(await run(),2)
  assert.equal(files.get(original)[32],65)
  assert.equal(files.get('/private/Storage/00000001/large.pdf')[32],32)
  assert.ok(files.has('/external/small.pdf'))
})

for(const mode of ['edit','failed','shared','new primary']) for(const folder of ['Collections','Citeora']) {
  test('legacy migration runs real mirror cleanup twice without deleting originals: '+mode+' '+folder,async t=>{
    const {add,files,db,run,D,StorageService,context,fs,stats}=legacyMigrationFixture(t)
    const f=folder+'/legacy/a.pdf',path='/private/'+f
    add(71,f,mode==='shared'?601:529*1024)
    if(mode==='shared') add(72,'./'+f,601,1)
    if(mode==='failed')StorageService.saveFileToHexStorage=()=>null
    const dirs=new Set(['/private','/private/'+folder,'/private/'+folder+'/legacy'])
    files.set(path+'.tmp',Buffer.alloc(64))
    Object.assign(fs,{
      accessSync:p=>files.has(p)||dirs.has(p),
      lstatSync:p=>({isSymbolicLink:()=>false,isDirectory:()=>dirs.has(p)}),
      listFileSync:p=>[...files.keys(),...dirs].filter(k=>require('node:path').posix.dirname(k)===p)
        .map(k=>k.split('/').pop()),
      rmdirSync:p=>dirs.delete(p),mkdirSync:p=>dirs.add(p),readTextSync:p=>'{}'})
    const S=load(source('services/StorageService'),{hilog,fs,DBHelper:D,
      PreferencesUtil:{getStorageMode:()=>'sandbox'},Attachment:class{}},'StorageService')
    D.queryAllCollections=()=>[]
    D.queryLiteratureItemsKeysetPage=(_,before)=>before?[]:db.prepare("SELECT * FROM local_articles WHERE deletedAt=0").all()
    D.queryAttachmentsByItemIds=()=>new Map([[71,db.prepare('SELECT * FROM attachments WHERE itemId=71').all()]])
    D.queryTagsByArticleIds=D.queryNotesByArticleIds=D.queryCollectionIdsByArticleIds=()=>new Map()
    D.queryTrashedLiteratureItemsPage=offset=>offset?[]:db.prepare('SELECT * FROM local_articles WHERE deletedAt>0').all()
    D.queryAttachmentsByItemId=()=>[]
    S.recoverHeldFiles=S.writeMetadataFile=S.publishItemMirror=()=>true
    StorageService.syncLibraryStructure=S.syncLibraryStructureOnce
    const read=fs.readSync
    fs.readSync=(fd,buf)=>{
      if(mode==='edit' && fd.path.includes('/Storage/') && fd.offset===262144) files.get(path).fill(65,32,256)
      return read(fd,buf)
    }
    if(mode==='new primary'){
      D.recordCloudSyncEvent=noop
      stats.failures=1
      assert.equal(await run(),0)
      files.get(path)[32]=97
      files.set('/private/Storage/22222222/new.pdf',Buffer.from(files.get('/private/Storage/00000001/a.pdf')))
      db.exec("INSERT INTO attachments(id,itemId,fileName,relativePath,fileSize,isPrimary,createdTime) "+
        "VALUES('22222222',71,'new.pdf','Storage/22222222/new.pdf',541696,1,1)")
      assert.equal(await run(),0)
      assert.equal(db.prepare('SELECT filePath FROM local_articles WHERE id=71').get().filePath,'')
    }else assert.equal(await run(),mode==='failed'?0:1)
    assert.ok(!files.has(path+'.tmp'))
    assert.ok(await S.syncLibraryStructureOnce(context))
    assert.equal(files.get(path)[32],mode==='edit'?65:mode==='new primary'?97:32)
    if(mode!=='failed')assert.equal(files.get('/private/Storage/00000001/a.pdf')[32],32)
    else assert.equal(db.prepare('SELECT filePath FROM local_articles WHERE id=71').get().filePath,f)
  })
}

for(const mode of ['marker','different folder','old journal','denied marker','denied directory stat']) {
  test('legacy migration never adopts another staging directory during retry: '+mode,async t=>{
    const {add,files,db,run,D,StorageService,fs}=legacyMigrationFixture(t)
    let root='/A',denied=true
    const S=load(source('services/StorageService'),{hilog,fs,PreferencesUtil:{
      getStorageMode:()=>'external',getStorageUri:()=>root},Attachment:class{}},'StorageService')
    S.externalPermissionHealthy=true
    fs.accessSync=p=>files.has(p)
    const stat=fs.statSync
    fs.statSync=p=>{if(!files.has(p)) throw Object.assign(Error('missing'),{code:13900002});return stat(p)}
    fs.readTextSync=p=>files.get(p).toString()
    S.findManagedExternalAttachmentPath=()=>''
    Object.assign(StorageService,{resolveLegacyFilePath:S.resolveLegacyFilePath,
      resolveIncomingFilePath:S.resolveIncomingFilePath,isExternalStorage:S.isExternalStorage,
      saveFileToHexStorage(id,p,fileName,itemId){
        const relativePath='Storage/'+id+'/'+fileName,bytes=Buffer.from(files.get(p))
        files.set(root+'/.citeora-incoming/'+id+'/'+fileName,bytes)
        return {id,itemId,fileName,relativePath,fileSize:bytes.length,mimeType:'application/pdf',isPrimary:true}
      },
      sha256File:async p=>{
        if(denied){denied=false;throw Error('intermittent read failure')}
        return require('node:crypto').createHash('sha256').update(files.get(p)).digest('hex')
      }})
    add(71,'legacy/read.pdf')
    files.set('/A/legacy/read.pdf',files.get('/private/legacy/read.pdf'))
    const pending='/.citeora-incoming/00000001/read.pdf'
    if(mode==='old journal'){
      db.exec("CREATE TABLE migration_pending_copies(itemId INTEGER PRIMARY KEY, sourcePath TEXT, id TEXT, "+
        "fileName TEXT, relativePath TEXT, fileSize INTEGER); INSERT INTO migration_pending_copies VALUES"+
        "(71,'legacy/read.pdf','00000001','read.pdf','Storage/00000001/read.pdf',601)")
      files.set('/A'+pending,Buffer.from(files.get('/A/legacy/read.pdf')))
      denied=false
      StorageService.generateHexId=()=> '00000002'
    }else{
      assert.equal(await run(),0)
      if(mode==='different folder'){
        root='/B'
        files.set('/B/legacy/read.pdf',Buffer.from(files.get('/A/legacy/read.pdf')))
        files.set('/B'+pending,Buffer.from(files.get('/A'+pending)))
        files.get('/B'+pending)[32]=97
      }else if(mode==='denied marker'||mode==='denied directory stat'){
        const access=fs.accessSync
        let checked=false
        fs.accessSync=p=>{
          if(mode==='denied directory stat'&&p.endsWith('/00000001'))return true
          if(mode==='denied marker'&&p.endsWith('/00000001/metadata.json')){
            checked=true
            throw Object.assign(Error('denied'),{code:13900012})
          }
          return access(p)
        }
        fs.lstatSync=()=>{checked=true;throw Object.assign(Error('offline'),{code:13900012})}
        assert.equal(await run(),0)
        assert.ok(checked)
        assert.equal(db.prepare('SELECT id FROM migration_pending_copies').get().id,'00000001')
        fs.accessSync=access
        fs.lstatSync=()=>({isSymbolicLink:()=>false})
        assert.equal(await run(),1)
        assert.equal((await D.queryPrimaryAttachment(71)).id,'00000001')
        assert.equal(db.prepare('SELECT count(*) n FROM migration_pending_copies').get().n,0)
        return
      }else files.set(root+'/.citeora-incoming/00000001/metadata.json',Buffer.from(JSON.stringify({item:{id:99}})))
    }
    assert.equal(await run(),1)
    const row=db.prepare('SELECT * FROM attachments WHERE itemId=71').get()
    assert.equal(row.id,'00000002')
    assert.equal(S.resolveExternalAttachmentPath(row,true),root+'/.citeora-incoming/00000002/read.pdf')
    assert.equal(db.prepare('SELECT count(*) n FROM local_articles').get().n,1)
    assert.equal(db.prepare('SELECT count(*) n FROM migration_pending_copies').get().n,0)
    assert.equal(db.prepare('SELECT path FROM migration_retained_files').get().path,
      mode==='old journal'?'Storage/00000001/read.pdf':'/A'+pending)
    assert.equal(files.get('/A'+pending)[32],32)
    assert.ok(await D.migrationIdReserved('00000001'))
  })
}

for(const mode of ['new primary','trash restore','hard delete','old missing','path cleared']){
  test('legacy migration retry reconciles changes to the owner: '+mode,async t=>{
    const {add,files,stats,db,run,D,M}=legacyMigrationFixture(t)
    D.recordCloudSyncEvent=noop
    D.notifyLibraryChangedForSync=noop
    add(71,'legacy/read.pdf')
    stats.failures=1
    assert.equal(await run(),0)
    if(mode==='new primary'){
      files.set('/private/Storage/22222222/new.pdf',Buffer.from(files.get('/private/legacy/read.pdf')))
      db.exec("INSERT INTO attachments(id,itemId,fileName,relativePath,fileSize,isPrimary,createdTime) "+
        "VALUES('22222222',71,'new.pdf','Storage/22222222/new.pdf',601,1,1)")
    }
    if(mode==='trash restore') {
      add(72,'legacy/b.pdf')
      await D.moveLiteratureItemToTrash(71)
    }
    if(mode==='hard delete') await D.permanentlyDeleteLiteratureItem(71)
    if(mode==='path cleared') db.exec("UPDATE local_articles SET filePath='' WHERE id=71")
    if(mode==='old missing') files.delete('/private/legacy/read.pdf')
    if(await M.needsMigration())await run()
    if(mode==='old missing'){
      assert.equal(db.prepare('SELECT count(*) n FROM migration_pending_copies').get().n,1)
      assert.equal(await M.needsMigration(),true)
      await run()
    }
    if(mode==='trash restore'){
      assert.equal(await M.needsMigration(),false)
      await D.restoreLiteratureItemFromTrash(71)
      assert.equal(await M.needsMigration(),true)
      assert.equal(await run(),1)
      assert.equal((await D.queryPrimaryAttachment(71)).id,'00000001')
    }else if(mode==='hard delete'||mode==='path cleared'){
      assert.equal(db.prepare('SELECT path FROM migration_retained_files').get().path,
        '/private/Storage/00000001/read.pdf')
    }else{
      const saved=db.prepare('SELECT filePath,fileType FROM local_articles WHERE id<>71').get()
      assert.equal(saved.filePath,'Storage/00000001/read.pdf')
      assert.equal(saved.fileType,'pdf-fragment-known')
    }
    assert.equal(db.prepare('SELECT count(*) n FROM migration_pending_copies').get().n,0)
    assert.ok(files.has('/private/Storage/00000001/read.pdf'))
  })
}

for(const mode of ['pending','retained','trash']) {
  test('legacy migration protects the last sandbox copy during foreground cleanup: '+mode,async t=>{
    const {add,files,stats,db,run,D,fs,context}=legacyMigrationFixture(t)
    add(71,'legacy/read.pdf')
    stats.failures=1
    assert.equal(await run(),0)
    if(mode==='retained')db.exec("UPDATE local_articles set filePath='' where id=71")
    if(mode==='trash')db.exec('UPDATE local_articles set deletedAt=1 where id=71')
    files.delete('/private/legacy/read.pdf')
    const old='/private/Storage/00000001',orphan='/private/Storage/11111111'
    files.set(orphan+'/x.pdf',Buffer.alloc(401))
    const dirs=new Set(['/private/Storage',old,orphan])
    Object.assign(fs,{accessSync:p=>files.has(p)||dirs.has(p),
      lstatSync:p=>({isSymbolicLink:()=>false,isDirectory:()=>dirs.has(p)}),
      listFileSync:p=>[...files.keys(),...dirs].filter(k=>require('node:path').posix.dirname(k)===p)
        .map(k=>k.split('/').pop()),rmdirSync:p=>dirs.delete(p)})
    const S=load(source('services/StorageService'),{hilog,fs,DBHelper:D,
      PreferencesUtil:{getStorageMode:()=>'sandbox'},Attachment:class{}},'StorageService')
    assert.equal(await S.cleanupOrphanedPrivateStorage(context),1)
    assert.deepEqual([...files.keys()],[old+'/read.pdf'])
    assert.equal(await S.cleanupOrphanedPrivateStorage(context),0)
  })
}

for(const mode of ['pending','retained']) {
  test('legacy migration protects a historical HEXID collision when the other owner is deleted: '+mode,async t=>{
    const {add,files,stats,db,run,D,fs,context}=legacyMigrationFixture(t)
    add(71,'legacy/original.pdf')
    stats.failures=1
    await run()
    if(mode==='retained')db.exec("UPDATE local_articles set filePath='' where id=71")
    const dir='/private/Storage/00000001'
    files.set(dir+'/other.pdf',Buffer.alloc(413))
    Object.assign(fs,{accessSync:p=>p===dir||files.has(p),listFileSync:p=>[...files.keys()].filter(k=>k.startsWith(p+'/')),
      rmdirSync:()=>assert.fail('wrapper still in use')})
    const S=load(source('services/StorageService'),{hilog,fs,DBHelper:D,
      PreferencesUtil:{getStorageMode:()=>'sandbox',getStorageUri:()=>''}},'StorageService')
    const other={itemId:72,id:'00000001',fileName:'other.pdf'}
    D.queryAttachmentsByItemId=()=>[other]
    assert.ok(await S.deleteAttachmentFiles(other,context))
    assert.ok(!files.has(dir+'/other.pdf'))
    assert.ok(files.get(dir+'/original.pdf').equals(files.get('/private/legacy/original.pdf')))
  })
}

test('legacy migration publishes later rows when only the superseded staging directory is offline',async t=>{
  const {add,stats,db,run,D,StorageService}=legacyMigrationFixture(t)
  D.recordCloudSyncEvent=noop
  add(71,'legacy/read.pdf')
  stats.failures=1
  await run()
  add(72,'legacy/b.pdf')
  db.exec("INSERT INTO attachments(id,itemId,fileName,relativePath,fileSize,isPrimary,createdTime) "+
    "VALUES('22222222',71,'new.pdf','Storage/22222222/new.pdf',601,1,1)")
  const check=StorageService.resolveIncomingFilePath
  let published=0
  StorageService.syncLibraryStructure=()=>{published++;return true}
  StorageService.resolveIncomingFilePath=(p,...args)=>{
    if(p.includes('00000001'))throw Error('offline')
    return check(p,...args)
  }
  assert.equal(await run(),1)
  assert.equal(published,1)
  assert.equal((await D.queryPrimaryAttachment(72)).id,'00000002')
  assert.equal(stats.done,false)
  assert.equal(db.prepare('SELECT itemId FROM migration_pending_copies').get().itemId,71)
  StorageService.resolveIncomingFilePath=check
  await run()
  assert.equal(stats.done,true)
  assert.equal(db.prepare('SELECT count(*) n FROM migration_pending_copies').get().n,0)
})

for(const mode of ['denied','access false','missing','transient ENOENT','interrupted ENOENT']) {
  test('legacy migration separates recovery only on confirmed loss of the original: '+mode,async t=>{
    const {add,files,stats,db,run,D,StorageService,fs}=legacyMigrationFixture(t)
    add(71,'legacy/read.pdf')
    stats.failures=1
    assert.equal(await run(),0)
    let offline=true
    const path='/private/legacy/read.pdf',stat=fs.statSync
    if(mode==='missing')files.delete(path)
    fs.accessSync=p=>!(offline&&p===path)&&files.has(p)
    fs.statSync=p=>{
      if(!files.has(p)||(offline&&p===path&&mode.endsWith('ENOENT')))throw Object.assign(Error('missing'),{code:13900002})
      if(offline&&p===path&&mode==='denied')throw Object.assign(Error('denied'),{code:13900012})
      return stat(p)
    }
    const S=load(source('services/StorageService'),{hilog,fs,DBHelper:D,
      PreferencesUtil:{getStorageMode:()=>'sandbox'},Attachment:class{}},'StorageService')
    Object.assign(StorageService,{resolveLegacyFilePath:S.resolveLegacyFilePath,legacySourceMissing:S.legacySourceMissing})
    assert.equal(await run(),0)
    assert.equal(db.prepare('SELECT count(*) n FROM local_articles').get().n,1)
    if(mode==='missing'){
      assert.equal(await run(),0)
      assert.equal(db.prepare('SELECT count(*) n FROM local_articles').get().n,2)
      assert.equal(db.prepare("SELECT filePath FROM local_articles WHERE fileType='pdf-fragment-known'").get().filePath,
        'Storage/00000001/read.pdf')
      return
    }
    if(mode==='interrupted ENOENT'){
      const missing=fs.statSync
      fs.statSync=p=>{if(p===path)throw Object.assign(Error('denied'),{code:13900012});return missing(p)}
      assert.equal(await run(),0)
      fs.statSync=missing
      assert.equal(await run(),0)
      assert.equal(db.prepare('SELECT count(*) n FROM local_articles').get().n,1)
    }
    offline=false
    assert.equal(await run(),1)
    assert.equal((await D.queryPrimaryAttachment(71)).id,'00000001')
    assert.equal(stats.copies,1)
  })
}

for(const variant of ['unchanged','renamed','new note','edited bytes','published','late edit','rollback']){
  test('legacy migration reclaims only an unchanged automatic recovery after repeated ENOENT: '+variant,async t=>{
    const f=legacyMigrationFixture(t)
    const {add,files,stats,db,run,D,StorageService}=f
    add(71,'legacy/read.pdf')
    stats.failures=1
    await run()
    const original='/private/legacy/read.pdf',copy='/private/Storage/00000001/read.pdf',bytes=files.get(original)
    files.delete(original)
    for(let i=0;i<3;i++)assert.equal(await run(),0)
    const recovery=db.prepare('SELECT * FROM local_articles WHERE id<>71').get()
    assert.equal(recovery.fileType,'pdf-fragment-known')
    assert.equal('/private/'+recovery.filePath,copy)
    assert.equal(db.prepare('SELECT count(*) n FROM local_articles').get().n,2)
    if(variant==='renamed')db.prepare("UPDATE local_articles SET title='Important' WHERE id=?").run(recovery.id)
    if(variant==='new note')db.prepare("INSERT INTO notes(articleId,content) VALUES(?,'my note')").run(recovery.id)
    if(variant==='edited bytes')files.get(copy)[32]=97
    if(variant==='published')db.prepare("INSERT INTO item_sync_keys(itemId,syncKey) VALUES(?,'published')").run(recovery.id)
    if(variant==='late edit'){
      const digest=StorageService.sha256File
      StorageService.sha256File=async(p,...args)=>{
        if(p===copy)db.prepare("UPDATE local_articles SET title='Important' WHERE id=?").run(recovery.id)
        return digest(p,...args)
      }
    }
    if(variant==='rollback')db.exec("CREATE TRIGGER reject BEFORE INSERT ON attachments BEGIN SELECT RAISE(ABORT,'busy');END")
    files.set(original,bytes)
    if(variant==='late edit'||variant==='rollback'){
      assert.equal(await run(),0)
      assert.ok(files.has(copy))
      assert.equal(db.prepare('SELECT count(*) n FROM local_articles').get().n,2)
      if(variant==='rollback')db.exec('DROP TRIGGER reject')
    }
    assert.equal(await run(),1)
    const reusable=['unchanged','rollback'].includes(variant)
    assert.equal((await D.queryPrimaryAttachment(71)).id,reusable?'00000001':'00000002')
    assert.equal(stats.copies,reusable?1:2)
    assert.equal(db.prepare('SELECT count(*) n FROM local_articles').get().n,reusable?1:2)
    assert.equal(db.prepare('SELECT count(*) n FROM cloud_sync_events WHERE itemId=?').get(recovery.id).n,reusable?0:1)
    assert.equal(db.prepare('SELECT count(*) n FROM migration_recoveries').get().n,0)
    assert.equal(files.get(copy)[32],variant==='edited bytes'?97:32)
    if(variant==='new note')assert.equal(db.prepare('SELECT content FROM notes WHERE articleId=?').get(recovery.id).content,'my note')
  })
}

function sandboxCleanup(fixture){
  const {files,fs,D}=fixture
  const dirs=new Set(['/private/Storage',...Array.from(files.keys(),x=>require('node:path').posix.dirname(x))])
  Object.assign(fs,{accessSync:p=>files.has(p)||dirs.has(p),
    lstatSync:p=>({isSymbolicLink:()=>false,isDirectory:()=>dirs.has(p)}),
    listFileSync:p=>[...files.keys(),...dirs].filter(k=>require('node:path').posix.dirname(k)===p)
      .map(k=>k.split('/').pop()),rmdirSync:p=>dirs.delete(p)})
  return load(source('services/StorageService'),{hilog,fs,DBHelper:D,
    PreferencesUtil:{getStorageMode:()=>'sandbox',getStorageUri:()=>''},Attachment:class{}},'StorageService')
}

for(const folder of ['abcdefab','temp_abc','temp_abc/recovered','temp_abc/sub/Storage/1234abcd'])test('legacy migration protects superseded original in Storage/'+folder,async t=>{
  const f=legacyMigrationFixture(t)
  const {add,files,stats,db,run,D,context}=f
  D.recordCloudSyncEvent=noop
  const path='/private/Storage/'+folder+'/read.pdf'
  add(71,path,529*1024)
  stats.failures=1
  assert.equal(await run(),0)
  files.set('/private/Storage/22222222/new.pdf',Buffer.from(files.get(path)))
  files.get(path)[32]=97
  db.exec("INSERT INTO attachments(id,itemId,fileName,relativePath,fileSize,isPrimary,createdTime) "+
    "VALUES('22222222',71,'new.pdf','Storage/22222222/new.pdf',541696,1,1)")
  await run()
  assert.equal(db.prepare('SELECT filePath FROM local_articles WHERE id=71').get().filePath,'')
  assert.ok(await D.migrationIdReserved(folder.split('/')[0]))
  const parts=folder.split('/')
  for(let n=1;n<parts.length;n++)files.set('/private/Storage/'+parts.slice(0,n).join('/')+'/other.pdf',Buffer.alloc(120))
  const S=sandboxCleanup(f)
  assert.equal(await S.cleanupOrphanedPrivateStorage(context),0)
  assert.equal(files.get(path)[32],97)
  assert.equal(files.get('/private/Storage/00000001/read.pdf')[32],32)
})

for(const mode of ['same root','other root','case-sensitive root','legacy path'])test('legacy migration scopes shared ID preservation by physical root: '+mode,async t=>{
  const f=legacyMigrationFixture(t)
  const {add,files,stats,db,run,D,context}=f
  const id='00000001',path='/private/Storage/'+id+'/read.pdf'
  const otherRoot=mode==='other root'||mode==='case-sensitive root'
  const remote=(mode==='case-sensitive root'?'/Private/Storage/':'/A/.citeora-incoming/')+id+'/read.pdf'
  if(mode==='legacy path'){
    add(71,'Storage/'+id+'/read.pdf',601,1)
    await run()
  }else{
    add(71,'legacy/read.pdf')
    stats.failures=1
    await run()
    if(otherRoot){
      files.set(remote,files.get(path))
      files.set(path,Buffer.alloc(417,110))
      db.prepare('UPDATE migration_pending_copies SET copyPath=? WHERE itemId=71').run(remote)
    }
    db.exec("UPDATE local_articles set filePath='' where id=71")
  }
  const other={itemId:72,id,fileName:mode==='legacy path'?'other.pdf':'read.pdf'}
  if(mode==='legacy path')files.set('/private/Storage/'+id+'/other.pdf',Buffer.alloc(417))
  const S=sandboxCleanup(f)
  D.queryAttachmentsByItemId=()=>[other]
  assert.ok(await S.deleteAttachmentFiles(other,context))
  assert.equal(files.has(path),!otherRoot)
  if(otherRoot){
    assert.equal(files.get(remote).length,601)
    files.set(path,Buffer.alloc(110))
    assert.equal(await sandboxCleanup(f).cleanupOrphanedPrivateStorage(context),1)
    assert.equal(files.has(path),false)
    assert.equal(files.get(remote).length,601)
  }else assert.equal(files.get(path).length,601)
})

for(const path of ['Storage/abcdefab/read.pdf','Storage/temp_abc/read.pdf']){
  test('legacy migration releases the reservation only after a successful private unlink: '+path,async t=>{
    for(const busy of [false,true]){
      const f=legacyMigrationFixture(t)
      const {add,files,fs,db,run,D,context}=f
      const old='/private/'+path
      add(71,old)
      const S=sandboxCleanup(f)
      if(busy)fs.unlinkSync=()=>{throw Error('busy')}
      assert.equal(await run(),1)
      assert.equal(files.has(old),busy)
      assert.equal(await D.migrationIdReserved(path.split('/')[1]),busy)
      assert.equal(db.prepare("SELECT count(*) n FROM migration_retained_files WHERE path=?").get(old).n,busy?1:0)
      assert.equal(await S.cleanupOrphanedPrivateStorage(context),busy?0:1)
    }
  })
}

test('legacy migration distinguishes URI-encoded ID segments from suffixes',async t=>{
  for(const name of ['%61bcdefab','xabcdefab','temp_abcdefab']){
    const f=legacyMigrationFixture(t)
    const {add,files,run,D,context}=f
    add(71,'file:///private/Storage/'+name+'/read.pdf',601,1)
    f.db.exec("INSERT INTO local_articles(title,filePath,deletedAt) VALUES('percent','file:///private/Storage/xabcdefab/90%.pdf',1)")
    await run()
    const reserved=name.startsWith('%')
    const path='/private/Storage/abcdefab/read.pdf'
    if(!reserved)files.set(path,Buffer.alloc(417))
    const S=sandboxCleanup(f)
    S.uriToPath=f.StorageService.uriToPath
    assert.equal(await D.migrationIdReserved('abcdefab'),reserved)
    await S.cleanupOrphanedPrivateStorage(context)
    assert.equal(files.has(path),reserved)
    assert.ok(files.has('/private/Storage/'+decodeURIComponent(name)+'/read.pdf'))
  }
})

test('legacy migration upgrades a previously misindexed nested Storage reservation',async t=>{
  const f=legacyMigrationFixture(t)
  const {files,db,D,context}=f
  const path='/private/Storage/temp_abc/sub/Storage/1234abcd/data.pdf'
  files.set(path,Buffer.alloc(500))
  for(const name of ['','/sub','/sub/Storage'])files.set('/private/Storage/temp_abc'+name+'/other.pdf',Buffer.alloc(100))
  db.exec("CREATE TABLE migration_retained_files(path TEXT PRIMARY KEY,id TEXT,itemId INTEGER)")
  db.prepare("INSERT INTO migration_retained_files(path,id,itemId) VALUES(?,'1234abcd',71)").run(path)
  await D.prepareMigrationCopies()
  assert.ok(await D.migrationIdReserved('temp_abc'))
  assert.equal(await sandboxCleanup(f).cleanupOrphanedPrivateStorage(context),0)
  assert.ok(files.has(path))
})

for(const wrapper of ['.citeora-incoming','.citeora-trash'])for(const segment of ['','./','/','tmp/../']){
  test('private orphan cleanup protects the outer directory of a nested retained wrapper: '+wrapper+' '+segment,async t=>{
    const f=legacyMigrationFixture(t)
    const {files,D,context}=f
    const folder='/private/Storage/temp_abc'
    const path=folder+'/'+wrapper+'/1234abcd/main.pdf.citeora-recovery-123-0'
    files.set(path,Buffer.alloc(500))
    for(const dir of [folder,folder+'/'+wrapper])files.set(dir+'/other.pdf',Buffer.alloc(100))
    await D.prepareMigrationCopies()
    const recorded=path.replace('/Storage/','/Storage/'+segment)
    await D.retainMigrationFallback(recorded)
    assert.ok((await D.migrationReservedPaths('1234abcd')).has(recorded))
    assert.ok((await D.migrationReservedPaths('temp_abc',0,true)).has(recorded))
    assert.equal(await sandboxCleanup(f).cleanupOrphanedPrivateStorage(context),0)
    assert.ok(files.has(path))
  })
}

for(const suffix of ['temp_abc/other.pdf','temp_abc/../other.pdf','sub/Storage/temp_abc/other.pdf']){
  test('private orphan cleanup protects only the actual relative Storage ancestor: '+suffix,async t=>{
    const f=legacyMigrationFixture(t)
    const {files,D,context}=f
    const journal='Storage/76543210/'+suffix
    const actual=require('node:path').posix.normalize('/private/'+journal)
    const orphan='/private/Storage/temp_abc/other.pdf'
    files.set(actual,Buffer.alloc(500))
    files.set('/private/Storage/76543210/keep.pdf',Buffer.alloc(100))
    files.set(orphan,Buffer.alloc(120))
    await D.prepareMigrationCopies()
    await D.retainMigrationFallback(journal)
    assert.equal(await sandboxCleanup(f).cleanupOrphanedPrivateStorage(context),1)
    assert.equal(files.has(orphan),false)
    assert.ok(files.has(actual))
  })
}

test('legacy migration indexes isolated external duplicates without assuming their content',async t=>{
  const {db,D}=legacyMigrationFixture(t)
  const file='/mock/.citeora-incoming/abcdefab/main.pdf.citeora-recovery-123-0'
  const nested='/mock/Storage/abcdef1a/.citeora-trash/abcdefab/main.pdf.citeora-recovery-124-0'
  db.exec("CREATE TABLE migration_retained_files(path TEXT PRIMARY KEY,id TEXT,itemId INTEGER)")
  db.prepare("INSERT INTO migration_retained_files(path,id,itemId) VALUES(?,'',0)").run(file)
  db.prepare("INSERT INTO migration_retained_files(path,id,itemId) VALUES(?,'abcdef1a',0)").run(nested)
  await D.prepareMigrationCopies()
  assert.ok((await D.migrationReservedPaths('abcdefab')).has(file))
  assert.ok((await D.migrationReservedPaths('abcdefab')).has(nested))
  assert.equal((await D.migrationReservedPaths('abcdef1a')).has(nested),false)
  const record=db.prepare("SELECT duplicateOwner,duplicateDigest FROM migration_retained_files WHERE path=?").get(file)
  assert.equal(record.duplicateOwner,0)
  assert.equal(record.duplicateDigest,'')
})

test('legacy migration preserves a different case-sensitive file on primary replacement',async t=>{
  const f=legacyMigrationFixture(t)
  const {add,files,run,D,context,db}=f
  D.recordCloudSyncEvent=noop
  const old='/private/Storage/abcdefab/read.pdf',newer='/private/Storage/abcdefab/READ.pdf'
  add(71,old)
  files.set(newer,Buffer.alloc(500))
  db.exec("INSERT INTO attachments(id,itemId,fileName,relativePath,fileSize,isPrimary,createdTime) "+
    "VALUES('abcdefab',71,'READ.pdf','Storage/abcdefab/READ.pdf',500,1,1)")
  await run()
  assert.ok(await sandboxCleanup(f).deleteAttachmentFiles(await D.queryPrimaryAttachment(71),context))
  assert.equal(files.has(newer),false)
  assert.equal(files.get(old).length,601)
})

test('legacy migration protects the private owner even when another article has a verified external mirror',async t=>{
  const f=legacyMigrationFixture(t)
  const {add,files,run,context,db}=f
  const path='/private/Storage/abcdefab/read.pdf',external='/A/Group/abcdefab/read.pdf'
  add(71,path,601,1)
  await run()
  files.set(external,Buffer.from(files.get(path)))
  db.exec("INSERT INTO local_articles(id,title,deletedAt) VALUES(72,'active',0);"+
    "INSERT INTO attachments(id,itemId,fileName,relativePath,fileSize,isPrimary,createdTime) "+
    "VALUES('abcdefab',72,'read.pdf','Storage/abcdefab/read.pdf',601,1,1)")
  const S=sandboxCleanup(f)
  Object.assign(S,{isExternalStorage:()=>true,resolveExternalAttachmentPath:()=>external,
    filesMatchBySha256:(a,b)=>files.get(a).equals(files.get(b))})
  assert.equal(await S.cleanupOrphanedPrivateStorage(context),0)
  assert.ok(files.has(path))
  db.exec("UPDATE local_articles SET filePath='' WHERE id=71")
  await S.cleanupOrphanedPrivateStorage(context)
  assert.equal(files.has(path),false)
  assert.equal(files.get(external).length,601)
})

test('legacy migration skips a reserved HEXID and refuses to overwrite an unregistered copy',async t=>{
  const {add,files,stats,db,run,D,StorageService,fs,context}=legacyMigrationFixture(t)
  const dirs=new Set(['/private'])
  fs.accessSync=p=>dirs.has(p)||files.has(p)
  fs.mkdirSync=p=>dirs.add(p)
  const stat=fs.statSync
  fs.statSync=p=>{if(!files.has(p)) throw Object.assign(Error('missing'),{code:13900002});return stat(p)}
  fs.copyFileSync=(from,to)=>files.set(to,Buffer.from(files.get(from)))
  let i=0
  const S=load(source('services/StorageService'),{hilog,fs,PreferencesUtil:{getStorageMode:()=>'sandbox'},
    Attachment:class{},DBHelper:D,Math:{floor:Math.floor,random:()=>++i<=8?1/256:2/256}},'StorageService')
  Object.assign(StorageService,{generateHexId:S.generateHexId,saveFileToHexStorage:S.saveFileToHexStorage})
  add(71,'legacy/read.pdf')
  add(72,'other/read.pdf')
  files.get('/private/other/read.pdf')[32]=98
  stats.failures=1
  const sha=StorageService.sha256File
  StorageService.sha256File=async p=>{if(stats.failures&&p.includes('/Storage/'))files.get(p)[32]=97;return sha(p)}
  assert.equal(await run(),1)
  assert.equal(db.prepare('SELECT id FROM migration_pending_copies').get().id,'01010101')
  assert.equal((await D.queryPrimaryAttachment(72)).id,'02020202')
  assert.equal(await S.saveFileToHexStorage('01010101','/private/legacy/read.pdf','read.pdf',72,context),null)
  assert.equal(files.get('/private/Storage/01010101/read.pdf')[32],97)
  assert.equal(files.get('/private/Storage/02020202/read.pdf')[32],98)
})

test('sandbox migration keeps the primary path and a supplement cannot mask a damaged primary',async t=>{
  for(const reversed of [true,false]){
    const {st,row,b,ctx,docs,index,dir,dest}=storageMigration(t)
    const supp={...row,isPrimary:false,id:'deadcafe',fileName:'supp.pdf',relativePath:'Storage/deadcafe/supp.pdf'}
    let path=''
    b.queryAllAttachments=()=>reversed?[supp,row]:[row,supp]
    b.updateLocalArticleFilePath=(id,p)=>{path=p}
    await index()
    docs.set(dir+'/metadata.json',JSON.stringify({item:{id:1},attachments:[row,supp],notes:[]}))
    docs.set(dest,'A'.repeat(320))
    docs.set(dir+'/supp.pdf','B'.repeat(320))
    const result=await st.migrateToSandbox(ctx)
    assert.ok(result.success)
    assert.equal(result.migrated,2)
    assert.equal(path,row.relativePath)
    assert.equal(st.resolveLegacyFilePath(supp.relativePath,ctx,row.id),'')
    assert.equal(st.resolveLegacyFilePath(row.relativePath,ctx,row.id),ctx.filesDir+'/'+row.relativePath)
    assert.equal(st.resolveLegacyFilePath(supp.relativePath,ctx),ctx.filesDir+'/'+supp.relativePath)
  }
})

for (const healthy of [true,false]) test('migration skips short copies, healthy alternative: '+healthy,async t=>{
  const {st,ctx,marker,docs,index,dest,dir,rel,row}=storageMigration(t)
  await index([rel,'补/abcdefab'])
  docs.set(dir+'/metadata.json',marker)
  docs.set(dest,'T'.repeat(234))
  if(healthy){
    docs.set('/mock/补/abcdefab/metadata.json',marker)
    docs.set('/mock/补/abcdefab/main.pdf','G'.repeat(320))
  }
  const result=await st.migrateToSandbox(ctx)
  assert.equal(result.success,healthy)
  assert.equal(docs.get('/private/'+row.relativePath),healthy?'G'.repeat(320):undefined)
  assert.equal(docs.get(dest),'T'.repeat(234))
})

for(const external of [false,true])for(const changed of [true,false])
test('storage switch accounts for retired mirrors, changed: '+changed+', external: '+external,async t=>{
  const {st,root,ctx,marker,docs,index,dest,dir,rel,b}=storageMigration(t)
  const retired='old/abcdefab'
  await index([rel],[retired])
  docs.set(dir+'/metadata.json',marker)
  docs.set(dest,'T'.repeat(320))
  docs.set(root+'/'+retired+'/metadata.json',marker)
  docs.set(root+'/'+retired+'/main.pdf',(changed?'G':'T').repeat(320))
  const result=external?await st.migrateStorageLocation('/next',ctx):await st.migrateToSandbox(ctx)
  assert.ok(result.success)
  assert.equal(result.oldDataRemoved,!changed)
  if(external)assert.equal(docs.get('/next/'+rel+'/main.pdf'),'T'.repeat(320))
  assert.equal(docs.has(root+'/'+retired+'/main.pdf'),changed)
  assert.deepEqual(b.queryExternalManagedPathsSync(root,'retired'),changed?[retired]:[])
})

test('inaccessible ownership markers never permit legacy hex fallback',async t=>{
  const {st,ctx,dir,dest,docs,index,fs,row}=storageMigration(t)
  await index()
  docs.set(dir+'/metadata.json',JSON.stringify({item:{id:99}}))
  docs.set(dest,'user'.repeat(80))
  const access=fs.accessSync
  fs.accessSync=p=>{if(p===dir+'/metadata.json')throw Object.assign(Error('no access'),{code:13900012});return access(p)}
  assert.equal(st.resolveExternalAttachmentPath(row),'')
  assert.equal(st.getBrowsableAttachmentFolderUri(row),'')
  assert.equal(st.resolveAttachmentPathForLocation(row,'external','/mock',ctx),'')
  assert.throws(()=>st.resolveExternalAttachmentPath(row,true),/no access/)
})

test('a denied marker lookup cannot be mistaken for an available publication folder',async t=>{
  const {st,ctx,fs,docs,dir,inc}=storageMigration(t)
  const marker=dir+'/metadata.json'
  docs.set(inc,'a'.repeat(320))
  docs.set(marker,'{"item":{"id":99}}')
  const access=fs.accessSync,stat=fs.statSync
  fs.accessSync=p=>p!==marker&&access(p)
  fs.statSync=p=>{
    if(p===marker)throw Object.assign(Error('no access'),{code:13900012})
    return stat(p)
  }
  assert.equal(await st.syncLibraryStructure(ctx),false)
  assert.equal(docs.get(marker),'{"item":{"id":99}}')
  assert.equal(docs.get(inc),'a'.repeat(320))
})

for(const phase of ['copy','verify','unreadable'])
test('failed publication cannot claim or roll back a concurrent supplement edit during '+phase,async t=>{
  const {st,restart,b,root,ctx,row,dir,rel,dest,inc,marker,fs,docs,index}=storageMigration(t)
  await index()
  docs.set(dir+'/metadata.json',marker);docs.set(dest,'T'.repeat(320))
  const supp={...row,isPrimary:false,id:'deadcafe',fileName:'supp.pdf',relativePath:'Storage/deadcafe/supp.pdf'}
  const sourcePath=root+'/.citeora-incoming/deadcafe/supp.pdf',target=dir+'/supp.pdf'
  docs.set(sourcePath,'A'.repeat(320))
  b.queryAttachmentsByItemIds=()=>new Map([[1,[row,supp]]]);b.queryAllAttachmentsAfterId=id=>!id?[row,supp]:[];b.queryAttachmentsByItemId=()=>[row,supp]
  const copy=fs.copyFile, match=st.filesMatchBySha256, sha=st.sha256File
  fs.copyFile=(p,q)=>{if(phase==='copy'&&p===sourcePath)docs.set(target,'U'.repeat(320));copy(p,q)}
  st.filesMatchBySha256=(p,q)=>{
    if(q===target){
      docs.set(target,'U'.repeat(320))
      if(phase==='unreadable')st.sha256File=()=>{throw Error('locked')}
    }
    return match(p,q)
  }
  assert.equal(await st.syncLibraryStructure(ctx),false)
  st.sha256File=sha
  if(phase!=='unreadable'){
    assert.deepEqual(JSON.parse(docs.get(dir+'/metadata.json')).attachments.map(r=>r.id),[row.id])
    assert.equal(st.resolveAttachmentPath(supp,ctx),sourcePath)
  }
  const {svc,Exec}=load(source('services/LibraryTransferService').replace(/^import [\s\S]*? from '[^'\r\n]+'\s*$/gm,''),{DBHelper:b,hilog,StorageService:st},'({svc:LibraryTransferService,Exec:ImportExecutionState})')
  const x=new Exec()
  x.session.createdAttachments.push(supp)
  b.deleteAttachment=id=>{b.queryAttachmentsByItemId=()=>[row];b.queryAttachmentsByItemIds=()=>new Map([[1,[row]]]);b.queryAllAttachmentsAfterId=id=>!id?[row]:[]}
  assert.equal(await svc.rollbackImportSession(x.session,ctx),true)
  assert.equal(docs.get(target),'U'.repeat(320))
  assert.ok(!docs.has(sourcePath))
})

// Most storage fixtures mock hashing. Exercise the real digest and revision
// cache when authorizing size changes, including in the trash.
function useRevisionScanner(t,st,docs,readLimit){
  const history=revisionHistory(t,readLimit),scanner=history.restart()
  st.sha256File=(p,...args)=>{history.docs.set(p,docs.get(p));return scanner.sha256File(p,...args)}
  st.verifyPdfRevision=scanner.verifyPdfRevision
  return history
}

test('a larger managed PDF is removable after verified trash migration' ,async t=>{
  const {st,restart,b,root,ctx,row,dir,rel,dest,inc,marker,fs,docs,index}=storageMigration(t)
  trackPurgeInodes(fs)
  await index()
  const {initial}=useRevisionScanner(t,st,docs)
  assert.ok(initial.length>row.fileSize)
  docs.set(dir+'/metadata.json',marker);docs.set(dest,initial)
  let trashed=false,deleted=false
  Object.assign(b,{queryAttachmentsByItemId:()=>deleted?[]:[row],queryAllAttachmentsAfterId:id=>!deleted&&!id?[row]:[],queryLiteratureItemsKeysetPage:(_,last)=>!last&&!trashed?[{id:1,dateAdded:1}]:[],queryTrashedLiteratureItemsPage:off=>!off&&trashed&&!deleted?[{id:1,deletedAt:10}]:[],moveLiteratureItemToTrash:()=>{trashed=true},queryLiteratureItemById:()=>({id:1,deletedAt:10}),permanentlyDeleteLiteratureItem:()=>deleted=true})
  const trash=load(source('services/TrashService'),{hilog,StorageService:st,DBHelper:b,PdfTextCache:{remove:()=>{}}},'TrashService')
  assert.ok(await trash.moveToTrash(1,ctx))
  assert.equal(row.fileSize,initial.length)
  assert.ok(await trash.permanentlyDelete(1,ctx))
  assert.deepEqual(b.queryExternalManagedPathsSync(root,'retired'),[])
  assert.ok(!docs.has(dest))
  assert.ok(![...docs.keys()].some(path=>path.endsWith('.pdf')))
})

for(const changed of [false,true]) test('interrupted publication rollback retains only divergent user copies '+changed,async t=>{
  const {st,restart,b,root,ctx,row,dir,rel,dest,inc,marker,fs,docs,index}=storageMigration(t)
  docs.set(inc,'a'.repeat(320))
  const match=st.filesMatchBySha256
  st.filesMatchBySha256=(p,q)=>q!==dest&&match(p,q)
  assert.equal(await st.syncLibraryStructure(ctx),false)
  assert.deepEqual(b.queryExternalManagedPathsSync(root,'retired'),[rel])
  assert.equal(docs.get(dest),docs.get(inc))
  if(changed)docs.set(dest,'u'.repeat(320))
  b.queryAttachmentsByItemId=()=>[row]
  assert.ok(await st.deleteAttachmentFiles(row,ctx))
  b.queryAttachmentsByItemId=()=>[];b.queryLiteratureItemsKeysetPage=()=>[];b.queryAllAttachmentsAfterId=()=>[]
  for(let i=0;i<2;i++)assert.ok(await restart().syncLibraryStructure(ctx))
  assert.deepEqual(b.queryExternalManagedPathsSync(root,'retired'),changed?[rel]:[])
  assert.equal(docs.get(dest),changed?'u'.repeat(320):undefined)
  assert.ok(!docs.has(inc))
})

test('legacy paths cannot bypass external ownership on double click' ,async t=>{
  const {st,restart,b,root,ctx,row,dir,rel,dest,inc,marker,fs,docs,index}=storageMigration(t)
  await index()
  const legacy=root+'/'+row.relativePath
  docs.set(legacy,'G'.repeat(320))
  docs.set(root+'/Storage/abcdefab/metadata.json',JSON.stringify({item:{id:99},attachments:[]}))
  Object.assign(b,{queryLiteratureItemById:()=>({id:1,filePath:row.relativePath}),queryPrimaryAttachment:()=>row,queryCollectionIdsByArticleId:()=>[]})
  assert.equal(st.resolveAttachmentPath(row,ctx),'')
  assert.equal(st.resolveLegacyFilePath(row.relativePath,ctx,row.id,false,1),'')
  const f=fixture(t,true)
  f.db.prepare("INSERT INTO local_articles(title,filePath) VALUES(?,?)").run("here",row.relativePath)
  f.DBHelper.queryPrimaryAttachment=()=>row
  const stats=[]
  Object.assign(f.StorageService,{resolveAttachmentPath:(a)=>st.resolveAttachmentPath(a,ctx),resolveLegacyFilePath:(p,c,...args)=>st.resolveLegacyFilePath(p,ctx,...args),stat:p=>{stats.push(p);return fs.statSync(p)}})
  const notices=[]
  f.page.showToast=m=>notices.push(m)
  await f.page.handleLocalArticleDoubleClick(1)
  assert.deepEqual(stats,[])
  assert.equal(f.row(1).readStatus,0)
  docs.set(root+'/Storage/abcdefab/metadata.json',marker)
  assert.equal(st.resolveLegacyFilePath(row.relativePath,ctx,row.id,false,1),legacy)
})

test('compacted PDF size is accepted only with readable header and trailer' ,async t=>{
  const {st,restart,b,root,ctx,row,dir,rel,dest,inc,marker,fs,docs,index}=storageMigration(t)
  await index()
  const {initial,edited}=useRevisionScanner(t,st,docs)
  row.fileSize=initial.length
  assert.ok(edited.length<row.fileSize)
  docs.set(dest,edited)
  docs.set(dir+'/metadata.json',marker)
  b.queryPrimaryAttachment=()=>row
  assert.ok(st.hasPdfEnvelope(dest))
  assert.ok(await st.isAttachmentPublished(1,row.id,ctx,edited.length))
  assert.ok(await st.syncLibraryStructure(ctx))
  assert.equal(row.fileSize,edited.length)
  assert.equal(docs.get(dest),edited)
  docs.set(dest,edited.slice(0,-6))
  assert.equal(st.hasPdfEnvelope(dest),false)
  fs.readSync=()=>0
  assert.throws(()=>st.hasPdfEnvelope(dest),/Incomplete PDF inspection/)
})

test('a PDF marker straddling a read or scan boundary never permits overwriting an edit',t=>{
  const {st,docs,dest}=storageMigration(t)
  for(const padding of [4092,4100,8190,65531,65532,65535,65536,70000]){
    docs.set(dest,'%PDF-1.6\n'+'X'.repeat(350)+'\n%%EOF'+' '.repeat(padding))
    if(padding<=65531)assert.ok(st.hasPdfEnvelope(dest))
    assert.ok(st.mayContainEditedPdf(dest))
  }
})

for(const changed of [false,true])test('rollback after staging cleanup respects later edits, changed '+changed,async t=>{
  const {st,b,root,ctx,row,dir,dest,marker,docs,index}=storageMigration(t)
  await index()
  docs.set(dir+'/metadata.json',marker);docs.set(dest,'T'.repeat(320))
  const supp={...row,isPrimary:false,id:'deadcafe',fileName:'supp.pdf',relativePath:'Storage/deadcafe/supp.pdf'}
  const sourcePath=root+'/.citeora-incoming/deadcafe/supp.pdf',target=dir+'/supp.pdf'
  docs.set(sourcePath,'A'.repeat(320))
  b.queryAttachmentsByItemIds=()=>new Map([[1,[row,supp]]]);b.queryAllAttachmentsAfterId=id=>!id?[row,supp]:[];b.queryAttachmentsByItemId=()=>[row,supp]
  b.queryAttachmentById=id=>id===row.id?row:supp
  assert.ok(await st.syncLibraryStructure(ctx))
  assert.equal(docs.has(sourcePath),false)
  const expected=st.sha256File(target)
  if(changed)docs.set(target,'U'.repeat(320))
  const {svc,Exec}=load(source('services/LibraryTransferService').replace(/^import [\s\S]*? from '[^'\r\n]+'\s*$/gm,''),{DBHelper:b,hilog,StorageService:st},'({svc:LibraryTransferService,Exec:ImportExecutionState})')
  const x=new Exec()
  x.session.createdAttachments.push(supp)
  x.session.createdDigests?.set(supp.id,expected)
  b.deleteAttachment=id=>{b.queryAttachmentsByItemId=()=>[row];b.queryAttachmentsByItemIds=()=>new Map([[1,[row]]]);b.queryAllAttachmentsAfterId=id=>!id?[row]:[]}
  assert.equal(await svc.rollbackImportSession(x.session,ctx),!changed)
  assert.equal(docs.get(target),changed?'U'.repeat(320):undefined)
  assert.equal(b.queryAttachmentsByItemId().length,changed?2:1)
})

for(const changed of [false,true])test('second marker failure is retryable without deleting a changed PDF, changed '+changed,async t=>{
  const {st,restart,ctx,inc,dest,dir,fs,docs}=storageMigration(t)
  docs.set(inc,'a'.repeat(320))
  const rename=fs.renameSync,unlink=fs.unlinkSync
  let writes=0
  fs.renameSync=(p,q)=>{
    if(q===dir+'/metadata.json'&&++writes>=2){
      if(changed)docs.set(dest,'U'.repeat(320))
      throw Error('locked')
    }
    rename(p,q)
  }
  fs.unlinkSync=p=>{if(!changed&&p===dest)throw Error('locked');unlink(p)}
  assert.equal(await st.syncLibraryStructure(ctx),false)
  assert.equal(docs.get(dest),(changed?'U':'a').repeat(320))
  fs.renameSync=rename
  fs.unlinkSync=unlink
  for(let i=0;i<3;i++)assert.ok(await restart().syncLibraryStructure(ctx))
  const copies=[...docs].filter(([p])=>p.endsWith('.pdf')).map(([,s])=>s[0]).sort()
  assert.deepEqual(copies,changed?['U','a']:['a'])
})

test('interrupted final verification is recoverable even after the staging copy disappears',async t=>{
  const {st,restart,b,root,row,ctx,rel,inc,dest,docs}=storageMigration(t)
  docs.set(inc,'a'.repeat(320))
  const match=st.filesMatchBySha256
  st.filesMatchBySha256=(p,q)=>q!==dest&&match(p,q)
  assert.equal(await st.syncLibraryStructure(ctx),false)
  assert.deepEqual(b.queryExternalManagedPathsSync(root,'retired'),[rel])
  docs.delete(inc)
  b.queryAttachmentsByItemId=()=>[row]
  assert.ok(await restart().deleteAttachmentFiles(row,ctx))
  b.queryAttachmentsByItemId=()=>[]
  b.queryLiteratureItemsKeysetPage=()=>[]
  b.queryAllAttachmentsAfterId=()=>[]
  for(let i=0;i<2;i++)assert.ok(await restart().syncLibraryStructure(ctx))
  assert.ok(!docs.has(dest))
  assert.deepEqual(b.queryExternalManagedPathsSync(root,'retired'),[])
})

test('a foreign marker stops a trash move before any file is overwritten',async t=>{
  const {st,b,ctx,row,dir,dest,inc,marker,docs,index}=storageMigration(t)
  await index()
  docs.set(dir+'/metadata.json',marker)
  docs.set(dest,'T'.repeat(410))
  const path=inc.replace('.citeora-incoming','.citeora-trash')
  docs.set(path,'U'.repeat(430))
  docs.set(path.replace('main.pdf','metadata.json'),JSON.stringify({item:{id:99},attachments:[]}))
  let moved=false
  b.queryAttachmentsByItemId=()=>[row]
  b.moveLiteratureItemToTrash=()=>{moved=true}
  const trash=load(source('services/TrashService'),{hilog,StorageService:st,DBHelper:b},'TrashService')
  await assert.rejects(trash.moveToTrash(1,ctx))
  assert.equal(moved,false)
  assert.equal(docs.get(path),'U'.repeat(430))
  assert.equal(docs.get(dest),'T'.repeat(410))
})

for(const external of [false,true])for(const wrapper of ['.citeora-incoming','.citeora-trash'])
test('migration ignores a foreign '+wrapper+' folder, external '+external,async t=>{
  const {st,root,ctx,row,rel,inc,marker,docs,index}=storageMigration(t)
  await index([])
  const path=inc.replace('.citeora-incoming',wrapper)
  docs.set(path,'G'.repeat(320))
  docs.set(path.replace('main.pdf','metadata.json'),JSON.stringify({item:{id:99},attachments:[]}))
  docs.set(root+'/'+row.relativePath,'R'.repeat(320))
  docs.set(root+'/Storage/abcdefab/metadata.json',marker)
  assert.equal(st.resolveAttachmentPath(row,ctx),root+'/'+row.relativePath)
  const result=external?await st.migrateStorageLocation('/next',ctx):await st.migrateToSandbox(ctx)
  assert.ok(result.success)
  assert.equal(docs.get(external?'/next/'+rel+'/main.pdf':ctx.filesDir+'/'+row.relativePath),'R'.repeat(320))
  assert.equal(docs.get(path),'G'.repeat(320))
})

for(const mode of ['edited','db','clean','heldEdit','lastRead','restoreLocked','deleteLocked','interrupted'])test('rollback of a multi-file item restores previous moves on failure: '+mode,async t=>{
  const {st,b,root,ctx,row,dir,dest,inc,docs,fs,restart}=storageMigration(t)
  const supp={...row,isPrimary:false,id:'deadcafe',fileName:'supp.pdf',relativePath:'Storage/deadcafe/supp.pdf'}
  const src2=root+'/.citeora-incoming/deadcafe/supp.pdf',target=dir+'/supp.pdf'
  docs.set(inc,'P'.repeat(320));docs.set(src2,'A'.repeat(320))
  let files=[row,supp]
  b.queryAttachmentsByItemIds=()=>new Map([[1,files]]);b.queryAllAttachmentsAfterId=id=>!id?files:[];b.queryAttachmentsByItemId=()=>files
  b.queryAttachmentById=id=>id===row.id?row:supp
  assert.ok(await st.syncLibraryStructure(ctx))
  const {svc,Exec}=load(source('services/LibraryTransferService').replace(/^import [\s\S]*? from '[^'\r\n]+'\s*$/gm,''),{DBHelper:b,hilog,StorageService:st},'({svc:LibraryTransferService,Exec:ImportExecutionState})')
  const x=new Exec(),o={id:1,clone(){return {...this}}}
  x.session.createdItems.push(o);x.session.createdWrites.set(1,o)
  x.session.createdAttachments.push(row,supp)
  x.session.createdDigests?.set(row.id,st.sha256File(dest));x.session.createdDigests?.set(supp.id,st.sha256File(target))
  if(mode==='edited')docs.set(dest,'U'.repeat(320))
  b.queryNotesByArticleId=()=>[]
  const {moveFileSync,unlinkSync}=fs
  b.permanentlyDeleteLiteratureItem=async(id,a,b,check)=>{
    if(!await check())return false
    const staged=[...docs.keys()].find(p=>p.startsWith(target+'.citeora-rollback-'))
    if(mode==='heldEdit')docs.set(staged,'U'.repeat(320))
    if(mode==='lastRead'){
      const digest=st.sha256File
      st.sha256File=p=>{
        const value=digest(p)
        if(p===staged)docs.set(staged,'U'.repeat(320))
        return value
      }
    }
    if(mode==='restoreLocked')fs.moveFileSync=()=>{throw Error('denied')}
    if(mode==='deleteLocked')fs.unlinkSync=p=>{if(p===staged)throw Error('locked');unlinkSync(p)}
    if(mode==='interrupted')st.finishHeldFiles=()=>false
    if(['db','restoreLocked','interrupted'].includes(mode))throw Error('locked')
    files=[]
    return true
  }
  const ok=mode==='clean'
  assert.equal(await svc.rollbackImportSession(x.session,ctx),ok)
  const deleted=['clean','heldEdit','lastRead','deleteLocked'].includes(mode)
  assert.equal(files.length,deleted?0:2)
  if(['restoreLocked','deleteLocked','interrupted','heldEdit'].includes(mode)){
    if(deleted)b.queryLiteratureItemsKeysetPage=()=>[]
    if(mode==='restoreLocked'){
      // A retry can itself be busy. Preserve the journal and allow
      // unrelated items and notes to finish syncing.
      assert.ok(await restart().syncLibraryStructure(ctx))
      assert.equal([...docs.keys()].filter(k=>k.includes('.citeora-recovery/')).length,2)
    }
    fs.moveFileSync=moveFileSync
    fs.unlinkSync=unlinkSync
    for(let i=0;i<2;i++)assert.ok(await restart().syncLibraryStructure(ctx))
  }
  assert.equal(docs.get(dest),deleted?undefined:(mode==='edited'?'U':'P').repeat(320))
  assert.equal(docs.get(target),['heldEdit','lastRead'].includes(mode)?'U'.repeat(320):deleted?undefined:'A'.repeat(320))
  assert.ok(![...docs.keys()].some(k=>k.includes('.citeora-recovery/')))
  assert.ok(![...docs.keys()].some(k=>k.includes('.citeora-rollback-')))
})

for(const locked of [false,true,'held','restart','before hold'])test('persistent inventory failure followed by rollback leaves no unreachable file, locked '+locked,async t=>{
  const {st,restart,b,root,ctx,row,dir,dest,inc,fs,docs}=storageMigration(t)
  docs.set(inc,'a'.repeat(320))
  const hash=st.sha256File(inc),rename=fs.renameSync
  const unlink=fs.unlinkSync
  fs.unlinkSync=p=>{if(locked&&p===dest)throw Error('locked');unlink(p)}
  let n=0
  fs.renameSync=(p,q)=>{if(q===dir+'/metadata.json'&&++n>=2)throw Error('locked');rename(p,q)}
  assert.equal(await st.syncLibraryStructure(ctx),false)
  if(locked===true)assert.equal(await st.syncLibraryStructure(ctx),false)
  fs.renameSync=rename
  fs.unlinkSync=unlink
  b.queryAttachmentsByItemId=()=>[row]
  const held=typeof locked==='string'?new Map():undefined
  if(locked==='before hold'){
    const resumed=restart()
    assert.equal(await resumed.deleteAttachmentFiles(row,ctx,hash,held),false)
    assert.equal(docs.get(inc),docs.get(dest))
    assert.ok(docs.has(inc))
    assert.ok(await resumed.syncLibraryStructure(ctx))
    assert.equal(docs.get(dest),'a'.repeat(320))
    return
  }
  assert.ok(await st.deleteAttachmentFiles(row,ctx,hash,held))
  if(held)assert.ok(held.size)
  if(locked==='held')assert.ok(await st.finishHeldFiles(held,true,ctx))
  b.queryAttachmentsByItemId=()=>[]
  b.queryLiteratureItemsKeysetPage=()=>[]
  b.queryAllAttachmentsAfterId=()=>[]
  for(let i=0;i<2;i++)assert.ok(await restart().syncLibraryStructure(ctx))
  assert.ok(![...docs.keys()].some(k=>/citeora-(rollback-|recovery\/)/.test(k)))
  assert.equal(docs.has(dest),false)
  assert.equal(docs.has(inc),false)
  assert.deepEqual(b.queryExternalManagedPathsSync(root,'retired'),[])
})

for(const mode of ['silent','copy','unsupported','unsupported abort','unsupported restart','unsupported edit',
  'unsupported replaced','unsupported new owner','copy abort','false access','silent unlink','late unlink',
  'silent restore','late move','unrelated sibling','move collision','copy then throw','late restore',
  'unsupported abort restart','unsupported late unlink','staged edit']){
  test('import rollback verifies physical files and journal: '+mode,async t=>{
    const {st,restart,b,ctx,row,inc,fs,docs}=storageMigration(t)
    const bytes='A'.repeat(320),edit='B'.repeat(320),held=new Map()
    docs.set(inc,bytes)
    const digest=st.sha256File(inc)
    const move=fs.moveFileSync,access=fs.accessSync,unlink=fs.unlinkSync,stat=fs.statSync
    let rows=[row],id=5n,target='',once=true
    b.queryAttachmentsByItemId=id=>rows.filter(a=>a.itemId===id)
    b.queryAttachmentById=k=>rows.find(a=>a.id===k)??null
    fs.statSync=p=>({...stat(p),ino:id,mtimeNs:10n,ctimeNs:11n})
    fs.accessSync=p=>mode==='false access'&&p.includes('.citeora-rollback-')?false:access(p)
    fs.moveFileSync=(p,q,flag)=>{
      if(q.includes('.citeora-rollback-')){
        target=q
        if(mode==='silent')return
        if(mode.startsWith('copy')){
          docs.set(q,docs.get(p))
          if(mode==='copy then throw')throw Error('source was not removed')
          return
        }
        if(mode==='staged edit')docs.set(p,edit)
        if(mode.startsWith('unsupported'))throw Object.assign(Error('no move'),{code:13900031})
        if(mode==='move collision'){docs.set(q,edit);throw Object.assign(Error('exists'),{code:13900015})}
        if(mode==='late move'){move(p,q,flag);throw Error('response lost')}
      }
      if(mode==='silent restore'&&q===inc&&once){once=false;return}
      move(p,q,flag)
      if(mode==='late restore'&&q===inc)throw Error('response lost')
    }
    fs.unlinkSync=p=>{
      if(mode==='silent unlink'&&p===target&&once){once=false;return}
      unlink(p)
      if(mode==='late unlink'&&p===target)throw Error('late error')
      if(mode==='unsupported late unlink'&&p===inc)throw Error('late error')
    }
    const staged=await st.deleteAttachmentFiles(row,ctx,digest,held)
    assert.ok(target)
    if(mode==='move collision'){
      assert.equal(staged,false)
      await st.finishHeldFiles(held,false,ctx)
      assert.equal(docs.get(inc),bytes)
      assert.equal(docs.get(target),edit)
      return
    }
    if(mode==='staged edit'){
      assert.equal(staged,false)
      assert.ok(await st.finishHeldFiles(held,false,ctx))
      assert.equal(docs.get(inc),edit)
      return
    }
    assert.ok(staged)
    const committed=!mode.includes('abort')&&!mode.endsWith('restore')
    if(committed)rows=[]
    if(mode==='unsupported edit')docs.set(inc,edit)
    if(mode==='unsupported replaced')id=7n
    if(mode==='unsupported new owner')rows=[{...row,itemId:2}]
    if(mode==='unrelated sibling')rows=[{...row,id:'1234aaaa',fileName:'second.pdf'}]
    const resume=mode.endsWith('restart')||mode==='unrelated sibling'||mode==='unsupported new owner'
    const settled=resume?await restart().recoverHeldFiles(ctx,'/mock'):await st.finishHeldFiles(held,committed,ctx)
    if(['unsupported edit','unsupported replaced','unsupported new owner'].includes(mode)){
      assert.equal(settled,false)
      assert.equal(docs.get(inc),mode==='unsupported edit'?edit:bytes)
      return
    }
    if(mode==='silent unlink'||mode==='silent restore'){
      assert.equal(settled,false)
      assert.equal(docs.get(target),bytes)
      assert.ok([...docs.keys()].some(p=>p.includes('.citeora-recovery/')))
      assert.ok(await restart().recoverHeldFiles(ctx,'/mock'))
    }else assert.ok(settled)
    assert.equal(docs.get(inc),committed?undefined:bytes)
    assert.ok(![...docs.keys()].some(p=>/citeora-(rollback-|recovery\/)/.test(p)))
  })
}

test('rollback of additions to an existing article preserves same-size edits after the last hash read',async t=>{
  const {st,row,ctx,docs,inc,dest,b}=storageMigration(t)
  docs.set(inc,'a'.repeat(320))
  b.queryAttachmentsByItemId=()=>[row]
  const hash=st.sha256File(inc),publications=new Map()
  assert.ok(await st.syncLibraryStructure(ctx,undefined,publications))
  assert.equal(publications.get(inc),dest)
  // Keep the 320-byte sample split across two reads regardless of PDF fixture size.
  const actual=revisionHistory(t,319),real=actual.restart(),sha=st.sha256File
  let reads=0
  st.sha256File=(p,fresh)=>{
    if(p!==dest)return sha(p)
    actual.docs.set(p,docs.get(p))
    real.yieldToUi=async()=>{
      if(++reads===2){
        docs.set(dest,'U'.repeat(320))
        actual.docs.set(p,docs.get(p))
      }
    }
    return real.sha256File(p,fresh)
  }
  assert.equal(await st.deleteAttachmentFiles(row,ctx,hash),false)
  assert.equal(docs.get(dest),'U'.repeat(320))
})

test('inline PDF offset and marker survive a split in the trailer probe',t=>{
  const {st,docs,dest}=storageMigration(t)
  for(const padding of [4070,4078,4080,4089,4094,8180,65520]){
    docs.set(dest,'%PDF-1.6\n'+'X'.repeat(350)+'\nstartxref\n123 %%EOF'+' '.repeat(padding))
    assert.ok(st.hasPdfEnvelope(dest),String(padding))
  }
  docs.set(dest,'%PDF-1.6\n'+'X'.repeat(350)+'\nstartxref\n123\n%%EOF\n4 0 obj\nstream\n%%EOF% note')
  assert.equal(st.hasPdfEnvelope(dest),false)
  assert.ok(st.mayContainEditedPdf(dest))
})

function revisionHistory(t,readLimit){
  const probeBuffers=new Set()
  const {DBHelper:b}=fixture(t)
  const {fs,docs}=memoryMetadataFiles('ok')
  const Sha256Compat=load(source('utils/Sha256Compat'),{canIUse:()=>false,util:{TextEncoder:class {encodeInto(s){return Buffer.from(s)}}}},'Sha256Compat')
  const zlib={ReturnStatus:{OK:0,BUF_ERROR:-5},createZip:async()=>({uncompress(dest,source,length=source.byteLength){
    if(length<source.byteLength)probeBuffers.add(dest)
    let bytes
    try { bytes=require('node:zlib').inflateSync(Buffer.from(source,0,length),{maxOutputLength:dest.byteLength}) }
    catch(e){throw Object.assign(new Error(e.message),{code:e.code==='ERR_BUFFER_TOO_LARGE'?17800007:17800005})}
    new Uint8Array(dest).set(bytes)
    return {status:0,destLen:bytes.length}
  }})}
  const restart=()=>load(source('services/StorageService'),{DBHelper:b,fs,hilog,Sha256Compat,zlib,ServiceMsg:{format:(k,args)=>k+args}},'StorageService')
  function document(padding){
    let data='%PDF-1.6\n%'+'X'.repeat(padding)+'\n'
    const offsets=[]
    for(const dict of ['/Type/Catalog /Pages 2 0 R','/Type/Pages /Kids [3 0 R] /Count 1',
      '/Type/Page /Parent 2 0 R /MediaBox [0 0 300 300]']){
      offsets.push(data.length)
      data+=offsets.length+' 0 obj\n<< '+dict+' >>\nendobj\n'
    }
    return data+'xref\n0 4\n0000000000 65535 f \n'+offsets.map(n=>String(n).padStart(10,'0')+' 00000 n \n').join('')+
      'trailer\n<< /Size 4 /Root 1 0 R >>\nstartxref\n'+data.length+'\n%%EOF\n'
  }
  function append(base,object='4 0 obj\n<< /Length 4 >>\nstream\nlast\nendstream\nendobj\n'){
    const previous=base.split('startxref\n').at(-1).split('\n')[0]
    return base+object+'xref\n4 1\n'+String(base.length).padStart(10,'0')+' 00000 n \ntrailer\n'+
      '<< /Root 1 0 R /Size 5 /Prev '+previous+' >>\nstartxref\n'+(base.length+object.length)+'\n%%EOF\n'
  }
  const initial=document(306),original=append(initial),edited=document(178)
  fs.statSync=p=>({size:docs.get(p).length,mtime:1,ctime:1})
  let cursor=0
  fs.openSync=p=>{cursor=0;return {fd:p}}
  fs.readSync=(p,out)=>{
    const part=Buffer.from(docs.get(p)).subarray(cursor,cursor+Math.min(out.byteLength,readLimit??(initial.length-3)))
    new Uint8Array(out).set(part)
    cursor+=part.length
    return part.length
  }
  return {docs,restart,initial,original,edited,b,append,probeBuffers,document}
}

test('metadata publication retries do not leak unindexed copies',async t=>{
  const {st,root,ctx,inc,dest,fs,docs}=storageMigration(t)
  docs.set(inc,'a'.repeat(320))
  const rename=fs.renameSync
  for(let round=0;round<3;round++){
    fs.renameSync=(p,q)=>{if(round<2&&q.startsWith(root))throw Error('locked');rename(p,q)}
    assert.equal(await st.syncLibraryStructure(ctx),round===2)
    assert.deepEqual([...docs.keys()].filter(k=>k.endsWith('.pdf')),[round===2?dest:inc])
  }
})

test('returning to a former category preserves a user edit across restarts',async t=>{
  const {st,restart,b,root,ctx,row,dir,rel,dest,marker,fs,docs,index}=storageMigration(t)
  const old='old/abcdefab',pdf=root+'/'+old+'/main.pdf'
  await index([old])
  docs.set(root+'/'+old+'/metadata.json',marker)
  docs.set(pdf,'T'.repeat(320))
  const unlink=fs.unlinkSync
  fs.unlinkSync=p=>{if(p===pdf)throw Error('locked');unlink(p)}
  assert.ok(await st.syncLibraryStructure(ctx))
  fs.unlinkSync=unlink
  docs.set(pdf,'G'.repeat(320))
  b.queryAllCollections=()=>[{id:6,parentId:0,name:'old'}]
  b.queryCollectionIdsByArticleIds=()=>new Map([[1,[6]]])
  for(let i=0;i<3;i++){
    const fresh=restart()
    assert.ok(await fresh.syncLibraryStructure(ctx))
    assert.equal(docs.get(pdf),'G'.repeat(320))
    assert.equal(docs.get(fresh.resolveExternalAttachmentPath(row)),'T'.repeat(320))
    assert.equal([...docs.keys()].filter(k=>k.endsWith('.pdf')).length,2)
    assert.deepEqual(b.queryExternalManagedPathsSync(root,'retired'),i===0?[old,rel].sort():[old])
  }
})

test('permanent purge verifies deferred mirrors before removing the trash copy',async t=>{
  const {st,restart,b,root,ctx,row,dir,rel,dest,marker,fs,docs,index}=storageMigration(t)
  trackPurgeInodes(fs)
  await index()
  docs.set(dir+'/metadata.json',marker)
  docs.set(dest,'T'.repeat(320))
  let trashed=false,deleted=false,allow=false
  Object.assign(b,{
    queryAttachmentsByItemId:()=>deleted?[]:[row],
    queryAllAttachmentsAfterId:id=>!deleted&&!id?[row]:[],
    queryLiteratureItemsKeysetPage:(_,last)=>!last&&!trashed?[{id:1,dateAdded:1}]:[],
    queryTrashedLiteratureItemsPage:off=>!off&&trashed&&!deleted?[{id:1,deletedAt:10}]:[],
    moveLiteratureItemToTrash:()=>{trashed=true},queryLiteratureItemById:()=>({id:1,deletedAt:10}),
    permanentlyDeleteLiteratureItem:()=>deleted=allow
  })
  const trash=load(source('services/TrashService'),{hilog,StorageService:st,DBHelper:b,PdfTextCache:{remove:noop}},'TrashService')
  const unlink=fs.unlinkSync
  fs.unlinkSync=p=>{if(p===dest)throw Error('locked');unlink(p)}
  assert.ok(await trash.moveToTrash(1,ctx))
  assert.deepEqual(b.queryExternalManagedPathsSync(root,'retired'),[rel])
  allow=true
  assert.equal(await trash.permanentlyDelete(1,ctx),false)
  fs.unlinkSync=unlink
  docs.set(dest,'G'.repeat(320))
  assert.equal(await trash.permanentlyDelete(1,ctx),false)
  assert.equal(docs.get(dest),'G'.repeat(320))
  assert.equal(deleted,false)
  docs.set(dest,'T'.repeat(320))
  docs.set(dir+'/notes.txt','mine')
  allow=false
  assert.equal(await trash.permanentlyDelete(1,ctx),false)
  assert.equal(docs.get(root+'/.citeora-trash/abcdefab/main.pdf'),'T'.repeat(320))
  allow=true
  assert.ok(await trash.permanentlyDelete(1,ctx))
  assert.ok(await restart().syncLibraryStructure(ctx))
  assert.deepEqual([...docs],[[dir+'/notes.txt','mine']])
  assert.deepEqual(b.queryExternalManagedPathsSync(root,'retired'),[])
})

for(const hasPdf of [true,false])test('browse item checks preferred owner and alternate folder, PDF '+hasPdf,async t=>{
  const {st,b,root,row,marker,fs,docs,index}=storageMigration(t)
  const rel='未分类/'+(hasPdf?row.id:'item-00000001'),dir=root+'/'+rel,alt=rel+' [Citeora-1-1]'
  Object.assign(b,{queryLiteratureItemById:()=>({id:1}),queryPrimaryAttachment:()=>hasPdf?row:null,
    queryCollectionIdsByArticleId:()=>[]})
  await index([rel])
  docs.set(dir+'/metadata.json',JSON.stringify({item:{id:99}}))
  if(hasPdf)docs.set(dir+'/main.pdf','U'.repeat(320))
  assert.equal(await st.getBrowsableItemFolderUri(1,0),'')
  const access=fs.accessSync
  fs.accessSync=p=>{if(p===dir+'/metadata.json')throw Object.assign(Error('no access'),{code:13900012});return access(p)}
  assert.equal(await st.getBrowsableItemFolderUri(1,0),'')
  await index([rel,alt])
  docs.set(root+'/'+alt+'/metadata.json',hasPdf?marker:JSON.stringify({item:{id:1}}))
  if(hasPdf)docs.set(root+'/'+alt+'/main.pdf','T'.repeat(320))
  assert.equal(await st.getBrowsableItemFolderUri(1,0),root+'/'+alt)
  st.externalPermissionHealthy=false
  assert.equal(await st.getBrowsableItemFolderUri(1,0),'')
})

for(const locked of [false,true])test('interrupted PDF publication is retryable after restart, marker locked: '+locked,async t=>{
  const {restart,b,root,ctx,rel,inc,dest,fs,docs}=storageMigration(t)
  docs.set(inc,'a'.repeat(320))
  const rename=fs.renameSync,unlink=fs.unlinkSync
  for(let round=0;round<3;round++){
    const st=restart(),match=st.filesMatchBySha256
    st.filesMatchBySha256=(p,q)=>!(!locked&&round<2&&q.endsWith('/main.pdf'))&&match(p,q)
    fs.renameSync=(p,q)=>{if(locked&&round<2&&q.startsWith(root))throw Error('locked');rename(p,q)}
    fs.unlinkSync=p=>{if(round<2&&p.endsWith('.pdf'))throw Error('locked');unlink(p)}
    assert.equal(await st.syncLibraryStructure(ctx),round===2)
    if(round<2)assert.equal(docs.get(inc),'a'.repeat(320))
    assert.ok([...docs.keys()].every(p=>!p.endsWith('.pdf')||p===dest||p===inc))
  }
  assert.deepEqual([...docs.keys()].filter(p=>p.endsWith('.pdf')),[dest])
  assert.deepEqual(b.queryExternalManagedPathsSync(root,'item'),[rel])
})

for(const change of ['category','edit']) test('interrupted destination remains tracked after '+change,async t=>{
  const {st,restart,b,root,row,ctx,rel,inc,dest,fs,docs}=storageMigration(t)
  docs.set(inc,'a'.repeat(320))
  const match=st.filesMatchBySha256
  st.filesMatchBySha256=(p,q)=>q!==dest&&match(p,q)
  assert.equal(await st.syncLibraryStructure(ctx),false)
  assert.deepEqual(b.queryExternalManagedPathsSync(root,'retired'),[rel])
  if(change==='category'){
    b.queryAllCollections=()=>[{id:6,parentId:0,name:'other'}]
    b.queryCollectionIdsByArticleIds=()=>new Map([[1,[6]]])
  }else docs.set(dest,'b'.repeat(320))
  const fresh=restart()
  assert.ok(await fresh.syncLibraryStructure(ctx))
  assert.ok(await fresh.syncLibraryStructure(ctx))
  assert.equal(docs.get(fresh.resolveExternalAttachmentPath(row)),'a'.repeat(320))
  assert.equal(docs.get(dest),change==='edit'?'b'.repeat(320):undefined)
  assert.deepEqual(b.queryExternalManagedPathsSync(root,'retired'),change==='edit'?[rel]:[])
})

test('unlinked archive revival ignores linked siblings without weakening legacy ZIP uniqueness',async t=>{
  const {db,DBHelper:b}=fixture(t)
  const item={title:'Same',author:'A',year:2020,doi:'',link:''}
  const add=db.prepare("INSERT INTO local_articles(title,author,year,link,deletedAt) VALUES('Same','A',2020,?,?)")
  add.run('A',0);add.run('B',0)
  await assert.rejects(b.findLiteratureItemIdByIdentity(item,true),/ambiguous/)
  add.run('',30)
  assert.equal(await b.findLiteratureItemIdByIdentity(item,true),3)
  db.exec('UPDATE local_articles SET deletedAt=0 WHERE id=3')
  assert.equal(await b.findLiteratureItemIdByIdentity(item,true),3)
  assert.equal(await b.findLiteratureItemIdByIdentity(item),0)
  add.run('',40)
  await assert.rejects(b.findLiteratureItemIdByIdentity(item,true),/ambiguous/)
})

test('double click requests recovery when the primary and legacy alias are both truncated',async t=>{
  const {db,page,DBHelper:b,StorageService:storage}=fixture(t)
  db.exec("INSERT INTO local_articles(title,filePath) VALUES ('original','main.pdf')")
  b.queryPrimaryAttachment=()=>({id:'a',fileSize:303})
  storage.resolveAttachmentPath=storage.resolveLegacyFilePath=()=>'/main.pdf'
  storage.stat=()=>({size:234})
  const notices=[]
  page.showToast=m=>notices.push(m)
  await page.handleLocalArticleDoubleClick(1)
  assert.ok(notices.includes('app.string.msg_cloud_pdf_fetching'))
})

test('trashed metadata fallback cannot suppress a different linked identity',async t=>{
  const {db,DBHelper:b}=fixture(t)
  db.exec("INSERT INTO local_articles(title,author,year,link,deletedAt) VALUES('Same','A',2020,'',30)")
  const find=link=>b.findLiteratureItemIdByIdentity({title:'Same',author:'A',year:2020,doi:'',link},true)
  assert.equal(await find('A'),0)
  assert.equal(await find('B'),0)
  assert.equal(await find(''),1)
  db.exec("UPDATE local_articles SET link='A'")
  assert.equal(await find('A'),1)
  assert.equal(await find(''),0)
  db.exec("UPDATE local_articles SET link='',deletedAt=0")
  assert.equal(await find('A'),1)
})

for (const rollback of [true,false]) {
  test('external cleanup preserves unrelated files and subfolders, rollback: '+rollback,async()=>{
    const root='/mock',folder='/mock/old/abcdefab'
    const attachment={id:'abcdefab',fileName:'main.pdf',itemId:1,fileSize:4}
    const {docs,fs}=memoryMetadataFiles('ok')
    docs.set(folder+'/metadata.json',JSON.stringify({item:{id:1},attachments:[attachment],attachment}))
    docs.set(folder+'/main.pdf','data')
    docs.set(folder+'/user.txt','user')
    docs.set(folder+'/extra.pdf','extra')
    docs.set(folder+'/sub/notes.txt','private')
    const exists=p=>docs.has(p)||[...docs.keys()].some(q=>q.startsWith(p+'/'))
    Object.assign(fs,{accessSync:exists,
      lstatSync:p=>({isSymbolicLink:()=>false,isDirectory:()=>!docs.has(p),isFile:()=>docs.has(p),size:docs.get(p)?.length}),
      listFileSync:p=>[...new Set([...docs.keys()].filter(q=>q.startsWith(p+'/')).map(q=>q.slice(p.length+1).split('/')[0]))],
      rmdirSync:p=>assert.ok(!exists(p))})
    const env={fs,hilog,PreferencesUtil:{getStorageUri:()=>root,getExternalViewRoot:()=>root},
      DBHelper:{queryAttachmentsByItemId:()=>[attachment],queryExternalManagedPathsSync:()=>[],migrationReservedPaths:()=>new Set()}}
    const st=load(source('services/StorageService'),env,'StorageService')
    Object.assign(st,{getManagedItemDirectories:()=>['old/abcdefab'],normalizeFolderUri:x=>x,uriToPath:x=>x,
      externalPermissionHealthy:true,isExternalStorage:()=>true,externalWrapperCollidesWithManagedItem:()=>false})
    if(rollback)assert.ok(await st.deleteItemFiles(1,{filesDir:'/private'}))
    else {
      docs.set('/new/main.pdf','data')
      fs.readSync=(fd,buffer)=>Buffer.from(docs.get(fd)).copy(Buffer.from(buffer))
      st.resolveAttachmentPath=()=>'/new/main.pdf'
      st.filesMatchBySha256=(live,old)=>live==='/new/main.pdf'&&docs.get(old)===docs.get(live)
      assert.ok(await st.cleanupManagedExternalView(root,['old/abcdefab'],['old'],{filesDir:'/private'}))
      assert.equal(docs.get('/new/main.pdf'),'data')
      docs.delete('/new/main.pdf')
    }
    assert.deepEqual([...docs.values()],['user','extra','private'])
  })
}

test('private cleanup preserves legacy file owners even without attachment rows, including trash',async t=>{
  const {db,DBHelper}=fixture(t)
  db.exec("INSERT INTO local_articles(title,filePath,deletedAt) VALUES ('a','Storage/1234abcd/a.pdf',0),('b','/mock/Storage/abcdef12/b.pdf',20),('c','/mock/Storage/temp_1/nested/c.pdf',2)")
  DBHelper.queryAllAttachmentsAfterId=()=>[]
  const removed=[]
  const fs={accessSync:()=>true,listFileSync:()=>['1234abcd','abcdef12','12345678','temp_1']}
  const st=load(source('services/StorageService'),{fs,hilog,DBHelper},'StorageService')
  st.removeDirectoryTree=dir=>removed.push(dir)
  assert.equal(await st.cleanupOrphanedPrivateStorage({filesDir:'/mock'}),1)
  assert.deepEqual(removed,['/mock/Storage/12345678'])
})

test('an insert-only import validates every sibling at commit and republishes after a concurrent delete',async t=>{
  const {b,notes}=persistedNotePanel(t)
  const other=await b.insertNote(1,'other',10,15)
  let mirror
  const storage={isExternalStorage:()=>false,syncLibraryStructure:async(_,project)=>{
    const rows=await b.queryNotesByArticleId(1)
    mirror=project?project(1,rows):rows
    if(project)await b.deleteNote(other,true,1,'other')
    return true
  }}
  const {svc,Exec}=load(source('services/LibraryTransferService').replace(/^import [\s\S]*? from '[^'\r\n]+'\s*$/gm,''),
    {DBHelper:b,Note:class {type='item'},StorageService:storage,hilog,ServiceMsg:{format:k=>k}},
    '({svc:LibraryTransferService,Exec:ImportExecutionState})')
  const x=new Exec()
  const snapshot=await svc.captureMergedItemSnapshot({id:1},x.session)
  x.session.mergedSnapshots.push(snapshot)
  await svc.importItemRelations({notes:[{content:'new',dateAdded:30,dateModified:40}]},1,new Map(),snapshot,x.session)
  await assert.rejects(svc.finalizeImportExecution(x,{}),/Note changed during import/)
  assert.ok(await svc.rollbackImportSession(x.session,{}))
  assert.deepEqual(notes(),[])
  assert.deepEqual(mirror,[])
})

test('a restored subscription and its articles survive a deletion from a previous generation',async t=>{
  const {db,b}=rssReplica(t)
  b.queryAllFeeds=async()=>db.prepare('SELECT * FROM rss_feeds ORDER BY id').all()
  const restored={...(await b.queryAllFeeds())[0],title:'New feed',settingsAt:220}
  db.exec('DELETE FROM rss_articles; DELETE FROM rss_feeds')
  await b.commitArchiveSubscriptions([restored],[],[],new Map(),[{url:'feed',active:true,changedAt:200,resetAt:100}])
  const feed=(await b.queryAllFeeds())[0]
  db.prepare('INSERT INTO rss_articles(feedId,guid) VALUES (?,?)').run(feed.id,'current')
  await b.commitArchiveSubscriptions([],[],[],new Map(),[{url:'feed',active:false,changedAt:100,resetAt:100}])
  assert.equal((await b.queryAllFeeds())[0].title,'New feed')
  assert.equal(db.prepare('SELECT guid FROM rss_articles').get().guid,'current')
})

test('new RSS read and unread clocks survive a resubscription cutoff ahead of the device clock',async t=>{
  for(const scope of ['single','feed','all']){
    const a=rssReplica(t),b=rssReplica(t)
    const cutoff=Date.now()+3600000
    a.db.prepare("INSERT INTO feed_revisions VALUES ('feed',?,1,?)").run(cutoff+1,cutoff)
    a.db.exec("INSERT INTO rss_pending_reads (feedId,articleKey,isRead,readModifiedAt) VALUES (1,'pending',0,0)")
    const replay=async()=>b.b.commitArchiveSubscriptions([],[],[await a.publish()],new Map(),await a.b.queryRetiredFeeds())
    if(scope==='single')await a.b.updateArticleReadStatus(1,true)
    else if(scope==='feed')await a.b.markAllReadByFeedId(1)
    else await a.b.markAllRssArticlesRead()
    await replay()
    assert.equal(b.row().isRead,1,scope)
    assert.ok(b.row().readModifiedAt>cutoff)
    if(scope!=='single'){
      const pending=b.db.prepare("SELECT * FROM rss_pending_reads WHERE articleKey='pending'").get()
      assert.equal(pending.isRead,1)
      assert.ok(pending.readModifiedAt>cutoff)
    }
    await a.b.updateArticleReadStatus(1,false)
    await replay()
    assert.equal(b.row().isRead,0)
    assert.ok(b.row().readModifiedAt>cutoff+1)
  }
})

test('resubscription after clock rollback clears repeated reads and delayed pending reads on both peers',async t=>{
  for(const rename of [false,true]){
    const a=rssReplica(t),b=rssReplica(t)
    for(const f of [a,b]) f.b.queryAllFeeds=async()=>f.db.prepare('SELECT * FROM rss_feeds ORDER BY id').all()
    const cutoff=Date.now()+3600000
    a.db.prepare("INSERT INTO feed_revisions VALUES ('feed',?,1,?)").run(cutoff+1,cutoff)
    for(const read of [true,false,true]) await a.b.updateArticleReadStatus(1,read)
    a.db.prepare("INSERT INTO rss_pending_reads VALUES(1,'pending',1,?)").run(cutoff+5)
    const old=(await a.b.queryAllFeeds())[0]
    await b.b.commitArchiveSubscriptions([],[],[await a.publish()],new Map(),await a.b.queryRetiredFeeds())
    assert.equal(b.row().isRead,1)
    if(rename)await a.b.updateFeed({...old,url:'other'})
    else await a.b.deleteFeed(1)
    await a.b.insertFeed({...old,title:'again'})
    const revisions=await a.b.queryRetiredFeeds()
    assert.ok(revisions.find(r=>r.url==='feed').resetAt>=cutoff+5)
    await b.b.commitArchiveSubscriptions([],[],[],new Map(),revisions)
    assert.equal(b.row().isRead,0)
    assert.deepEqual((await b.publish()).addedKeys,[])
    await a.b.commitArchiveSubscriptions([],[],[await b.publish()],new Map(),await b.b.queryRetiredFeeds())
    const id=(await a.b.queryAllFeeds()).find(f=>f.url==='feed').id
    a.db.prepare("INSERT INTO rss_articles(feedId,guid) VALUES(?,'a'),(?,'pending')").run(id,id)
    assert.equal(a.db.prepare('SELECT sum(isRead) n FROM rss_articles WHERE feedId=?').get(id).n,0)
  }
})

test('a late offline RSS read from an earlier registration cannot travel back after a resubscription',async t=>{
  const a=rssReplica(t),b=rssReplica(t)
  const cutoff=Date.now()+3600000
  for(const f of [a,b]){
    f.b.queryAllFeeds=async()=>f.db.prepare('SELECT * FROM rss_feeds ORDER BY id').all()
    f.db.prepare("INSERT INTO feed_revisions VALUES ('feed',?,1,?)").run(cutoff+1,cutoff)
  }
  for(const read of [true,false,true,false,true])await b.b.updateArticleReadStatus(1,read)
  b.db.prepare("INSERT INTO rss_pending_reads VALUES(1,'pending',1,?)").run(cutoff+8)
  const old=await b.publish(), oldRev=await b.b.queryRetiredFeeds()
  const feed=(await a.b.queryAllFeeds())[0]
  await a.b.deleteFeed(1)
  const id=await a.b.insertFeed(feed)
  const revisions=await a.b.queryRetiredFeeds()
  assert.ok(b.row().readModifiedAt>revisions[0].resetAt)
  await b.b.commitArchiveSubscriptions(await a.b.queryAllFeeds(),[],[],new Map(),revisions)
  await b.b.commitArchiveSubscriptions([],[],[old],new Map(),oldRev)
  assert.equal(b.row().isRead,0)
  assert.deepEqual((await b.publish()).addedKeys,[])
  a.db.prepare("INSERT INTO rss_articles(feedId,guid) VALUES(?,'a'),(?,'pending')").run(id,id)
  const replay=async()=>a.b.commitArchiveSubscriptions([],[],[await b.publish()],new Map(),await b.b.queryRetiredFeeds())
  await replay()
  const count=()=>a.db.prepare('SELECT sum(isRead) n FROM rss_articles WHERE feedId=?').get(id).n
  assert.equal(count(),0)
  await b.b.updateArticleReadStatus(1,true)
  await replay()
  assert.equal(count(),1)
})

test('RSS import rejects unsafe clock boundaries and a legacy extreme read cannot overflow re-subscription',async t=>{
  const a=rssReplica(t),b=rssReplica(t),extreme=Number.MAX_SAFE_INTEGER
  for(const stamp of [extreme,extreme-1]){
    await assert.rejects(a.pull({feedUrl:'feed',addedKeys:['a'],removedKeys:[],addedAt:[stamp]}),/Invalid RSS/)
    await assert.rejects(a.b.commitArchiveSubscriptions([],[],[],new Map(),[
      {url:'feed',changedAt:stamp,active:true}]),/Invalid subscription/)
    assert.equal(a.row().isRead,0)
  }
  a.db.prepare('UPDATE rss_articles SET isRead=1,readModifiedAt=?').run(extreme)
  const feed=a.db.prepare('SELECT * FROM rss_feeds').get()
  await a.b.deleteFeed(1)
  await a.b.insertFeed(feed)
  const revisions=await a.b.queryRetiredFeeds()
  assert.ok(Number.isSafeInteger(revisions[0].changedAt))
  assert.ok(revisions[0].resetAt<revisions[0].changedAt)
  await b.b.commitArchiveSubscriptions([],[],[],new Map(),revisions)
  assert.deepEqual(await b.b.queryRetiredFeeds(),revisions)
})

test('an imported deletion must leave a usable timestamp for a future registration',async t=>{
  const a=rssReplica(t),limit=8640000000000000
  a.b.queryAllFeeds=async()=>a.db.prepare('select * from rss_feeds').all()
  const feed=a.db.prepare('select * from rss_feeds').get()
  const apply=changedAt=>a.b.commitArchiveSubscriptions([],[],[],new Map(),[{url:'feed',active:false,changedAt}])
  await assert.rejects(apply(limit),/Invalid subscription/)
  await assert.rejects(apply(limit-1),/Invalid subscription/)
  assert.equal(a.db.prepare('select count(*) n from rss_feeds').get().n,1)
  assert.deepEqual(await a.b.queryRetiredFeeds(),[])
  await apply(limit-10)
  assert.ok(await a.b.insertFeed(feed))
  assert.equal((await a.b.queryRetiredFeeds())[0].changedAt,limit-9)
  await a.b.deleteFeed(a.db.prepare('select id from rss_feeds').get().id)
  assert.ok(await a.b.insertFeed(feed))
  assert.equal((await a.b.queryRetiredFeeds())[0].changedAt,limit-7)
  await apply(limit-2)
  const id=await a.b.insertFeed(feed)
  await a.b.updateFeed({...feed,id,title:'still editable'})
  await assert.rejects(a.b.deleteFeed(id),/clock exhausted/)
  assert.equal(a.db.prepare('select title from rss_feeds').get().title,'still editable')
  a.db.exec('DELETE FROM rss_feeds;UPDATE feed_revisions SET changedAt=8640000000000000, active=0, resetAt=0')
  assert.ok(await a.b.insertFeed(feed))
  assert.ok((await a.b.queryRetiredFeeds())[0].changedAt<limit)
})

test('old invalid RSS clocks cannot poison an otherwise valid archive or block later peer updates',async t=>{
  const a=rssReplica(t),peer=rssReplica(t)
  const extreme=Number.MAX_SAFE_INTEGER
  a.db.prepare("UPDATE rss_articles SET isRead=1,readModifiedAt=? WHERE guid='a'").run(extreme)
  a.db.prepare("INSERT INTO rss_pending_reads VALUES(1,'pending',0,?)").run(extreme)
  a.db.exec("UPDATE rss_articles SET isRead=1, readModifiedAt=77 WHERE guid='untouched'; INSERT INTO feed_revisions VALUES('feed',45,1,44)")
  const state=await a.publish()
  assert.deepEqual(state.addedAt,[45,77])
  assert.deepEqual(state.removedAt,[45])
  assert.deepEqual(await a.publish(),state)
  await peer.b.commitArchiveSubscriptions([],[],[state],new Map(),await a.b.queryRetiredFeeds())
  assert.equal(peer.row().isRead,1)
  await peer.b.updateArticleReadStatus(1,false)
  await peer.b.markAllReadByFeedId(1)
  await peer.b.updateArticleReadStatus(1,false)
  await a.b.commitArchiveSubscriptions([],[],[await peer.publish()],new Map(),await peer.b.queryRetiredFeeds())
  assert.equal(a.row().isRead,0)
  assert.equal(a.db.prepare("SELECT isRead FROM rss_pending_reads WHERE articleKey='pending'").get().isRead,1)
})

test('legacy extreme explicit unreads beat unversioned reads and tied reads on another replica',async t=>{
  const a=rssReplica(t)
  a.db.prepare("UPDATE rss_articles SET isRead=0,readModifiedAt=? WHERE guid='a'").run(Number.MAX_SAFE_INTEGER)
  a.db.prepare("INSERT INTO rss_pending_reads VALUES(1,'pending',0,?)").run(Number.MAX_SAFE_INTEGER)
  const before=await a.publish()
  for (const stamp of [0,1]) {
    await a.pull({feedUrl:'feed',addedKeys:['a','pending'],addedAt:[stamp,stamp],removedKeys:[]})
    assert.deepEqual(await a.publish(),before)
  }
  await a.pull({feedUrl:'feed',addedKeys:['a','pending'],addedAt:[2,2],removedKeys:[]})
  assert.deepEqual((await a.publish()).addedKeys,['a','pending'])
})

test('a new registration clears expired identities and validators once before applying new pending reads',async t=>{
  const a=rssReplica(t)
  const article={feedId:1,isRead:false,guid:'a',title:'old',author:'A',publishDate:1,publication:'x',
    summary:'',doi:'',keywords:'',link:'',pdfLink:'',contentFingerprint:'aa'}
  a.db.exec("INSERT INTO feed_revisions VALUES('feed',100,1,0); DELETE FROM rss_articles;UPDATE rss_feeds SET etag='old',lastModified='old',lastSyncTime=3,notModifiedStreak=2")
  assert.equal(await a.b.insertArticleIfAbsent(article,'feed'),true)
  a.db.exec("UPDATE rss_articles SET dateAdded=1,readModifiedAt=450")
  await a.b.cleanupExpiredArticles(1,30,3)
  assert.equal(await a.b.hasRssSeenArticle(1,'a'),true)
  const replay=()=>a.b.commitArchiveSubscriptions([],[],[
    {feedUrl:'feed',addedKeys:['a'],removedKeys:[],addedAt:[310]}],new Map(),[{url:'feed',changedAt:300,active:true,resetAt:200}])
  await replay()
  assert.equal(a.db.prepare('SELECT etag FROM rss_feeds').get().etag,'')
  assert.equal(a.db.prepare('SELECT count(*) n FROM citeora_app_metadata').get().n,0)
  assert.equal(await a.b.insertArticleIfAbsent({...article,title:'new'},'feed'),true)
  assert.equal(a.db.prepare('SELECT isRead FROM rss_articles').get().isRead,1)
  await replay()
  assert.equal(await a.b.hasRssSeenArticle(1,'a'),true)
})

test('exhausted RSS clock changes roll back instead of publishing unreachable times',async t=>{
  const a=rssReplica(t),limit=8640000000000000
  await a.pull({feedUrl:'feed',addedKeys:['a'],removedKeys:[],addedAt:[limit]})
  await assert.rejects(a.b.updateArticleReadStatus(1,false))
  assert.equal(a.row().isRead,1)
  await assert.rejects(a.b.deleteFeed(1),/clock exhausted/)
  assert.equal(a.row().readModifiedAt,limit)
  assert.deepEqual(await a.b.queryRetiredFeeds(),[])
  a.db.prepare('UPDATE rss_articles SET readModifiedAt=?').run(Number.MAX_SAFE_INTEGER)
  await a.b.updateArticleReadStatus(1,false)
  assert.ok(a.row().readModifiedAt<limit)
  const feed=a.db.prepare('SELECT * FROM rss_feeds').get()
  await a.b.commitArchiveSubscriptions([],[],[],new Map(),[{url:'feed',changedAt:limit,active:true}])
  await assert.rejects(a.b.updateFeed({...feed,title:'not saved'}))
  assert.equal(a.db.prepare('SELECT title FROM rss_feeds').get().title,'feed')
  await assert.rejects(a.b.deleteFeed(1),/clock exhausted/)
  assert.equal((await a.b.queryRetiredFeeds())[0].changedAt,limit)
  a.db.prepare('UPDATE feed_revisions SET changedAt=?,resetAt=?').run(Number.MAX_SAFE_INTEGER,Number.MAX_SAFE_INTEGER)
  await a.b.deleteFeed(1)
  await a.b.insertFeed(feed)
  const revision=(await a.b.queryRetiredFeeds())[0]
  assert.ok(revision.changedAt<limit&&revision.resetAt<revision.changedAt)
})

test('retention cannot erase the unsubscribe cutoff when the last edited RSS article expires',async t=>{
  const a=rssReplica(t)
  const cutoff=Date.now()+3600000
  const feed=a.db.prepare('SELECT * FROM rss_feeds').get()
  a.db.prepare("INSERT INTO feed_revisions VALUES ('feed',?,1,?)").run(cutoff+1,cutoff)
  for(const read of [true,false,true]) await a.b.updateArticleReadStatus(1,read)
  a.db.exec('UPDATE rss_articles SET dateAdded=1')
  await a.b.cleanupExpiredArticles(1,feed.unreadRetentionDays,feed.readRetentionDays)
  await a.b.cleanupExpiredArticles(1,feed.unreadRetentionDays,feed.readRetentionDays)
  assert.equal(a.row(),undefined)
  await a.b.updateFeed({...feed,title:'new title'})
  await a.b.deleteFeed(1)
  await a.b.insertFeed(feed)
  const [revision]=await a.b.queryRetiredFeeds()
  assert.ok(revision.resetAt>=cutoff+3)
  assert.equal(a.db.prepare('SELECT count(*) n FROM citeora_app_metadata').get().n,0)
})

test('a full response that could not be stored is retried and does not advance the validator',async t=>{
  const {page,DBHelper:b,RssParser}=fixture(t)
  Object.assign(page,{activeTabType:'subscription',selectedFeedId:0,feedViewToken:0,rssLoadToken:0,feedDataVersion:1,tabRestored:true,articles:[]})
  const gate=Promise.withResolvers(),requests=[],cache=[],tags=[]
  b.queryAllFeeds=async()=>[1,2].map(id=>({id,title:'feed'+id,url:String(id),notModifiedStreak:0,etag:'old',lastModified:''}))
  b.queryArticlesByFeedIdPage=async()=>cache.slice()
  b.updateFeedRefreshState=async feed=>{if(feed.id===2)tags.push(feed.etag)}
  b.cleanupExpiredArticles=async()=>{}
  b.insertArticleIfAbsent=async article=>{if(requests.length===2)throw Error('busy');cache.push(article);return true}
  RssParser.prototype.fetchFeed=async(url,etag)=>{
    requests.push(url)
    if(url==='1')await gate.promise
    return {notModified:false,articles:url==='2'?[{id:42,title:'Why music',author:'Dr. X',publishDate:0}]:[],
      etag:etag?'missed':'saved',lastModified:''}
  }
  const first=page.refreshCurrentFeed()
  await Promise.resolve()
  page.activeTabType='feed'
  page.selectedFeedId=2
  await page.loadFeedData(2)
  gate.resolve()
  await first
  assert.deepEqual(requests,['1','2','2'])
  assert.deepEqual(tags,['saved'])
  assert.equal(page.articles[0].id,42)
})

test('a partially persisted feed retries failed rows and only acknowledges a complete response',async t=>{
  for (const persistent of [true,false]) {
    const {DBHelper:b,RssParser}=fixture(t)
    const stored=[],tags=[],downloads=new Map()
    let failures=0
    b.queryAllFeeds=async()=>[{id:1,title:'Feed',url:'feed',etag:'old',lastModified:'',notModifiedStreak:0}]
    b.updateFeedRefreshState=async feed=>tags.push(feed.etag)
    b.insertArticleIfAbsent=async article=>{
      if(article.id===2 && (++failures===1 || persistent))throw Error('busy')
      stored.push(article.id)
      return true
    }
    const parser=new RssParser()
    parser.fetchFeed=async()=>({notModified:false,etag:'saved',lastModified:'',
      articles:[2,1].map(id=>({id,title:'Why music '+id,author:'Dr. X',publishDate:0}))})
    await parser.syncAllFeeds(downloads)
    assert.equal(failures,2)
    assert.deepEqual(stored,persistent?[1]:[1,2])
    assert.deepEqual(tags,persistent?[]:['saved'])
    assert.equal(downloads.has(1),!persistent)
  }
})

test('changing URL during the selected feed’s own download fetches the new address once',async t=>{
  const {page,DBHelper:b,RssParser}=fixture(t)
  Object.assign(page,{activeTabType:'feed',selectedFeedId:1,feedViewToken:0,rssLoadToken:0,feedDataVersion:1,tabRestored:true,articles:[]})
  const gate=Promise.withResolvers(),requests=[]
  let url='old'
  b.queryAllFeeds=async()=>[{id:1,title:url,url,notModifiedStreak:0,etag:'',lastModified:''}]
  b.queryArticlesByFeedIdPage=async()=>[]
  b.updateFeedRefreshState=b.cleanupExpiredArticles=async()=>{}
  RssParser.prototype.fetchFeed=async u=>{
    requests.push(u)
    if(u==='old')await gate.promise
    return {notModified:false,articles:[],etag:'',lastModified:''}
  }
  const first=page.refreshCurrentFeed()
  await Promise.resolve()
  url='new'
  page.feedDataVersion++
  page.onFeedDataVersionChanged()
  gate.resolve()
  await first
  assert.deepEqual(requests,['old','new'])
})

test('editing the selected empty feed after queuing a refresh fetches the replacement URL',async t=>{
  const {page,DBHelper:b,RssParser}=fixture(t)
  Object.assign(page,{activeTabType:'subscription',selectedFeedId:0,feedViewToken:0,rssLoadToken:0,feedDataVersion:1,tabRestored:true,articles:[]})
  const gate=Promise.withResolvers(),requests=[],cache=[]
  let url='old'
  b.queryAllFeeds=async()=>[1,2].map(id=>({id,title:'feed'+id,url:id===1?'1':url,notModifiedStreak:0,etag:'',lastModified:''}))
  b.queryArticlesByFeedIdPage=async()=>cache.slice()
  b.updateFeedRefreshState=b.cleanupExpiredArticles=async()=>{}
  b.insertArticleIfAbsent=async (article,requested)=>{if(requested!==url)return false;cache.push(article);return true}
  RssParser.prototype.fetchFeed=async u=>{
    requests.push(u)
    if(u==='1')await gate.promise
    return {notModified:false,articles:u!=='1'?[{id:42,title:'Why music',author:'Dr. X',publishDate:0}]:[],etag:'',lastModified:''}
  }
  const first=page.refreshCurrentFeed()
  await Promise.resolve()
  page.activeTabType='feed'
  page.selectedFeedId=2
  await page.loadFeedData(2)
  url='new'
  page.feedDataVersion++
  page.onFeedDataVersionChanged()
  await new Promise(r=>setImmediate(r))
  gate.resolve()
  await first
  assert.deepEqual(requests,['1','old','new'])
  assert.equal(page.articles[0].id,42)
})

test('the sidebar refresh-all and the active page share the same full download',async t=>{
  const {page,DBHelper:b,RssParser}=fixture(t)
  Object.assign(page,{activeTabType:'subscription',selectedFeedId:0,feedViewToken:0,rssLoadToken:0,feedDataVersion:1,tabRestored:true,articles:[]})
  const gate=Promise.withResolvers(),requests=[],cleaned=[]
  b.queryAllFeeds=async()=>[1,2].map(id=>({id,title:'feed'+id,url:String(id),notModifiedStreak:0,etag:'old',lastModified:''}))
  b.queryArticlesByFeedIdPage=async()=>[]
  b.updateFeedRefreshState=b.refreshAllHasPrimaryAttachment=async()=>{}
  b.cleanupExpiredArticles=async id=>cleaned.push(id)
  RssParser.prototype.fetchFeed=async(u,etag)=>{
    requests.push([u,etag])
    if(u==='1')await gate.promise
    return {notModified:false,articles:[],etag:'',lastModified:''}
  }
  const treeText=source('components/CollectionTree')
  const treeCode=treeText.slice(treeText.indexOf('  private async refreshAllFeeds('),treeText.indexOf('  private showEditFeed('))
  const tree=load('class Tree{'+treeCode+'}',{DBHelper:b,RssParser,hilog,DOMAIN:0,TAG:''},'new Tree()')
  Object.assign(tree,{feeds:await b.queryAllFeeds(),loadCollections(){},loadWebsites(){},loadFeeds(){},
    onRefreshAllFeeds:()=>page.refreshCurrentFeed(true)})
  const first=tree.refreshAll()
  await Promise.resolve()
  page.activeTabType='feed'
  page.selectedFeedId=2
  await page.loadFeedData(2)
  gate.resolve()
  await first
  assert.deepEqual(requests,[['1',undefined],['2',undefined]])
  assert.deepEqual(cleaned,[1,2])
  assert.match(index,/onRefreshAllFeeds:[^}]*refreshCurrentFeed\(true\)/)
})

test('a concurrent sidebar refresh forces only the conditional responses still missing bodies',async t=>{
  const {page,DBHelper:b,RssParser}=fixture(t)
  Object.assign(page,{activeTabType:'subscription',selectedFeedId:0,feedViewToken:0,rssLoadToken:0,feedDataVersion:1,tabRestored:true,articles:[]})
  const gate=Promise.withResolvers(),requests=[],cleaned=[]
  b.queryAllFeeds=async()=>[1,2].map(id=>({id,title:'feed'+id,url:String(id),notModifiedStreak:0,etag:'old',lastModified:''}))
  b.queryAllFeedsArticlesPage=async()=>[]
  b.updateFeedRefreshState=async()=>{}
  b.cleanupExpiredArticles=async id=>cleaned.push(id)
  RssParser.prototype.fetchFeed=async(u,etag)=>{
    requests.push([u,etag])
    if(u==='1')await gate.promise
    return {notModified:u==='2'&&!!etag,articles:[],etag:'',lastModified:''}
  }
  const first=page.refreshCurrentFeed()
  await Promise.resolve()
  const second=page.refreshCurrentFeed(true)
  gate.resolve()
  await Promise.all([first,second])
  assert.deepEqual(requests,[['1','old'],['2','old'],['2',undefined]])
  assert.deepEqual(cleaned,[1,2])
})

test('aggregate RSS refresh uses the actual response from a joined in-flight fetch',async t=>{
  for(const status of [200,304]){
    const {RssParser,DBHelper:b}=fixture(t),gate=Promise.withResolvers(),downloads=new Map()
    const feed={id:1,title:'feed',url:'feed',etag:'old',notModifiedStreak:0}
    b.queryAllFeeds=async()=>[{...feed,notModifiedStreak:status===200?1:0}]
    b.updateFeedRefreshState=async()=>{}
    let calls=0
    RssParser.prototype.fetchFeed=async()=>{
      calls++
      await gate.promise
      return {notModified:status===304,articles:[],etag:'',lastModified:''}
    }
    const background=new RssParser().syncFeed(feed)
    const all=new RssParser().syncAllFeeds(downloads)
    await Promise.resolve()
    gate.resolve()
    await Promise.all([background,all])
    assert.equal(downloads.has(1),status===200)
    assert.equal(calls,1)
  }
})

test('a full aggregate fetch for an old URL cannot suppress the empty replacement feed',async t=>{
  const {page,DBHelper:b,RssParser}=fixture(t)
  Object.assign(page,{activeTabType:'subscription',selectedFeedId:0,feedViewToken:0,rssLoadToken:0,
    feedDataVersion:1,tabRestored:true,articles:[]})
  const started=Promise.withResolvers(),gate=Promise.withResolvers(),requests=[]
  let url='old'
  b.queryAllFeeds=async()=>[{id:1,title:url,url,notModifiedStreak:0}]
  b.queryArticlesByFeedIdPage=async()=>[]
  b.cleanupExpiredArticles=async()=>{}
  RssParser.prototype.syncFeed=async feed=>{
    requests.push(feed.url)
    if(feed.url==='old'){started.resolve();await gate.promise}
    return 0
  }
  const first=page.refreshCurrentFeed()
  await started.promise
  url='replacement'
  page.activeTabType='feed'
  page.selectedFeedId=1
  await page.loadFeedData(1)
  gate.resolve()
  await first
  assert.deepEqual(requests,['old','replacement'])
})

test('switching to an empty feed during aggregate refresh reuses a full fetch but retries a 304 or error',async t=>{
  for(const mode of ['full','304','error']){
    const {page,DBHelper:b,RssParser}=fixture(t)
    Object.assign(page,{activeTabType:'subscription',selectedFeedId:0,feedViewToken:0,rssLoadToken:0,
      feedDataVersion:1,tabRestored:true,articles:[]})
    const gate=Promise.withResolvers(), requests=[]
    b.queryAllFeeds=async()=>[1,2].map(id=>({id,title:'feed'+id,url:String(id),notModifiedStreak:0,
      etag:mode==='304'?'old':'',lastModified:''}))
    b.queryArticlesByFeedIdPage=async()=>[]
    b.updateFeedRefreshState=b.cleanupExpiredArticles=async()=>{}
    RssParser.prototype.fetchFeed=async(url,etag)=>{
      requests.push(url)
      if(url==='1')await gate.promise
      if(url==='2'&&mode==='error'&&requests.length===2)throw Error('offline')
      return {notModified:!!etag,articles:[],etag:'',lastModified:''}
    }
    const first=page.refreshCurrentFeed()
    await Promise.resolve()
    page.activeTabType='feed'
    page.selectedFeedId=2
    await page.loadFeedData(2)
    gate.resolve()
    await first
    assert.deepEqual(requests,mode==='full'?['1','2']:['1','2','2'],mode)
    await page.refreshCurrentFeed()
    assert.equal(requests.length,mode==='full'?3:4)
  }
})

test('a late empty feed query cannot repeat a manual download that already completed',async t=>{
  const {page,DBHelper:b,RssParser}=fixture(t)
  Object.assign(page,{activeTabType:'feed',selectedFeedId:1,feedViewToken:0,rssLoadToken:0,
    feedDataVersion:1,tabRestored:true,articles:[]})
  const gate=Promise.withResolvers(), query=Promise.withResolvers(), started=Promise.withResolvers(), requests=[]
  let queries=0
  b.queryAllFeeds=async()=>[1,2].map(id=>({id,title:'feed'+id}))
  b.queryArticlesByFeedIdPage=async id=>{
    if(id===2 && ++queries===2){started.resolve();await query.promise}
    return []
  }
  b.cleanupExpiredArticles=async()=>{}
  RssParser.prototype.syncFeed=async feed=>{requests.push(feed.id);if(feed.id===1)await gate.promise;return 0}
  const first=page.refreshCurrentFeed()
  await Promise.resolve()
  page.selectedFeedId=2
  await page.loadFeedData(2)
  gate.resolve()
  await started.promise
  await page.refreshCurrentFeed()
  query.resolve()
  await first
  assert.deepEqual(requests,[1,2])
})

test('a deferred empty feed populated in the background preserves the newly opened article',async t=>{
  const {page,DBHelper:b,RssParser}=fixture(t)
  Object.assign(page,{activeTabType:'feed',selectedFeedId:1,feedViewToken:0,rssLoadToken:0,
    feedDataVersion:1,tabRestored:true,articles:[]})
  const gate=Promise.withResolvers(), requests=[]
  const cache=[]
  b.queryAllFeeds=async()=>[1,2].map(id=>({id,title:'feed'+id}))
  b.queryArticlesByFeedIdPage=async()=>cache.slice()
  b.cleanupExpiredArticles=async()=>{}
  RssParser.prototype.syncFeed=async feed=>{requests.push(feed.id);await gate.promise;return 1}
  const first=page.refreshCurrentFeed()
  await Promise.resolve()
  page.selectedFeedId=2
  await page.loadFeedData(2)
  cache.push({id:20,feedId:2})
  await page.loadArticles(2)
  page.selectedArticleId=20
  page.selectedArticle=cache[0]
  gate.resolve()
  await first
  assert.deepEqual(requests,[1])
  assert.equal(page.selectedArticleId,20)
  assert.equal(page.selectedArticle,cache[0])
})

test('a busy feed defers the first download for the last selected empty feed only',async t=>{
  for(const last of [2,3,0]){
    const {page,DBHelper:b,RssParser}=fixture(t)
    Object.assign(page,{activeTabType:'feed',selectedFeedId:1,feedViewToken:0,rssLoadToken:0,
      feedDataVersion:1,tabRestored:true,articles:[]})
    const gate=Promise.withResolvers(), requests=[]
    b.queryAllFeeds=async()=>[1,2,3].map(id=>({id,title:'feed'+id}))
    b.queryArticlesByFeedIdPage=async id=>requests.includes(id)?[{id}]:[]
    b.cleanupExpiredArticles=async()=>{}
    RssParser.prototype.syncFeed=async feed=>{
      requests.push(feed.id)
      if(feed.id===1)await gate.promise
      return 1
    }
    const first=page.refreshCurrentFeed()
    await Promise.resolve()
    page.selectedFeedId=2
    await page.loadFeedData(2)
    if(last===3){
      page.selectedFeedId=3
      await page.loadFeedData(3)
    }else if(!last){
      page.activeTabType='library'
      page.selectedFeedId=0
    }
    gate.resolve()
    await first
    assert.deepEqual(requests,last?[1,last]:[1])
    if(last)assert.deepEqual(page.articles,[{id:last}])
    assert.equal(page.isRefreshing,false)
    assert.equal(page.isLoadingArticles,false)
  }
})

test('a persistent RSS write failure still displays committed rows across a second manual refresh',async t=>{
  const {page,DBHelper:b,RssParser}=fixture(t)
  Object.assign(page,{activeTabType:'feed',selectedFeedId:1,feedViewToken:0,rssLoadToken:0,
    feedDataVersion:1,tabRestored:true,articles:[]})
  const cache=[],tags=[],notices=[]
  page.showToast=msg=>notices.push(msg)
  b.queryAllFeeds=async()=>[{id:1,title:'Feed',url:'feed',etag:'old',lastModified:'',notModifiedStreak:0}]
  b.queryArticlesByFeedIdPage=async()=>cache.slice()
  b.cleanupExpiredArticles=async()=>{}
  b.updateFeedRefreshState=async feed=>tags.push(feed.etag)
  let attempts=0
  b.insertArticleIfAbsent=async article=>{
    if(article.id===2 || (article.id===3 && ++attempts===1))throw Error('busy')
    if(cache.some(r=>r.id===article.id))return false
    cache.push(article)
    return true
  }
  RssParser.prototype.fetchFeed=async()=>({notModified:false,etag:'saved',lastModified:'',
    articles:[3,2,1].map(id=>({id,title:'Why music '+id,author:'Dr. X',publishDate:0}))})
  await page.loadFeedData(1)
  assert.deepEqual(page.articles.map(r=>r.id),[1,3])
  assert.equal(page.feedDataVersion,2)
  await page.refreshCurrentFeed()
  assert.deepEqual(page.articles.map(r=>r.id),[1,3])
  assert.equal(page.loadErrorMessage,'')
  assert.equal(page.feedDataVersion,2)
  assert.equal(notices.length,2)
  assert.deepEqual(tags,[])
})

test('partial RSS writes update badges during background and sidebar sync without acknowledging a full response',async t=>{
  for (const kind of ['background','sidebar']) {
    const {DBHelper:b,RssParser}=fixture(t)
    const feed={id:1,title:'Feed',url:'feed',etag:'old',lastModified:'',notModifiedStreak:0,lastSyncTime:0,refreshIntervalMinutes:5}
    const cache=[],tags=[]
    b.queryAllFeeds=async()=>[feed]
    b.updateFeedRefreshState=async row=>tags.push(row.etag)
    b.insertArticleIfAbsent=async article=>{
      if(article.id===2)throw Error('busy')
      cache.push(article.id)
      return true
    }
    RssParser.prototype.fetchFeed=async()=>({notModified:false,etag:'saved',lastModified:'',
      articles:[2,1].map(id=>({id,title:'Why music '+id,author:'Dr. X',publishDate:0}))})
    const tree=source('components/CollectionTree')
    const body=kind==='background'?methods('async autoRefresh(', 'get isLibraryView('):
      tree.slice(tree.indexOf('  private async refreshFeed('),tree.indexOf('  private async refreshAllFeeds('))
    const owner=load('class Owner{'+body+'}',{DBHelper:b,RssParser,hilog,DOMAIN:0,TAG:''},'new Owner()')
    Object.assign(owner,{feedDataVersion:1,rssRetryNotBefore:new Map(),rssFailCount:new Map(),findFeedById:()=>feed})
    if(kind==='background'){
      await owner.autoRefresh()
      assert.equal(owner.rssFailCount.get(1),1)
      assert.ok(owner.rssRetryNotBefore.has(1))
    }else{
      await owner.refreshFeed(1)
      assert.equal(owner.refreshingFeedId,0)
    }
    assert.equal(owner.feedDataVersion,2,kind)
    assert.deepEqual(cache,[1])
    assert.deepEqual(tags,[])
  }
})

test('legacy subscriptions without a revision forget retired seen identities and preserve newer reads',async t=>{
  const a=rssReplica(t)
  const article={feedId:1,isRead:false,guid:'a',title:'old',author:'A',publishDate:1,publication:'x',
    summary:'',doi:'',keywords:'',link:'',pdfLink:'',contentFingerprint:'aa'}
  a.db.exec("DELETE FROM rss_articles WHERE guid='a';UPDATE rss_feeds SET etag='old',lastModified='old',lastSyncTime=3,notModifiedStreak=2")
  await a.b.insertArticleIfAbsent(article,'feed')
  a.db.exec("UPDATE rss_articles SET dateAdded=1,readModifiedAt=123 WHERE guid='a';UPDATE rss_seen_articles SET lastSeenAt=145")
  await a.b.cleanupExpiredArticles(1,30,3)
  a.db.exec("UPDATE rss_articles SET isRead=1,readModifiedAt=320 WHERE guid='untouched'")
  a.db.exec("INSERT INTO rss_seen_articles(feedId,identityKey,lastSeenAt) VALUES(1,'unknown',NULL),(1,'newer',301),(2,'sibling',145)")
  const replay=()=>a.b.commitArchiveSubscriptions([],[],[{feedUrl:'feed',addedKeys:['a'],removedKeys:[],addedAt:[310]}],
    new Map(),[{url:'feed',changedAt:300,active:true,resetAt:200}])
  await replay()
  assert.equal(a.db.prepare('select etag from rss_feeds').get().etag,'')
  assert.equal(a.db.prepare('select count(*) n from citeora_app_metadata').get().n,0)
  assert.equal(await a.b.hasRssSeenArticle(1,'unknown'),false)
  assert.equal(await a.b.hasRssSeenArticle(1,'newer'),true)
  assert.equal(await a.b.hasRssSeenArticle(2,'sibling'),true)
  assert.equal(await a.b.insertArticleIfAbsent({...article,title:'new'},'feed'),true)
  assert.equal(a.db.prepare('select count(*) n from rss_pending_reads').get().n,0)
  assert.equal(a.db.prepare('select count(*) n from rss_articles where isRead=1').get().n,2)
  await replay()
  assert.equal(await a.b.hasRssSeenArticle(1,'a'),true)
})

test('sidebar refresh-all shares an earlier single download but retries changed URLs and failures',async t=>{
  for(const mode of ['full','changed','error','304','deferred']){
    const {page,DBHelper:b,RssParser}=fixture(t)
    Object.assign(page,{activeTabType:'feed',selectedFeedId:1,feedViewToken:0,rssLoadToken:0,
      feedDataVersion:1,tabRestored:true,articles:[]})
    const gate=Promise.withResolvers(),requests=[]
    let url='1'
    b.queryAllFeeds=async()=>[1,2].map(id=>({id,title:'feed'+id,url:id===1?url:'2',notModifiedStreak:0,etag:'old',lastModified:''}))
    b.queryArticlesByFeedIdPage=async()=>[]
    b.updateFeedRefreshState=b.cleanupExpiredArticles=b.refreshAllHasPrimaryAttachment=async()=>{}
    RssParser.prototype.fetchFeed=async(u,etag)=>{
      requests.push(u)
      assert.equal(etag,undefined)
      if(requests.length===1){
        await gate.promise
        if(mode==='error')throw Error('offline')
        if(mode==='304')return {notModified:true}
      }
      return {notModified:false,articles:[],etag:'',lastModified:''}
    }
    const treeText=source('components/CollectionTree')
    const treeCode=treeText.slice(treeText.indexOf('  private async refreshAllFeeds('),treeText.indexOf('  private showEditFeed('))
    const tree=load('class Tree{'+treeCode+'}',{DBHelper:b,RssParser,hilog,DOMAIN:0,TAG:''},'new Tree()')
    Object.assign(tree,{feeds:await b.queryAllFeeds(),loadCollections(){},loadWebsites(){},loadFeeds(){},
      onRefreshAllFeeds:()=>page.refreshCurrentFeed(true)})
    const first=page.loadFeedData(1)
    await new Promise(r=>setImmediate(r))
    const second=tree.refreshAll()
    if(mode==='changed')url='new'
    if(mode==='deferred'){page.selectedFeedId=2;await page.loadFeedData(2)}
    gate.resolve()
    await Promise.all([first,second])
    const expected=mode==='changed'?['1','new','2']:['304','error'].includes(mode)?['1','1','2']:['1','2']
    assert.deepEqual(requests,expected,mode)
    await page.refreshCurrentFeed()
    assert.equal(requests.length,expected.length+1,mode)
  }
})

function rssSyncPage(t) {
  const f=fixture(t),{page,DBHelper:b,db}=f
  Object.assign(page,{activeTabType:'feed',selectedFeedId:1,feedViewToken:0,rssLoadToken:0,
    feedDataVersion:1,tabRestored:true,articles:[]})
  db.exec("INSERT INTO rss_feeds(id,url,title) VALUES(1,'feed','Feed'),(2,'2','Second'),(3,'3','Third')")
  const Feed=load(source('model/RssFeed'),{},'RssFeed')
  const src=source('model/DBHelper')
  const queries=load('class DBHelper {'+src.slice(src.indexOf('  static async queryAllFeeds('),
    src.indexOf('  static async updateFeed('))+'}',{RssFeed:Feed,relationalStore:{RdbPredicates}},'DBHelper')
  b.queryAllFeeds=queries.queryAllFeeds
  Object.setPrototypeOf(queries,b)
  b.store.query=(p,cols)=>b.store.querySql('select '+cols.join(',')+' from '+p.table)
  b.queryArticlesByFeedIdPage=async id=>db.prepare('SELECT * FROM rss_articles WHERE feedId=?').all(id)
  return f
}

function rssSyncResponse(title) {
  return {notModified:false,etag:title,lastModified:'',articles:[{title,guid:'a',author:'Dr. X',publishDate:'2025',
    publication:'',summary:'',doi:'',keywords:'',link:'',pdfLink:''}]}
}

test('retention after RSS registration does not resurrect a cached read as unread',async t=>{
  for(const known of [false,true])for(const guid of ['a','']){
    const a=rssReplica(t)
    const article={...rssSyncResponse('Why music').articles[0],feedId:1,isRead:false,guid,contentFingerprint:'aa'}
    if(known)a.db.exec("INSERT INTO feed_revisions VALUES('feed',100,1,0)")
    a.db.exec('DELETE FROM rss_articles')
    await a.b.insertArticleIfAbsent(article,'feed')
    const now=Date.now(),day=86400000
    a.db.prepare('UPDATE rss_articles SET dateAdded=?,readModifiedAt=?').run(now-10*day,now-8*day)
    a.db.prepare('UPDATE rss_seen_articles SET lastSeenAt=?').run(now-8*day)
    a.b.queryArticleIdByKey=async(id,key)=>a.db.prepare("select id from rss_articles where feedId=? and coalesce(nullif(guid,''),contentFingerprint)=?").get(id,key)?.id??0
    await a.b.commitArchiveSubscriptions([],[],[{feedUrl:'feed',addedKeys:[guid||'aa'],removedKeys:[],addedAt:[now-4*day]}],
      new Map(),[{url:'feed',changedAt:now-5*day,active:true,resetAt:now-6*day}])
    assert.equal(a.db.prepare('select isRead from rss_articles').get().isRead,1)
    assert.equal(await a.b.hasRssSeenArticle(1,guid||'aa'),true)
    await a.b.cleanupExpiredArticles(1,30,3)
    assert.equal(a.db.prepare('select count(*) n from rss_articles').get().n,0)
    assert.equal(await a.b.insertArticleIfAbsent(article,'feed'),false)
  }
})

test('RSS article, pending read and seen mark commit together before publishing an unread badge',async t=>{
  for (const pending of [false,true]) {
    const {page,db,DBHelper:b,RssParser}=rssSyncPage(t)
    if(pending)db.exec("insert into rss_pending_reads values(1,'a',1,12)")
    const save=b.store.insert
    let fail=true
    b.store.insert=(table,row,...args)=>{
      if(table==='rss_seen_articles'&&fail){fail=false;throw Error('busy')}
      return save(table,row,...args)
    }
    RssParser.prototype.fetchFeed=async()=>rssSyncResponse('Why music')
    await page.refreshCurrentFeed()
    assert.equal(db.prepare("select count(*) n from rss_articles").get().n,0)
    assert.equal(db.prepare("select count(*) n from rss_pending_reads").get().n,Number(pending))
    assert.equal(page.feedDataVersion,1)
    assert.equal(page.articles.length,0)
    assert.equal(db.prepare('select etag from rss_feeds where id=1').get().etag,'')
    await page.refreshCurrentFeed()
    assert.equal(page.feedDataVersion,2)
    assert.equal(page.articles[0].isRead,Number(pending))
    assert.equal(await b.hasRssSeenArticle(1,'a'),true)
    assert.equal(db.prepare("select count(*) n from rss_pending_reads").get().n,0)
  }
})

test('RSS refresh-all cannot reuse an old registration after A to B to A, but can reuse a renamed feed',async t=>{
  for(const rename of [false,true]){
    const {page,db,DBHelper:b,RssParser}=rssSyncPage(t)
    const requests=[],gate=Promise.withResolvers(),started=Promise.withResolvers(),gate2=Promise.withResolvers()
    RssParser.prototype.fetchFeed=async url=>{
      requests.push(url)
      if(url==='feed')await gate.promise
      if(url==='2'){started.resolve();await gate2.promise}
      return rssSyncResponse('Why music '+requests.length)
    }
    const first=page.loadFeedData(1)
    await new Promise(r=>setImmediate(r))
    page.selectedFeedId=2
    await page.loadFeedData(2)
    gate.resolve()
    await started.promise
    const feed=db.prepare('SELECT * FROM rss_feeds WHERE id=1').get()
    if(rename)await b.updateFeed({...feed,title:'renamed'})
    else{
      await b.updateFeed({...feed,url:'new'})
      await b.updateFeed({...feed,url:'feed'})
    }
    const all=page.refreshCurrentFeed(true)
    gate2.resolve()
    await Promise.all([first,all])
    assert.deepEqual(requests,rename?['feed','2','3']:['feed','2','feed','3'])
    assert.equal(db.prepare('select title from rss_articles where feedId=1').get().title,rename?'Why music 1':'Why music 3')
  }
})

test('RSS refresh-all queued behind a single download survives a different manual refresh during the cache check',async t=>{
  const {page,DBHelper:b,RssParser}=rssSyncPage(t)
  const requests=[],gate=Promise.withResolvers(),delay=Promise.withResolvers(),started=Promise.withResolvers(),network=Promise.withResolvers()
  let reads=0
  b.queryArticlesByFeedIdPage=async id=>{
    if(id===2&&++reads===2){started.resolve();await delay.promise}
    return []
  }
  RssParser.prototype.fetchFeed=async url=>{
    requests.push(url)
    if(url==='feed')await gate.promise
    if(url==='2')await network.promise
    return {notModified:false,articles:[],etag:'',lastModified:''}
  }
  const first=page.loadFeedData(1)
  await new Promise(r=>setImmediate(r))
  const all=page.refreshCurrentFeed(true)
  page.selectedFeedId=2
  await page.loadFeedData(2)
  gate.resolve()
  await started.promise
  const manual=page.refreshCurrentFeed()
  delay.resolve()
  await new Promise(r=>setImmediate(r))
  network.resolve()
  await Promise.all([first,manual,all])
  assert.deepEqual(requests,['feed','2','3'])
  assert.equal(page.isRefreshing,false)
  assert.equal(page.feedRefreshPass,undefined)
})

test('RSS refresh-all rejects late articles and validators from an earlier registration of the same URL',async t=>{
  for (const notModified of [false,true]) {
    const {db,DBHelper:b,RssParser}=rssSyncPage(t)
    const feed=(await b.queryAllFeeds())[0]
    const gate=Promise.withResolvers()
    const parser=new RssParser()
    parser.fetchFeed=async()=>{await gate.promise;return {...rssSyncResponse('Stale'),notModified}}
    const stale=parser.syncFeed(feed)
    await b.updateFeed({...feed,url:'new'})
    await b.updateFeed({...feed,url:'feed'})
    gate.resolve()
    assert.equal(await stale,0)
    const current=(await b.queryAllFeeds())[0]
    assert.equal(current.etag,'')
    assert.equal(current.lastSyncTime,0)
    assert.equal(current.notModifiedStreak,0)
    assert.equal(db.prepare('select count(*) n from rss_articles').get().n,0)
    parser.fetchFeed=async()=>rssSyncResponse('Current')
    assert.equal(await parser.syncFeed(current),1)
    assert.equal((await b.queryAllFeeds())[0].etag,'Current')
  }
})

test('retention after RSS registration also repairs a lost marker from an earlier version',async t=>{
  const a=rssReplica(t)
  a.db.exec("UPDATE rss_articles SET isRead=1,readModifiedAt=123,dateAdded=1 WHERE guid='a'")
  await a.b.cleanupExpiredArticles(1,30,3)
  assert.equal(await a.b.hasRssSeenArticle(1,'a'),true)
})

test('RSS article and seen mark roll back on a failed marker result during initial subscription',async t=>{
  const a=rssReplica(t)
  a.db.exec('delete from rss_articles')
  const insert=a.b.store.insert
  a.b.store.insert=(table,row,...args)=>table==='rss_seen_articles'?-1:insert(table,row,...args)
  const article={...rssSyncResponse('Why music').articles[0],feedId:1,isRead:false,contentFingerprint:'aa'}
  await assert.rejects(a.b.insertArticle(article))
  assert.equal(a.db.prepare('select count(*) n from rss_articles').get().n,0)
  await assert.rejects(a.b.insertArticleIfAbsent(article,'feed'))
  assert.equal(a.db.prepare('select count(*) n from rss_articles').get().n,0)
})

test('legacy RSS retention before a remote re-registration uses the original date for missing seen markers',async t=>{
  for(const old of [true,false]){
    const a=rssReplica(t)
    const now=Date.now(),day=86400000,added=now-(old?10:5)*day
    a.db.prepare("UPDATE rss_articles SET isRead=1,readModifiedAt=?,dateAdded=? WHERE guid='a'").run(added+100,added)
    await a.b.cleanupExpiredArticles(1,30,3)
    assert.equal(a.db.prepare("SELECT lastSeenAt FROM rss_seen_articles WHERE identityKey='a'").get().lastSeenAt,added)
    await a.b.commitArchiveSubscriptions([],[],[{feedUrl:'feed',addedKeys:['a'],removedKeys:[],addedAt:[now-4*day]}],
      new Map(),[{url:'feed',changedAt:now-5*day,active:true,resetAt:now-6*day}])
    const article={...rssSyncResponse('Why music').articles[0],feedId:1,isRead:false,contentFingerprint:'aa'}
    assert.equal(await a.b.insertArticleIfAbsent(article,'feed'),old)
    if(old){
      assert.equal(a.db.prepare("select isRead from rss_articles where guid='a'").get().isRead,1)
      assert.equal(a.db.prepare('select count(*) n from rss_pending_reads').get().n,0)
    }
  }
})

test('RSS aggregate refresh never joins the retired request after A to B to A',async t=>{
  for(const mode of ['stale','304','error']){
    const {db,DBHelper:b,RssParser,page}=rssSyncPage(t)
    Object.assign(page,{activeTabType:'subscription',selectedFeedId:0})
    b.queryAllFeedsArticlesPage=async()=>db.prepare('SELECT * FROM rss_articles').all()
    db.exec("DELETE FROM rss_feeds WHERE id<>1")
    const feed=(await b.queryAllFeeds())[0]
    const gate=Promise.withResolvers(),requests=[]
    RssParser.prototype.fetchFeed=async url=>{
      requests.push(url)
      if(requests.length===1){
        await gate.promise
        if(mode==='error')throw Error('offline')
        return {...rssSyncResponse('Stale'),notModified:mode==='304'}
      }
      return rssSyncResponse('Current')
    }
    const stale=new RssParser().syncFeed(feed).catch(e=>e.message)
    await b.updateFeed({...feed,url:'new'})
    await b.updateFeed({...feed,url:'feed'})
    const refresh=page.refreshCurrentFeed()
    await new Promise(r=>setImmediate(r))
    const early=requests.length
    gate.resolve()
    await Promise.all([stale,refresh])
    assert.equal(early,2,mode)
    assert.deepEqual(requests,['feed','feed'])
    assert.deepEqual(page.articles.map(a=>a.title),['Current'])
    assert.equal((await b.queryAllFeeds())[0].etag,'Current')
    assert.equal(page.loadErrorMessage,'')
  }
})

function rssAddDialog(b,RssParser,notifications){
  const text=source('components/AddFeedDialog')
  const dialog=load('class Dialog {'+text.slice(text.indexOf('  private async confirmAdd('),text.indexOf('export { AddFeedDialog')),
    {DBHelper:b,RssParser,RssFeed:load(source('model/RssFeed'),{},'RssFeed'),$r:k=>({id:k}),
      I18nUtil:{format:(ctx,key,v)=>v,getString:(_,v)=>v}},'new Dialog()')
  return Object.assign(dialog,{urlInput:'https://example.test/abc',nameInput:'Feed',getUIContext:()=>({getHostContext(){}}),
    unreadRetentionDays:30,readRetentionDays:3,refreshIntervalMinutes:60,controller:{close(){}},
    onFeedAdded:id=>notifications.push(id)})
}

test('adding an RSS feed rolls back every row on a late failure and allows a clean retry',async t=>{
  const {db,DBHelper:b,RssParser}=fixture(t),notifications=[]
  const dialog=rssAddDialog(b,RssParser,notifications)
  const response=rssSyncResponse('First article')
  response.articles.push({...response.articles[0],title:'Second article',guid:'b'})
  RssParser.prototype.fetchFeed=async ()=>({...response,feedTitle:'Title',feedDescription:'D',feedLink:'L'})
  const insert=b.store.insert
  let markers=0,updates=0
  b.notifyLibraryChangedForSync=()=>updates++
  b.store.insert=(table,row,...args)=>{
    if(table==='rss_seen_articles'&&++markers===2)throw Error('busy')
    return insert(table,row,...args)
  }
  await dialog.confirmAdd()
  assert.match(dialog.errorMsg,/busy/)
  assert.equal(updates,0)
  assert.deepEqual(notifications,[])
  const counts=()=>['rss_feeds','feed_revisions','rss_articles','rss_seen_articles'].map(
    table=>db.prepare('select count(*) n from '+table).get().n)
  assert.deepEqual(counts(),[0,0,0,0])
  await dialog.confirmAdd()
  assert.equal(dialog.errorMsg,'')
  assert.deepEqual(counts(),[1,1,2,2])
  assert.equal(updates,1)
  assert.equal(notifications.length,1)
  await dialog.confirmAdd()
  assert.equal(dialog.errorMsg,'app.string.err_save_feed_exists')
  assert.deepEqual(counts(),[1,1,2,2])
  assert.equal(updates,1)
  assert.equal(notifications.length,1)
})

test('concurrent RSS dialogs cannot create duplicate subscriptions and empty feeds remain valid',async t=>{
  const {db,DBHelper:b,RssParser}=fixture(t),notifications=[]
  const dialogs=[rssAddDialog(b,RssParser,notifications),rssAddDialog(b,RssParser,notifications)]
  dialogs[1].urlInput='  '+dialogs[1].urlInput+'  '
  RssParser.prototype.fetchFeed=async ()=>({articles:[],feedTitle:'Title',feedDescription:'D',feedLink:'L'})
  await Promise.all(dialogs.map(d=>d.confirmAdd()))
  assert.equal(db.prepare('select count(*) n from rss_feeds').get().n,1)
  assert.equal(notifications.length,1)
  assert.equal(dialogs.filter(d=>d.errorMsg==='app.string.err_save_feed_exists').length,1)
})

test('RSS URL edits cannot duplicate another subscription or retire the original on rejection',async t=>{
  const {db,DBHelper:b}=rssSyncPage(t)
  const src=source('components/EditFeedDialog')
  const dialog=load('class Dialog {'+src.slice(src.indexOf('  private async confirmSave('),src.indexOf('export { EditFeedDialog')),
    {DBHelper:b},'new Dialog()')
  let updated=0,closed=0
  Object.assign(dialog,{urlInput:' 2 ',nameInput:'Renamed',getFeedId:()=>1,unreadRetentionDays:30,
    readRetentionDays:3,refreshIntervalMinutes:60,controller:{close(){closed++}},onFeedUpdated(){updated++}})
  db.exec("insert into rss_articles(feedId,guid) values(1,'cached')")
  await dialog.confirmSave()
  assert.equal(closed,0)
  assert.equal(updated,0)
  assert.equal(dialog.duplicateUrl,true)
  assert.equal(db.prepare('select url from rss_feeds where id=1').get().url,'feed')
  assert.equal(db.prepare('select count(*) n from rss_articles').get().n,1)
  assert.deepEqual(await b.queryRetiredFeeds(),[])
  dialog.urlInput='unique'
  await dialog.confirmSave()
  assert.equal(closed,1)
  assert.equal(updated,1)
  assert.equal(db.prepare('select url from rss_feeds where id=1').get().url,'unique')
})

test('removing a legacy RSS duplicate only retires the URL after its last subscription leaves',async t=>{
  for(const removing of ['delete','edit']){
    const {db,DBHelper:b}=rssSyncPage(t)
    db.exec("insert into rss_feeds(url,title) values('feed','Duplicate');insert into feed_revisions values('feed',123,1,0)")
    const duplicate=(await b.queryAllFeeds()).find(f=>f.title==='Duplicate')
    if(removing==='delete')await b.deleteFeed(duplicate.id)
    else await b.updateFeed({...duplicate,url:'different'})
    const revision=async()=>(await b.queryRetiredFeeds()).find(r=>r.url==='feed')
    assert.equal((await revision()).active,true)
    assert.equal((await revision()).changedAt,123)
    await b.deleteFeed(1)
    assert.equal((await revision()).active,false)
  }
})

test('a confirmed RSS re-registration keeps old cached reads deduplicated through the 180-day prune',async t=>{
  const {db,DBHelper:b}=rssSyncPage(t)
  b.queryArticleIdByKey=async(id,key)=>db.prepare('SELECT id FROM rss_articles WHERE feedId=? AND guid=?').get(id,key)?.id??0
  const now=Date.now(),day=86400000
  db.exec("DELETE FROM rss_feeds WHERE id<>1; UPDATE rss_feeds SET unreadRetentionDays=365,readRetentionDays=3")
  db.prepare("INSERT INTO feed_revisions VALUES('feed',?,1,0)").run(now-300*day)
  const article={...rssSyncResponse('Why music').articles[0],feedId:1,isRead:false,contentFingerprint:'aa'}
  await b.insertArticleIfAbsent(article,'feed')
  db.prepare("UPDATE rss_articles SET dateAdded=?").run(now-200*day)
  await b.commitArchiveSubscriptions([],[],[{feedUrl:'feed',addedKeys:['a'],removedKeys:[],addedAt:[now-4*day]}],
    new Map(),[{url:'feed',changedAt:now-5*day,active:true,resetAt:now-6*day}])
  assert.equal(db.prepare('select isRead from rss_articles').get().isRead,1)
  await b.cleanupAllExpiredArticles()
  assert.equal(db.prepare('select count(*) n from rss_articles').get().n,0)
  assert.equal(await b.insertArticleIfAbsent(article,'feed'),false)
})

test('legacy RSS survivors with an inactive revision outlive unrelated sync but respect a newer cancellation',async t=>{
  for(const trigger of ['sync','add','startup']){
    const {db,DBHelper:b}=rssSyncPage(t)
    db.exec("delete from rss_feeds where id<>1;insert into rss_articles(feedId,guid,isRead,readModifiedAt) values(1,'a',1,99);insert into feed_revisions values('feed',123,0,0)")
    const feed=(await b.queryAllFeeds())[0]
    if(trigger==='add')assert.equal(await b.insertFeed({...feed}),1)
    if(trigger==='startup'){
      await b.repairSurvivingFeedsUnlocked()
      await b.repairSurvivingFeedsUnlocked()
    }
    await b.commitArchiveSubscriptions([],[],[],new Map(),[{url:'other',active:true,changedAt:320}])
    const repaired=(await b.queryRetiredFeeds()).find(r=>r.url==='feed')
    assert.ok(repaired.active && repaired.changedAt>123)
    assert.equal(db.prepare('select count(*) n from rss_feeds').get().n,1)
    assert.equal(db.prepare("select isRead from rss_articles where guid='a'").get().isRead,1)
    assert.equal(await b.insertFeed({...feed}),-1)
    await b.commitArchiveSubscriptions([],[],[],new Map(),[{url:'feed',active:false,changedAt:repaired.changedAt+10}])
    assert.equal(db.prepare('select count(*) n from rss_feeds').get().n,0)
  }
})

test('RSS duplicate removal and URL edits preserve the greatest known read clock through the last copy',async t=>{
  for(const op of ['edit','delete'])for(const kind of ['live','pending','expired']){
    const {db,DBHelper:b}=rssSyncPage(t)
    db.exec("delete from rss_feeds where id<>1;insert into rss_feeds(id,url,title) values(4,'feed','Duplicate'),(5,'feed','Third');insert into feed_revisions values('feed',123,1,0)")
    const feed=(await b.queryAllFeeds())[0],stamp=Date.now()+120000
    if(kind==='live')db.prepare("insert into rss_articles(feedId,guid,isRead,readModifiedAt) values(1,'a',1,?)").run(stamp)
    if(kind==='pending')db.prepare("insert into rss_pending_reads values(1,'a',1,?)").run(stamp)
    if(kind==='expired')db.prepare("insert into citeora_app_metadata values('rssExpiredRead:1',?)").run(String(stamp))
    if(op==='edit')await b.updateFeed({...feed,url:'changed'})
    else await b.deleteFeed(1)
    await b.deleteFeed(4)
    assert.equal((await b.queryRetiredFeeds()).find(r=>r.url==='feed').changedAt,123)
    await b.deleteFeed(5)
    const id=await b.insertFeed({...feed})
    assert.ok((await b.queryRetiredFeeds()).find(r=>r.url==='feed').resetAt>=stamp,op+'/'+kind)
    db.prepare("insert into rss_articles(feedId,guid) values(?,'a')").run(id)
    await b.commitArchiveSubscriptions([],[],[{feedUrl:'feed',addedKeys:['a'],removedKeys:[],addedAt:[stamp]}],
      new Map(),[{url:'feed',changedAt:stamp-60000,active:true}])
    assert.equal(db.prepare('select isRead from rss_articles where feedId=?').get(id).isRead,0)
  }
})

test('RSS sync applies settings and read changes to all legacy copies without copying network state',async t=>{
  const {db,DBHelper:b}=rssSyncPage(t)
  db.exec("delete from rss_feeds where id<>1;update rss_feeds set etag='first';insert into rss_feeds(id,url,title,etag) values(4,'feed','Duplicate','second'),(5,'feed','Other','third');insert into rss_articles(feedId,guid) values(1,'a'),(4,'a')")
  b.queryArticleIdByKey=async(id,key)=>db.prepare('SELECT id FROM rss_articles WHERE feedId=? AND guid=?').get(id,key)?.id??0
  const feed=(await b.queryAllFeeds())[0]
  await b.commitArchiveSubscriptions([{...feed,title:'Peer',settingsAt:350}],[],
    [{feedUrl:'feed',addedKeys:['a'],removedKeys:[],addedAt:[360]}],new Map(),[{url:'feed',changedAt:320,active:true}])
  assert.deepEqual((await b.queryAllFeeds()).map(f=>[f.title,f.etag]),[['Peer','first'],['Peer','second'],['Peer','third']])
  assert.equal(db.prepare('SELECT count(*) n FROM rss_articles WHERE isRead=1').get().n,2)
  assert.equal(db.prepare('SELECT feedId FROM rss_pending_reads WHERE isRead=1').get().feedId,5)
  await b.deleteFeed(4)
  assert.equal(db.prepare('select isRead from rss_articles where feedId=1').get().isRead,1)
})

test('RSS repeated startup pruning cannot resurrect a just-read 200-day-old article',async t=>{
  const {db,DBHelper:b}=rssSyncPage(t)
  const now=Date.now(),day=86400000
  db.exec("delete from rss_feeds where id<>1;update rss_feeds set unreadRetentionDays=365,readRetentionDays=3")
  const article={...rssSyncResponse('Why music').articles[0],feedId:1,isRead:false,contentFingerprint:'aa'}
  await b.insertArticleIfAbsent(article,'feed')
  db.prepare("update rss_articles set dateAdded=?").run(now-200*day)
  db.prepare("update rss_seen_articles set lastSeenAt=?").run(now-200*day)
  await b.cleanupAllExpiredArticles()
  await b.updateArticleReadStatus(1,true)
  await b.cleanupAllExpiredArticles()
  await b.cleanupAllExpiredArticles()
  assert.equal(db.prepare('select count(*) n from rss_articles').get().n,0)
  assert.equal(await b.insertArticleIfAbsent(article,'feed'),false)
})

test('RSS backoff is scoped to the URL and the subscription generation',async t=>{
  for(const mode of ['edit','re-register','rename']){
    const {db,DBHelper:b,RssParser}=rssSyncPage(t)
    const owner=load('class Owner{'+methods('async autoRefresh(', 'get isLibraryView(')+'}',
      {DBHelper:b,RssParser,hilog,DOMAIN:0,TAG:''},'new Owner()')
    Object.assign(owner,{feedDataVersion:1,rssRetryNotBefore:new Map(),rssFailCount:new Map(),selectedFeedId:0})
    db.exec("delete from rss_feeds where id<>1")
    const feed=(await b.queryAllFeeds())[0]
    const gate=Promise.withResolvers(),started=Promise.withResolvers(),requests=[]
    RssParser.prototype.fetchFeed=async url=>{
      requests.push(url)
      if(requests.length===1){started.resolve();await gate.promise;throw Error('offline')}
      return rssSyncResponse('Current')
    }
    const stale=owner.autoRefresh()
    await started.promise
    if(mode==='rename')await b.updateFeed({...feed,title:'renamed'})
    else await b.updateFeed({...feed,url:'new'})
    if(mode==='re-register')await b.updateFeed({...feed,url:'feed'})
    gate.resolve()
    await stale
    await owner.autoRefresh()
    assert.deepEqual(requests,mode==='rename'?['feed']:['feed',mode==='edit'?'new':'feed'])
    assert.equal(owner.rssFailCount.has(1),mode==='rename')
  }
})

test('RSS cancelling addition during download or transaction leaves no rows or success callback',async t=>{
  for(const phase of ['fetch','insert','dismiss']){
    const {db,DBHelper:b,RssParser}=fixture(t),notifications=[]
    const dialog=rssAddDialog(b,RssParser,notifications)
    const gate=Promise.withResolvers(),started=Promise.withResolvers()
    let closes=0
    dialog.controller.close=()=>closes++
    RssParser.prototype.fetchFeed=async ()=>{
      if(phase!=='insert'){started.resolve();await gate.promise}
      return {...rssSyncResponse('First article'),feedTitle:'Title',feedDescription:'D',feedLink:'L'}
    }
    const insert=b.store.insert
    b.store.insert=async(table,row,...rest)=>{
      if(table==='rss_seen_articles'){started.resolve();await gate.promise}
      return insert(table,row,...rest)
    }
    const op=dialog.confirmAdd()
    await started.promise
    if(phase==='dismiss')dialog.aboutToDisappear()
    else {
      const cancel=source('components/AddFeedDialog').split("Button($r('app.string.btn_cancel'))")[1].split(".onClick(() => {")[1].split("})")[0]
      Function(cancel).call(dialog)
    }
    gate.resolve()
    await op
    assert.deepEqual(notifications,[])
    assert.equal(closes,phase==='dismiss'?0:1)
    for(const table of ['rss_feeds','feed_revisions','rss_articles','rss_seen_articles']){
      assert.equal(db.prepare('select count(*) n from '+table).get().n,0)
    }
    await dialog.confirmAdd()
    assert.equal(notifications.length,1)
  }
})

test('RSS retention date migration is repeatable and eventually prunes unused markers',async t=>{
  const {db,DBHelper:b}=rssSyncPage(t)
  const old=Date.now()-190*86400000
  db.exec('ALTER TABLE rss_seen_articles DROP COLUMN retainedAt')
  db.prepare("INSERT INTO rss_seen_articles VALUES(1,'old',?),(2,'retained',?)").run(old,old)
  const ddl=source('model/DBHelper').match(/'(ALTER TABLE rss_seen_articles ADD COLUMN retainedAt [^']+)'/)[1]
  assert.equal(await b.addColumnIfMissing('rss_seen_articles','retainedAt',ddl),true)
  assert.equal(await b.addColumnIfMissing('rss_seen_articles','retainedAt',ddl),false)
  assert.equal(db.prepare("SELECT lastSeenAt FROM rss_seen_articles WHERE identityKey='old'").get().lastSeenAt,old)
  db.prepare("UPDATE rss_seen_articles SET retainedAt=? WHERE identityKey='retained'").run(Date.now())
  await b.cleanupAllExpiredArticles()
  assert.equal(await b.hasRssSeenArticle(1,'old'),false)
  assert.equal(await b.hasRssSeenArticle(2,'retained'),true)
  db.prepare('UPDATE rss_seen_articles SET retainedAt=?').run(old)
  await b.cleanupAllExpiredArticles()
  assert.equal(await b.hasRssSeenArticle(2,'retained'),false)
})

test('RSS a cancelled fetch cannot close a retry or replace the resulting subscription',async t=>{
  const {db,DBHelper:b,RssParser}=fixture(t),notifications=[]
  const dialog=rssAddDialog(b,RssParser,notifications)
  const gate=Promise.withResolvers()
  let closes=0
  dialog.controller.close=()=>closes++
  RssParser.prototype.fetchFeed=async url=>{
    if(url.endsWith('/abc'))await gate.promise
    return {...rssSyncResponse('First article'),feedTitle:'Title',feedDescription:'D',feedLink:'L'}
  }
  const stale=dialog.confirmAdd()
  dialog.aboutToDisappear()
  dialog.urlInput='https://example.test/second'
  await dialog.confirmAdd()
  gate.resolve()
  await stale
  assert.deepEqual(db.prepare('SELECT url FROM rss_feeds').all().map(row=>row.url),[dialog.urlInput])
  assert.equal(closes,1)
  assert.equal(notifications.length,1)
})

// Exercise the archive writer and reader against separate SQLite subscriptions.
function rssRoundTripReplica(t, changedAt, active, resetAt=0) {
  const x=rssSyncPage(t)
  x.db.exec("DELETE FROM rss_feeds WHERE id<>1; INSERT INTO rss_articles(feedId,guid,isRead) VALUES(1,'cached',0)")
  x.db.prepare("INSERT INTO feed_revisions VALUES('feed',?,?,?)").run(changedAt,active?1:0,resetAt)
  return x
}

test('RSS repaired duplicate survives archive replay without resetting peer reads or resurrecting after a real removal',async t=>{
  const code=readFileSync(join(__dirname,'transfer.cjs'),'utf8').replace("const { test } = require('node:test')","const test=()=>{}")
  const makeTransfer=Function('require','__dirname',code+'\nreturn fixture')(require,__dirname)
  for(const manual of [true,false]){
    const a=rssRoundTripReplica(t,200,false,50),b=rssRoundTripReplica(t,100,true,50),f=makeTransfer()
    await a.DBHelper.repairSurvivingFeedsUnlocked()
    await b.DBHelper.updateArticleReadStatus(1,true)
    const before=b.db.prepare('select isRead,readModifiedAt from rss_articles').get()
    Object.assign(f.db,{queryAllFeeds:a.DBHelper.queryAllFeeds,queryRetiredFeeds:a.DBHelper.queryRetiredFeeds,
      exportReadState:a.DBHelper.exportReadState,commitArchiveSubscriptions:b.DBHelper.commitArchiveSubscriptions})
    assert.ok((await f.backup(manual)).success)
    const revisions=JSON.parse(f.state.output.split('\n')[0]).feedRevisions
    assert.deepEqual(revisions,[{url:'feed',active:true,changedAt:201,resetAt:50,repairedRemovalAt:200}])
    assert.ok((await f.replay(!manual)).success)
    const sync=rev=>b.DBHelper.commitArchiveSubscriptions([],[],[],new Map(),[rev])
    for(const resetAt of [50,200])await sync({url:'feed',active:false,changedAt:200,resetAt})
    assert.deepEqual(await b.DBHelper.queryRetiredFeeds(),revisions)
    assert.deepEqual(b.db.prepare('select isRead,readModifiedAt from rss_articles').get(),before)
    for(const bad of [50,201,-1,2.1,'200',Number.MAX_SAFE_INTEGER]){
      await assert.rejects(sync({...revisions[0],repairedRemovalAt:bad}),/Invalid repaired/)
    }
    const feed=(await b.DBHelper.queryAllFeeds())[0]
    await b.DBHelper.deleteFeed(1)
    const id=await b.DBHelper.insertFeed({...feed})
    b.db.prepare("INSERT INTO rss_articles(feedId,guid,isRead) VALUES(?,'cached',0)").run(id)
    assert.ok((await f.replay(!manual)).success)
    const [current]=await b.DBHelper.queryRetiredFeeds()
    assert.ok(current.resetAt>=before.readModifiedAt && current.active)
    assert.equal(current.repairedRemovalAt,undefined)
    assert.equal(b.db.prepare('select isRead from rss_articles').get().isRead,0)
  }
})

test('RSS repaired survivor preserves original clocks, pending events and independent peer choices',async t=>{
  const a=rssRoundTripReplica(t,200,false),b=rssRoundTripReplica(t,100,true)
  a.db.exec("update rss_articles set readModifiedAt=110;insert into rss_feeds(id,url,title) values(4,'feed','second');"+
    "insert into rss_articles(feedId,guid,isRead,readModifiedAt) values(4,'cached',1,160);"+
    "insert into rss_pending_reads values(1,'later',0,120)")
  await a.DBHelper.repairSurvivingFeedsUnlocked()
  assert.deepEqual(a.db.prepare('select readModifiedAt from rss_articles order by feedId').all().map(r=>r.readModifiedAt),[110,160])
  assert.equal(a.db.prepare('select readModifiedAt from rss_pending_reads').get().readModifiedAt,120)
  const sync=async(from,to)=>{
    const states=[]
    for(const feed of await from.DBHelper.queryAllFeeds()){
      const s={feedUrl:'feed',addedKeys:[],removedKeys:[]}
      await from.DBHelper.exportReadState(feed.id,s,0)
      states.push(s)
    }
    await to.DBHelper.commitArchiveSubscriptions([],[],states,new Map(),await from.DBHelper.queryRetiredFeeds())
  }
  b.db.exec("insert into rss_pending_reads values(1,'later',1,280)")
  await sync(b,a)
  assert.equal(a.db.prepare("select count(*) n from rss_pending_reads where isRead=1 and readModifiedAt=280").get().n,2)
  await sync(a,b)
  await sync(b,a)
  assert.equal(a.db.prepare('select count(*) n from rss_articles where isRead=1 and readModifiedAt=160').get().n,2)
  await a.DBHelper.commitArchiveSubscriptions([],[],[],new Map(),[{url:'feed',changedAt:201,active:false}])
  assert.equal((await a.DBHelper.queryAllFeeds()).length,0)
})

test('RSS GUID-less articles keep their link identity after expiry even with a new title',async t=>{
  const {db,DBHelper:b,RssParser}=rssSyncPage(t)
  const parser=new RssParser(),[feed]=await b.queryAllFeeds()
  let title='Novel theory',guid='',link='https://example.test/item'
  RssParser.prototype.fetchFeed=async ()=>{
    const result=rssSyncResponse(title)
    Object.assign(result.articles[0],{guid,link})
    return result
  }
  assert.equal(await parser.syncFeed(feed),1)
  await b.updateArticleReadStatus(1,true)
  db.exec('update rss_articles set dateAdded=1;delete from rss_seen_articles')
  await b.cleanupAllExpiredArticles()
  assert.equal(db.prepare('select count(*) n from rss_articles').get().n,0)
  title='Novel theory updated'
  assert.equal(await parser.syncFeed(feed),0)
  link='https://example.test/other'
  title='A different article'
  assert.equal(await parser.syncFeed(feed),1)
  guid='different'
  title='A new article with an explicit GUID'
  link='https://example.test/item'
  assert.equal(await parser.syncFeed(feed),1)
})

test('RSS expiry ignores impossible legacy clocks and keeps the best valid read after duplicate handoff',async t=>{
  for(const invalidMetadata of [true,false]){
    const {db,DBHelper:b}=rssSyncPage(t)
    const now=Date.now(),stamp=now+120000
    db.exec("delete from rss_feeds where id<>1;insert into rss_feeds(id,url,title) values(4,'feed','second')")
    const feed=(await b.queryAllFeeds())[0]
    db.prepare("insert into rss_articles(feedId,guid,isRead,dateAdded,readModifiedAt) values(1,'cached',1,1,?),(4,'legacy',1,1,?),(4,'valid',1,1,?)")
      .run(stamp,Number.MAX_SAFE_INTEGER,stamp-1)
    await b.deleteFeed(1)
    if(invalidMetadata)db.prepare("update citeora_app_metadata set metadataValue=? where metadataKey='rssExpiredRead:4'").run(String(Number.MAX_SAFE_INTEGER))
    await b.cleanupExpiredArticles(4,30,3)
    const best=invalidMetadata?stamp-1:stamp
    assert.equal(await b.greatestFeedReadClockUnlocked(4),best)
    await b.deleteFeed(4)
    const id=await b.insertFeed({...feed})
    assert.equal((await b.queryRetiredFeeds())[0].resetAt,best)
    db.prepare("insert into rss_articles(feedId,guid,isRead) values(?,'cached',0)").run(id)
    await b.commitArchiveSubscriptions([],[],[{feedUrl:'feed',addedKeys:['cached'],removedKeys:[],addedAt:[best]}],
      new Map(),[{url:'feed',active:true,changedAt:now+60000}])
    assert.equal(db.prepare('select isRead from rss_articles').get().isRead,0)
  }
})

test('RSS successful manual refresh clears only the recovered generation and allows the next due retry',async t=>{
  for(const mode of ['current','all','menu']){
    const {db,DBHelper:b,RssParser,page}=rssSyncPage(t)
    const body=methods('async autoRefresh(', 'get isLibraryView(')
    const auto=load('class Owner{'+body+'}',{DBHelper:b,RssParser,hilog,DOMAIN:0,TAG:''},'new Owner()')
    Object.assign(page,{rssRetryNotBefore:new Map(),rssFailCount:new Map(),autoRefresh:auto.autoRefresh})
    db.exec('DELETE FROM rss_feeds WHERE id=3; UPDATE rss_feeds SET refreshIntervalMinutes=5')
    let calls=0
    RssParser.prototype.fetchFeed=async url=>{
      if(url!=='feed'||++calls<=3)throw Error('offline')
      return rssSyncResponse('Recovered')
    }
    for(let i=0;i<3;i++){
      page.rssRetryNotBefore.clear()
      await page.autoRefresh()
    }
    assert.equal(page.rssFailCount.get(1),3)
    page.clearManualRssRetry({id:1,url:'feed',subscriptionResetAt:100})
    assert.equal(page.rssFailCount.get(1),3)
    if(mode==='menu'){
      const code=source('components/CollectionTree')
      const tree=load('class Menu{'+code.slice(code.indexOf('  private async refreshFeed('),
        code.indexOf('  private async refreshAllFeeds('))+'}',{DBHelper:b,RssParser,hilog,DOMAIN:0,TAG:''},'new Menu()')
      const [feed]=await b.queryAllFeeds()
      Object.assign(tree,{findFeedById:()=>feed,loadFeeds:noop,feedDataVersion:1,
        onFeedRefreshed:row=>page.clearManualRssRetry(row)})
      assert.match(index,/onFeedRefreshed:.*this\.clearManualRssRetry\(feed\)/)
      await tree.refreshFeed(1)
    }else await page.refreshCurrentFeed(mode==='all')
    assert.equal(page.rssFailCount.has(1),false)
    assert.equal(page.rssFailCount.get(2),3)
    db.prepare('update rss_feeds set lastSyncTime=? where id=1').run(Date.now()-6*60000)
    await page.autoRefresh()
    assert.equal(calls,5)
  }
})

test('RSS add keeps all submitted settings together when edits arrive during download',async t=>{
  const {db,DBHelper:b,RssParser}=fixture(t),notifications=[]
  const dialog=rssAddDialog(b,RssParser,notifications),gate=Promise.withResolvers()
  RssParser.prototype.fetchFeed=async ()=>{
    await gate.promise
    return {...rssSyncResponse('First article'),feedTitle:'Title',feedDescription:'D',feedLink:'L'}
  }
  const op=dialog.confirmAdd()
  Object.assign(dialog,{urlInput:'https://example.test/other',nameInput:'Other',unreadRetentionDays:8,
    readRetentionDays:2,refreshIntervalMinutes:5})
  gate.resolve()
  await op
  const row=db.prepare('select * from rss_feeds').get()
  assert.deepEqual([row.url,row.title,row.unreadRetentionDays,row.readRetentionDays,row.refreshIntervalMinutes],
    ['https://example.test/abc','Feed',30,3,60])
  assert.equal(notifications.length,1)
})

let makeRssTransfer
async function relayRssArchive(from,to){
  // Compile the transfer harness once but keep every relay's state isolated.
  if(!makeRssTransfer){
    const code=readFileSync(join(__dirname,'transfer.cjs'),'utf8').replace("const { test } = require('node:test')","const test=()=>{}")
    makeRssTransfer=Function('require','__dirname',code+'\nreturn fixture')(require,__dirname)
  }
  const f=makeRssTransfer()
  Object.assign(f.db,{queryAllFeeds:from.DBHelper.queryAllFeeds,queryRetiredFeeds:from.DBHelper.queryRetiredFeeds,
    exportReadState:from.DBHelper.exportReadState,commitArchiveSubscriptions:to.DBHelper.commitArchiveSubscriptions})
  const exported=await f.backup(false)
  assert.ok(exported.success,exported.message)
  const imported=await f.replay(true)
  assert.ok(imported.success,imported.message)
}

test('RSS delayed removal evidence reverses only inferred resets in either archive order',async t=>{
  for(const first of ['repair','relay']){
    const a=rssRoundTripReplica(t,200,false,50),b=rssRoundTripReplica(t,210,true,50)
    a.db.exec("UPDATE rss_articles SET isRead=1,readModifiedAt=110;INSERT INTO rss_pending_reads VALUES(1,'pending',1,160)")
    const stale=await a.DBHelper.queryRetiredFeeds()
    await b.DBHelper.commitArchiveSubscriptions([],[],[],new Map(),stale)
    assert.deepEqual((await b.DBHelper.queryRetiredFeeds())[0].observedResets,[50,200])
    await a.DBHelper.repairSurvivingFeedsUnlocked()
    if(first==='relay')await relayRssArchive(b,a)
    await relayRssArchive(a,b)
    await relayRssArchive(b,a)
    for(const f of [a,b]){
      await f.DBHelper.commitArchiveSubscriptions([],[],[],new Map(),stale)
      assert.deepEqual(await f.DBHelper.queryRetiredFeeds(),[
        {url:'feed',active:true,changedAt:210,resetAt:50,repairedRemovalAt:200}])
      assert.equal(f.db.prepare('select isRead from rss_articles').get().isRead,1)
      assert.equal(f.db.prepare('select readModifiedAt from rss_pending_reads').get().readModifiedAt,160)
    }
    const real=rssRoundTripReplica(t,230,true,200)
    await relayRssArchive(a,real)
    assert.equal((await real.DBHelper.queryRetiredFeeds())[0].resetAt,200)
    assert.equal(real.db.prepare('select isRead from rss_articles').get().isRead,0)
    await relayRssArchive(real,a)
    assert.equal(a.db.prepare('select isRead from rss_articles').get().isRead,0)
  }
})

test('RSS independently repaired removals survive multiple replays and a genuine later unsubscribe',async t=>{
  const a=rssRoundTripReplica(t,200,false),b=rssRoundTripReplica(t,300,false)
  const stale=[...await a.DBHelper.queryRetiredFeeds(),...await b.DBHelper.queryRetiredFeeds()]
  for(const f of [a,b]){
    f.db.exec('UPDATE rss_articles SET isRead=1,readModifiedAt=110')
    await f.DBHelper.repairSurvivingFeedsUnlocked()
  }
  await relayRssArchive(a,b)
  await relayRssArchive(b,a)
  for(const f of [a,b]){
    const b=f.DBHelper
    const replay=changes=>b.commitArchiveSubscriptions([],[],[],new Map(),changes)
    for(const batch of [stale,stale.slice().reverse(),stale])await replay(batch)
    const [revision]=await b.queryRetiredFeeds()
    assert.deepEqual(revision,{url:'feed',active:true,changedAt:301,resetAt:0,repairedRemovalAt:300,repairedRemovals:[200]})
    assert.equal(f.db.prepare('select isRead from rss_articles').get().isRead,1)
    for(const bad of [{repairedRemovals:'200'},{repairedRemovals:[0]},{repairedRemovals:[350]},
      {observedResets:[0,50]},{resetAt:150,observedResets:[99,10,150]}]){
      await assert.rejects(replay([{...revision,...bad}]),/Invalid (observed|repaired)/)
    }
    assert.deepEqual(await b.queryRetiredFeeds(),[revision])
    const [feed]=await b.queryAllFeeds()
    await replay([{url:'feed',active:false,changedAt:400}])
    await replay([revision])
    assert.equal((await b.queryAllFeeds()).length,0)
    await b.insertFeed({...feed})
    assert.equal((await b.queryRetiredFeeds())[0].resetAt,400)
    assert.equal(f.db.prepare("select count(*) n from citeora_app_metadata where metadataKey='rssRepair:feed'").get().n,0)
  }
})

test('RSS delayed corrections survive an intervening inactive revision without reopening it early',async t=>{
  const {DBHelper:b}=rssRoundTripReplica(t,100,true,50)
  const [feed]=await b.queryAllFeeds()
  const replay=(event,includeFeed=false)=>b.commitArchiveSubscriptions(includeFeed?[{...feed}]:[],[],[],new Map(),
    [{url:'feed',resetAt:50,...event}])
  await replay({active:false,changedAt:200})
  await replay({active:false,changedAt:300})
  await replay({active:true,changedAt:201,repairedRemovalAt:200},true)
  assert.equal((await b.queryAllFeeds()).length,0)
  await replay({active:true,changedAt:301,repairedRemovalAt:300},true)
  await replay({active:false,changedAt:200})
  assert.equal((await b.queryAllFeeds()).length,1)
  assert.deepEqual(await b.queryRetiredFeeds(),[{url:'feed',active:true,changedAt:301,resetAt:50,
    repairedRemovalAt:300,repairedRemovals:[200]}])
})

test('RSS fragmented link callbacks and RDF identities do not merge distinct expired articles',async t=>{
  for(const kind of ['entity','cdata','rdf','explicit']){
    const {db,DBHelper:b}=rssSyncPage(t)
    const RssArticle=load(source('model/RssArticle').replace('@Observed',''),{},'RssArticle')
    const xml={EventType:{START_TAG:1,END_TAG:2,TEXT:3,CDSECT:4,ENTITY_REFERENCE:5}}
    const Parser=load(source('services/RssParser'),{DBHelper:b,RssArticle,hilog,xml},'RssParser')
    const parser=new Parser(),[feed]=await b.queryAllFeeds()
    let id=1
    parser.fetchFeed=async function(){
      this.resetState()
      const emit=(e,v)=>this.handleToken(e,{getName:()=>v,getText:()=>v})
      const rdf=kind==='rdf'||kind==='explicit'
      if(rdf)this.handleAttribute('about','https://journal.test/article/'+id)
      emit(1,'item');emit(1,'title');emit(3,'Distinct publication '+id);emit(2,'title')
      if(kind==='explicit'){emit(1,'guid');emit(3,'explicit-'+id);emit(2,'guid')}
      emit(1,'link')
      if(rdf)emit(3,'https://journal.test/issue/new')
      else {emit(3,'https://example.test/article?id='+id);emit(kind==='entity'?5:4,'&');emit(3,'source=rss')}
      emit(2,'link')
      this.handleAttribute('href','https://example.test/fulltext.pdf')
      emit(1,'link');emit(2,'link');emit(2,'item')
      const row=this.articles[0]
      assert.equal(row.link,rdf?'https://journal.test/issue/new':'https://example.test/article?id='+id+'&source=rss')
      assert.equal(row.pdfLink,'https://example.test/fulltext.pdf')
      assert.equal(row.guid,kind==='explicit'?'explicit-'+id:rdf?'https://journal.test/article/'+id:'')
      return {...rssSyncResponse('unused'),articles:this.articles}
    }
    assert.equal(await parser.syncFeed(feed),1)
    await b.updateArticleReadStatus(1,true)
    db.exec('update rss_articles set dateAdded=1')
    await b.cleanupAllExpiredArticles()
    assert.equal(await parser.syncFeed(feed),0)
    id=2
    assert.equal(await parser.syncFeed(feed),1)
  }
})

test('RSS fractional legacy clocks cannot eclipse valid live, pending or expired choices',async t=>{
  const {db,DBHelper:b}=rssRoundTripReplica(t,100,true)
  const stamp=Date.now()+120000
  db.prepare("UPDATE rss_articles SET isRead=1,readModifiedAt=?").run(stamp)
  db.exec("insert into rss_feeds(id,url,title) values(4,'feed','second')")
  db.prepare("insert into rss_articles(feedId,guid,isRead,dateAdded,readModifiedAt) values(4,'legacy',1,1,?),(4,'valid',1,1,?)")
    .run(stamp+0.5,stamp-1)
  db.prepare("insert into rss_pending_reads values(4,'later',1,?)").run(stamp+0.75)
  db.prepare("insert into citeora_app_metadata values('rssExpiredRead:4',?)").run(String(stamp+1.5))
  assert.equal(await b.greatestFeedReadClockUnlocked(4),stamp-1)
  const state={feedUrl:'feed',addedKeys:[],removedKeys:[]}
  await b.exportReadState(4,state,0)
  assert.deepEqual(state.addedAt,[1,1,stamp-1])
  await b.deleteFeed(1)
  assert.equal(await b.greatestFeedReadClockUnlocked(4),stamp)
  await b.cleanupExpiredArticles(4,30,3)
  assert.equal(await b.greatestFeedReadClockUnlocked(4),stamp)
  const [feed]=await b.queryAllFeeds()
  await b.deleteFeed(4)
  const id=await b.insertFeed({...feed})
  assert.equal((await b.queryRetiredFeeds())[0].resetAt,stamp)
  db.prepare("insert into rss_articles(feedId,guid,isRead) values(?,'cached',0)").run(id)
  await b.commitArchiveSubscriptions([],[],[{feedUrl:'feed',addedKeys:['cached'],removedKeys:[],addedAt:[stamp]}],
    new Map(),[{url:'feed',active:true,changedAt:stamp-60000}])
  assert.equal(db.prepare('select isRead from rss_articles').get().isRead,0)
})

test('RSS repaired archives restore receiver-only live and pending reads after an inferred reset',async t=>{
  const a=rssRoundTripReplica(t,200,false,50),b=rssRoundTripReplica(t,100,true,50),c=rssRoundTripReplica(t,210,true,50)
  b.db.exec("UPDATE rss_articles SET isRead=1,readModifiedAt=110; INSERT INTO rss_pending_reads VALUES(1,'pending',1,140)")
  await relayRssArchive(c,b)
  await relayRssArchive(a,b)
  assert.equal(b.db.prepare('select isRead from rss_articles').get().isRead,0)
  assert.equal(b.db.prepare('select count(*) n from rss_pending_reads').get().n,0)
  assert.equal(b.db.prepare('select count(*) n from rss_deferred_reads').get().n,2)
  const hidden={feedUrl:'feed',addedKeys:[],removedKeys:[]}
  await b.DBHelper.exportReadState(1,hidden,0)
  assert.deepEqual(hidden.addedKeys,[])
  await a.DBHelper.repairSurvivingFeedsUnlocked()
  await relayRssArchive(a,b)
  await relayRssArchive(a,b)
  assert.equal((await b.DBHelper.queryRetiredFeeds())[0].resetAt,50)
  assert.equal(b.db.prepare('select readModifiedAt from rss_articles where isRead=1').get().readModifiedAt,110)
  assert.equal(b.db.prepare("select readModifiedAt from rss_pending_reads where articleKey='pending' and isRead=1").get().readModifiedAt,140)
  assert.equal(b.db.prepare('select count(*) n from rss_deferred_reads').get().n,0)
})

test('RSS partial corrections respect later edits, true barriers and new subscription identities',async t=>{
  for(const mode of ['edit','confirm','url','delete','correct']){
    const {db,DBHelper:b}=rssRoundTripReplica(t,400,true,50)
    db.exec("UPDATE rss_articles SET isRead=1,readModifiedAt=110; INSERT INTO rss_pending_reads VALUES(1,'pending',1,260)")
    const apply=revision=>b.commitArchiveSubscriptions([],[],[],new Map(),[{url:'feed',resetAt:50,...revision}])
    await apply({active:false,changedAt:200})
    await apply({active:false,changedAt:300})
    assert.equal(db.prepare('select count(*) n from rss_deferred_reads').get().n,2)
    if(mode==='url'||mode==='delete'){
      if(mode==='url')await b.updateFeed({...((await b.queryAllFeeds())[0]),url:'replacement'})
      else await b.deleteFeed(1)
      assert.equal(db.prepare('select count(*) n from rss_deferred_reads').get().n,0)
      continue
    }
    db.exec("insert into rss_articles(feedId,guid) values(1,'pending')")
    await apply({active:true,changedAt:301,repairedRemovalAt:300})
    assert.equal(db.prepare("select readModifiedAt from rss_articles where guid='pending' and isRead=1").get().readModifiedAt,260)
    assert.equal(db.prepare("select isRead from rss_articles where guid='cached'").get().isRead,0)
    if(mode==='edit'){
      await b.updateArticleReadStatus(1,true)
      await b.updateArticleReadStatus(1,false)
    }
    if(mode==='confirm')await apply({active:true,changedAt:410,resetAt:200})
    await apply({active:true,changedAt:201,repairedRemovalAt:200})
    const row=db.prepare("select isRead,readModifiedAt from rss_articles where guid='cached'").get()
    assert.equal(row.isRead,mode==='correct'?1:0)
    if(mode==='edit')assert.ok(row.readModifiedAt>300)
    assert.equal(db.prepare('select count(*) n from rss_deferred_reads').get().n,0)
  }
})

test('RSS upgraded pending triggers normalize fractional and oversized clocks on existing databases',async t=>{
  const {db,DBHelper:b}=rssRoundTripReplica(t,100,true,40)
  db.exec("DROP TRIGGER rss_apply_pending_read_v2;DROP TRIGGER rss_apply_promoted_guid;DROP TABLE rss_deferred_reads;"+
    "CREATE TRIGGER rss_apply_pending_read AFTER INSERT ON rss_articles BEGIN SELECT RAISE(ABORT,'legacy trigger'); END;"+
    'CREATE TABLE websites(id INTEGER);CREATE TABLE collections(id INTEGER)')
  for(let i=0;i<2;i++)await b.migrateFeedColumns()
  assert.equal(db.prepare("SELECT count(*) n FROM sqlite_master WHERE name='rss_apply_pending_read'").get().n,0)
  for(const [i,bad] of [120.5,Number.MAX_SAFE_INTEGER,190.5].entries()){
    const guid='rdf'+i,fp='legacy'+i
    db.prepare('insert into rss_pending_reads values(1,?,0,?)').run(guid,bad)
    if(i!==2)db.prepare('insert into rss_pending_reads values(1,?,1,120)').run(fp)
    const article={...rssSyncResponse('Paper '+i).articles[0],feedId:1,isRead:false,guid,contentFingerprint:fp}
    assert.equal(await b.insertArticleIfAbsent(article,'feed'),true)
    const row=db.prepare('select isRead,readModifiedAt from rss_articles where guid=?').get(guid)
    assert.deepEqual([row.isRead,row.readModifiedAt],i===2?[0,41]:[1,120])
  }
  assert.equal(db.prepare('select count(*) n from rss_pending_reads').get().n,0)
})

test('RSS RDF upgrade adopts old fingerprints and applies pending GUID reads without masking explicit GUIDs',async t=>{
  for(const mode of ['expired','cached','newer-local','explicit']){
    const {db,DBHelper:b}=rssSyncPage(t)
    const RssArticle=load(source('model/RssArticle').replace('@Observed',''),{},'RssArticle')
    const xml={EventType:{START_TAG:1,END_TAG:2,TEXT:3,CDSECT:4,ENTITY_REFERENCE:5}}
    const Parser=load(source('services/RssParser'),{DBHelper:b,RssArticle,hilog,xml},'RssParser')
    const parser=new Parser(),[feed]=await b.queryAllFeeds(),guid='https://journal.test/article/1'
    const title='Paper one',link='https://journal.test/issue/new',fp=Parser.generateFingerprint(title,'','')
    const old=RssArticle.of(1,title,'','',link,'')
    old.contentFingerprint=fp
    assert.equal(await b.insertArticleIfAbsent(old,'feed'),true)
    if(mode==='expired'||mode==='explicit'){
      db.exec('update rss_articles set isRead=1, dateAdded=1')
      await b.cleanupAllExpiredArticles()
    }else{
      db.prepare('insert into rss_pending_reads values(1,?,1,160)').run(guid)
      if(mode==='newer-local')db.exec('update rss_articles set isRead=0, readModifiedAt=210')
    }
    parser.fetchFeed=async function(){
      this.resetState()
      const emit=(e,v)=>this.handleToken(e,{getName:()=>v,getText:()=>v})
      this.handleAttribute('about',guid)
      emit(1,'item');emit(1,'title');emit(3,title);emit(2,'title')
      if(mode==='explicit'){emit(1,'guid');emit(3,'different');emit(2,'guid')}
      emit(1,'link');emit(3,link);emit(2,'link');emit(2,'item')
      return {...rssSyncResponse('unused'),articles:this.articles}
    }
    assert.equal(await parser.syncFeed(feed),mode==='explicit'?1:0)
    assert.equal(await parser.syncFeed(feed),0)
    if(mode==='expired'){
      assert.equal(db.prepare('select count(*) n from rss_articles').get().n,0)
      assert.equal(await b.hasRssSeenArticle(1,guid),true)
    }else{
      const row=db.prepare('select guid,isRead,readModifiedAt from rss_articles').get()
      assert.equal(row.guid,mode==='explicit'?'different':guid)
      if(mode!=='explicit')assert.deepEqual([row.isRead,row.readModifiedAt],mode==='cached'?[1,160]:[0,210])
      assert.equal(db.prepare('select count(*) n from rss_pending_reads').get().n,0)
    }
  }
})

test('RSS RDF migration separates same-title papers with conflicting links or DOIs under both unique indexes',async t=>{
  for(const initial of [false,true])for(const evidence of ['link','doi','guid']){
    const {db,DBHelper:b,RssParser}=rssSyncPage(t)
    await b.migrateRssUniqueness()
    const fp=RssParser.generateFingerprint('Clinical guidance update','','')
    const first={...rssSyncResponse('Clinical guidance update').articles[0],feedId:1,isRead:true,author:'',publishDate:'',
      guid:evidence==='guid'?'rdf-one':'',contentFingerprint:fp,link:'https://test/one',doi:evidence==='doi'?'10.7777/one':''}
    const second={...first,guidFromRdf:true,guid:'rdf-two',link:evidence==='link'?'https://test/two':first.link,
      doi:evidence==='doi'?'10.7777/two':'',isRead:false}
    assert.equal(await b.insertArticleIfAbsent(first,'feed'),true)
    db.exec("update rss_articles set readModifiedAt=110;insert into rss_pending_reads values(1,'rdf-two',0,210)")
    if(initial)assert.ok(await b.insertArticle(second)>1)
    else assert.equal(await b.insertArticleIfAbsent(second,'feed'),true)
    assert.equal(await b.insertArticleIfAbsent(second,'feed'),false)
    const rows=db.prepare('select guid,doi,link,isRead,readModifiedAt from rss_articles order by id').all()
    assert.deepEqual(rows.map(r=>Object.values(r)),[[first.guid,first.doi,first.link,1,110],['rdf-two',second.doi,second.link,0,210]])
    assert.equal(db.prepare('select count(*) n from rss_pending_reads').get().n,0)
    await b.migrateRssUniqueness()
    assert.equal(db.prepare('select count(*) n from rss_articles').get().n,2)
  }
})

test('RSS RDF eviction uses paired evidence and also recognizes older fingerprint and link markers',async t=>{
  for(const kind of ['old','new','shared-link','same-doi']){
    const {db,DBHelper:b,RssParser}=rssSyncPage(t)
    await b.migrateRssUniqueness()
    const fp=RssParser.generateFingerprint('Clinical guidance update','','')
    const row={...rssSyncResponse('Clinical guidance update').articles[0],feedId:1,isRead:true,author:'',publishDate:'',
      guid:'',contentFingerprint:fp,link:'https://test/one',doi:'10.7777/one'}
    await b.insertArticleIfAbsent(row,'feed')
    db.exec('update rss_articles set dateAdded=1')
    await b.cleanupAllExpiredArticles()
    if(kind==='old')db.exec("delete from rss_seen_articles where identityKey like char(31)||'rdf%'")
    if(kind==='new')await b.markRssArticleSeen(1,'\u001flink:https://test/two')
    const next={...row,isRead:false,guid:'rdf-two',guidFromRdf:true,
      link:kind==='shared-link'?row.link:'https://test/two',doi:kind==='same-doi'?row.doi:kind==='new'?'':'10.7777/two'}
    assert.equal(await b.insertArticleIfAbsent(next,'feed'),kind!=='same-doi',kind)
    assert.equal(await b.insertArticleIfAbsent(next,'feed'),false)
    assert.equal(await b.insertArticleIfAbsent({...row,guid:'rdf-one',guidFromRdf:true},'feed'),false)
    assert.equal(await b.hasRssSeenArticle(1,'rdf-one'),true)
  }
})

test('RSS local changes after an inferred reset outrank hidden choices from a faster device',async t=>{
  for(const read of [true,false]){
    const a=rssRoundTripReplica(t,200,false,50),b=rssRoundTripReplica(t,100,true,50),c=rssRoundTripReplica(t,210,true,50)
    const faster=Date.now()+120000
    b.db.prepare("update rss_articles set isRead=?,readModifiedAt=?").run(read?0:1,faster)
    await relayRssArchive(a,c)
    await relayRssArchive(c,b)
    assert.equal(b.db.prepare('select readModifiedAt from rss_articles').get().readModifiedAt,0)
    await b.DBHelper.updateArticleReadStatus(1,read)
    const edited=b.db.prepare('select isRead,readModifiedAt from rss_articles').get()
    assert.equal(edited.isRead,read?1:0)
    assert.ok(edited.readModifiedAt>faster)
    await a.DBHelper.repairSurvivingFeedsUnlocked()
    await relayRssArchive(a,b)
    assert.deepEqual(b.db.prepare('select isRead,readModifiedAt from rss_articles').get(),edited)
  }
})

test('RSS mark-all includes deferred pending items without exposing them before correction',async t=>{
  for(const all of [false,true]){
    const a=rssRoundTripReplica(t,200,false,50),b=rssRoundTripReplica(t,210,true,50)
    b.db.exec("insert into rss_pending_reads values(1,'pending',0,140);insert into rss_feeds(id,url,title) values(2,'other','Other');"+
      "insert into rss_pending_reads values(2,'otherKey',0,110)")
    await relayRssArchive(a,b)
    if(all)await b.DBHelper.markAllRssArticlesRead()
    else await b.DBHelper.markAllReadByFeedId(1)
    assert.equal(b.db.prepare('select isRead from rss_pending_reads where feedId=2').get().isRead,all?1:0)
    assert.equal(b.db.prepare('select count(*) n from rss_pending_reads where feedId=1').get().n,0)
    const state={feedUrl:'feed',addedKeys:[],removedKeys:[]}
    await b.DBHelper.exportReadState(1,state,0)
    assert.equal(state.addedKeys.includes('pending'),false)
    await a.DBHelper.repairSurvivingFeedsUnlocked()
    await relayRssArchive(a,b)
    b.db.exec("insert into rss_articles(feedId,guid) values(1,'pending'),(1,'unknown')")
    const rows=b.db.prepare("select guid,isRead from rss_articles where guid in ('pending','unknown') order by guid").all()
    assert.deepEqual(rows.map(r=>Object.values(r)),[['pending',1],['unknown',0]])
  }
})

test('RSS inferred unread status cannot shorten read retention, but expiry and explicit edits still apply',async t=>{
  for(const mode of ['correct','expired','edit','confirm']){
    const a=rssRoundTripReplica(t,200,false,50),b=rssRoundTripReplica(t,210,true,50)
    for(const f of [a,b])f.db.exec('update rss_feeds set unreadRetentionDays=3, readRetentionDays=30')
    b.db.prepare('update rss_articles set isRead=1,readModifiedAt=150,dateAdded=?').run(Date.now()-(mode==='expired'?31:10)*86400000)
    await relayRssArchive(a,b)
    if(mode==='edit')await b.DBHelper.updateArticleReadStatus(1,false)
    if(mode==='confirm')await b.DBHelper.commitArchiveSubscriptions([],[],[],new Map(),[
      {url:'feed',active:true,changedAt:320,resetAt:200}])
    await b.DBHelper.cleanupAllExpiredArticles()
    assert.equal(b.db.prepare('select count(*) n from rss_articles').get().n,mode==='correct'?1:0,mode)
    await a.DBHelper.repairSurvivingFeedsUnlocked()
    await relayRssArchive(a,b)
    if(mode==='correct')assert.equal(b.db.prepare('select isRead from rss_articles').get().isRead,1)
  }
})

function rssRdfPaper(Parser, id) {
  const title='Clinical guidance update'
  return {...rssSyncResponse(title).articles[0],feedId:1,isRead:false,author:'',publishDate:'',
    guid:'http://journal.test/article/'+id,guidFromRdf:true,contentFingerprint:Parser.generateFingerprint(title,'',''),
    link:'https://journal.test/current-issue',doi:'10.7777/paper'+id}
}

test('RSS RDF rotating about with the same DOI preserves one read article before and after eviction',async t=>{
  for(const expired of [false,true])for(const collision of [false,true]){
    const {db,DBHelper:b,RssParser}=rssSyncPage(t)
    await b.migrateRssUniqueness()
    const first=rssRdfPaper(RssParser,1)
    if(collision)assert.equal(await b.insertArticleIfAbsent(rssRdfPaper(RssParser,2),'feed'),true)
    assert.equal(await b.insertArticleIfAbsent(first,'feed'),true)
    const id=collision?2:1
    await b.updateArticleReadStatus(id,true)
    if(expired){
      db.exec('update rss_articles set dateAdded=1')
      await b.cleanupAllExpiredArticles()
    }
    const next={...first,guid:first.guid.replace('http:','https:'),doi:first.doi.toUpperCase()}
    for(const paper of [next,first,next])assert.equal(await b.insertArticleIfAbsent(paper,'feed'),false)
    if(!expired)assert.equal(await b.insertArticle(next),id)
    const rows=db.prepare('select id,isRead from rss_articles order by id').all()
    assert.deepEqual(rows.map(row=>Object.values(row)),expired?[]:collision?[[1,0],[2,1]]:[[1,1]])
    assert.equal(await b.insertArticleIfAbsent(rssRdfPaper(RssParser,3),'feed'),true)
  }
})

test('RSS RDF promoted article retains DOI evidence when evicted before another article shares its issue link',async t=>{
  const {db,DBHelper:b,RssParser}=rssSyncPage(t)
  await b.migrateRssUniqueness()
  const first=rssRdfPaper(RssParser,1),second=rssRdfPaper(RssParser,2)
  assert.equal(await b.insertArticleIfAbsent({...first,guid:'',guidFromRdf:false},'feed'),true)
  await b.updateArticleReadStatus(1,true)
  assert.equal(await b.insertArticleIfAbsent(first,'feed'),false)
  assert.equal(db.prepare('select guid from rss_articles').get().guid,first.guid)
  db.exec('update rss_articles set dateAdded=1')
  await b.cleanupAllExpiredArticles()
  assert.equal(await b.insertArticleIfAbsent(second,'feed'),true)
  for(const paper of [first,second,first])assert.equal(await b.insertArticleIfAbsent(paper,'feed'),false)
  assert.deepEqual(db.prepare('select doi,isRead from rss_articles').all().map(row=>Object.values(row)),[[second.doi,0]])
})

test('RSS rotated RDF keys reconcile pending reads and continue to reach both generations of peers',async t=>{
  const a=rssRoundTripReplica(t,210,true,50),b=rssRoundTripReplica(t,210,true,50),c=rssRoundTripReplica(t,210,true,50)
  const first=rssRdfPaper(a.RssParser,1),next={...first,guid:first.guid.replace('http:','https:')}
  for(const replica of [a,b,c]){
    replica.db.exec('delete from rss_articles')
    await replica.DBHelper.migrateRssUniqueness()
    assert.ok(await replica.DBHelper.insertArticleIfAbsent(replica===a?next:first,'feed'))
  }
  await a.DBHelper.updateArticleReadStatus(2,true)
  await relayRssArchive(a,b)
  assert.equal(b.db.prepare('select articleKey from rss_pending_reads').get().articleKey,next.guid)
  assert.equal(await b.DBHelper.insertArticleIfAbsent(next,'feed'),false)
  const status=replica=>replica.db.prepare('select isRead from rss_articles').all().map(row=>row.isRead)
  assert.deepEqual(status(b),[1])
  assert.equal(b.db.prepare('select count(*) n from rss_pending_reads').get().n,0)
  await relayRssArchive(b,c)
  assert.deepEqual(status(c),[1])
  await c.DBHelper.updateArticleReadStatus(2,false)
  await relayRssArchive(c,b)
  assert.deepEqual(status(b),[0])
  await relayRssArchive(b,a)
  assert.deepEqual(status(a),[0])
  assert.equal(await b.DBHelper.queryArticleIdByKey(1,first.guid),2)
  b.db.exec("update rss_feeds set url='different' where id=1")
  assert.equal(b.db.prepare('select count(*) n from rss_guid_aliases').get().n,0)
})

test('RSS RDF retains a late DOI and distinguishes issue neighbours across corrections and pruning',async t=>{
  for(const expired of [false,true])for(const field of ['title','publishDate']){
    const {db,DBHelper:b,RssParser}=rssSyncPage(t)
    await b.migrateRssUniqueness()
    const first=rssRdfPaper(RssParser,1),second=rssRdfPaper(RssParser,2)
    assert.ok(await b.insertArticleIfAbsent({...first,guid:'',doi:'',guidFromRdf:false},'feed'))
    await b.updateArticleReadStatus(1,true)
    assert.equal(await b.insertArticleIfAbsent(first,'feed'),false)
    assert.equal(db.prepare('select doi from rss_articles').get().doi,first.doi)
    if(expired){
      db.exec('update rss_articles set dateAdded=1')
      await b.cleanupAllExpiredArticles()
      db.exec('update rss_seen_articles set lastSeenAt=1,retainedAt=1')
      assert.equal(await b.insertArticleIfAbsent(first,'feed'),false)
      await b.cleanupAllExpiredArticles()
    }
    assert.equal(await b.insertArticleIfAbsent(second,'feed'),true)
    const next={...first,guid:first.guid.replace('http:','https:'),[field]:first[field]+(field==='title'?'.':'2026-01-01')}
    next.contentFingerprint=RssParser.generateFingerprint(next.title,next.author,next.publishDate)
    assert.equal(await b.insertArticleIfAbsent(next,'feed'),false)
    assert.deepEqual(db.prepare('select doi,isRead from rss_articles order by id').all().map(x=>Object.values(x)),
      expired?[[second.doi,0]]:[[first.doi,1],[second.doi,0]])
  }
})

test('RSS expired GUIDs share one read clock across late rotation and opposing peer edits',async t=>{
  for(const rotatedBefore of [true,false]){
    const a=rssRoundTripReplica(t,210,true,50),old=rssRoundTripReplica(t,210,true,50),newer=rssRoundTripReplica(t,210,true,50)
    const first=rssRdfPaper(a.RssParser,1),next={...first,guid:first.guid.replace('http:','https:')}
    for(const x of [a,old,newer]){
      x.db.exec('delete from rss_articles')
      await x.DBHelper.migrateRssUniqueness()
      assert.ok(await x.DBHelper.insertArticleIfAbsent(x===newer?next:first,'feed'))
    }
    if(rotatedBefore)assert.equal(await a.DBHelper.insertArticleIfAbsent(next,'feed'),false)
    await a.DBHelper.updateArticleReadStatus(2,true)
    a.db.exec('update rss_articles set dateAdded=1')
    await a.DBHelper.cleanupAllExpiredArticles()
    if(!rotatedBefore)assert.equal(await a.DBHelper.insertArticleIfAbsent(next,'feed'),false)
    await relayRssArchive(a,newer)
    assert.equal(newer.db.prepare('select isRead from rss_articles').get().isRead,1)
    await newer.DBHelper.updateArticleReadStatus(2,false)
    const state=newer.db.prepare('select isRead,readModifiedAt from rss_articles').get()
    await relayRssArchive(newer,a)
    assert.deepEqual(a.db.prepare('select isRead,readModifiedAt from rss_pending_reads').all(),[state,state])
    await relayRssArchive(a,old)
    assert.deepEqual(old.db.prepare('select isRead,readModifiedAt from rss_articles').get(),state)
    assert.equal(a.db.prepare('select count(*) n from rss_articles').get().n,0)
    a.db.exec("update rss_feeds set url='other' where id=1")
    assert.equal(a.db.prepare('select count(*) n from rss_rdf_keys').get().n,0)
  }
})

test('RSS discarded GUID conflicts never seed another DOI as seen',async t=>{
  for(const legacy of [false,true]){
    const {db,DBHelper:b,RssParser}=rssSyncPage(t)
    await b.migrateRssUniqueness()
    const first=rssRdfPaper(RssParser,1),second={...rssRdfPaper(RssParser,2),title:'Different paper'}
    second.contentFingerprint=RssParser.generateFingerprint(second.title,'','')
    assert.ok(await b.insertArticleIfAbsent(first,'feed'))
    db.exec('update rss_articles set dateAdded=1')
    await b.cleanupAllExpiredArticles()
    if(legacy)db.exec('delete from rss_rdf_keys')
    assert.equal(await b.insertArticleIfAbsent({...second,guid:first.guid},'feed'),false)
    assert.ok(await b.insertArticleIfAbsent(second,'feed'))
    assert.equal(db.prepare('select doi from rss_articles').get().doi,second.doi)
  }
})

test('RSS temporary reuse of a DOI-less GUID never exports another paper as read',async t=>{
  for(const expired of [true,false]){
    const a=rssRoundTripReplica(t,210,true,50),peer=rssRoundTripReplica(t,210,true,50)
    const first={...rssRdfPaper(a.RssParser,1),doi:''}
    const other={...rssRdfPaper(a.RssParser,2),title:'Different paper',link:'https://journal.test/other'}
    other.contentFingerprint=a.RssParser.generateFingerprint(other.title,'','')
    for(const x of [a,peer]){
      x.db.exec('delete from rss_articles')
      await x.DBHelper.migrateRssUniqueness()
      assert.ok(await x.DBHelper.insertArticleIfAbsent(x===a?first:other,'feed'))
    }
    await a.DBHelper.updateArticleReadStatus(2,true)
    if(expired){
      a.db.exec('update rss_articles set dateAdded=1')
      await a.DBHelper.cleanupAllExpiredArticles()
    }
    assert.equal(await a.DBHelper.insertArticleIfAbsent({...other,guid:first.guid},'feed'),false)
    assert.ok(await a.DBHelper.insertArticleIfAbsent(other,'feed'))
    await relayRssArchive(a,peer)
    assert.deepEqual(Object.values(peer.db.prepare('select isRead,readModifiedAt from rss_articles').get()),[0,0])
  }
})

test('RSS old GUID remains attached to its own DOI during a temporary conflict with a cached paper',async t=>{
  for(const expired of [true,false,'pruned marker']){
    const a=rssRoundTripReplica(t,210,true,50),peer=rssRoundTripReplica(t,210,true,50)
    const first=rssRdfPaper(a.RssParser,1),next={...first,guid:first.guid.replace('http:','https:')}
    const other={...rssRdfPaper(a.RssParser,2),title:'Other paper',link:'https://journal.test/other'}
    other.contentFingerprint=a.RssParser.generateFingerprint(other.title,'','')
    for(const x of [a,peer]){
      x.db.exec('delete from rss_articles')
      await x.DBHelper.migrateRssUniqueness()
      assert.ok(await x.DBHelper.insertArticleIfAbsent(first,'feed'))
    }
    assert.equal(await a.DBHelper.insertArticleIfAbsent(next,'feed'),false)
    if(expired===true){
      a.db.exec('update rss_articles set dateAdded=1')
      await a.DBHelper.cleanupAllExpiredArticles()
    }
    if(expired==='pruned marker'){
      a.db.prepare('update rss_seen_articles set lastSeenAt=1,retainedAt=1 where identityKey=?').run(first.guid)
      await a.DBHelper.cleanupAllExpiredArticles()
      assert.equal(await a.DBHelper.insertArticleIfAbsent({...other,guid:first.guid},'feed'),false)
    }
    assert.ok(await a.DBHelper.insertArticleIfAbsent(other,'feed'))
    for(const item of [{...other,guid:first.guid},other])
      assert.equal(await a.DBHelper.insertArticleIfAbsent(item,'feed'),false)
    await peer.DBHelper.updateArticleReadStatus(2,true)
    await relayRssArchive(peer,a)
    const state=a.db.prepare('select isRead from rss_articles order by id').all().map(row=>row.isRead)
    assert.deepEqual(state,expired===true?[0]:[1,0])
    if(expired===true)assert.equal(a.db.prepare('select isRead from rss_pending_reads where articleKey=?').get(next.guid).isRead,1)
  }
})

test('RSS replay of a cached title does not erase the correction needed for a URL change',async t=>{
  for(const initial of [false,true]){
    const {db,DBHelper:b,RssParser}=rssSyncPage(t)
    await b.migrateRssUniqueness()
    const first=rssRdfPaper(RssParser,1),revised={...first,title:'Revised'}
    revised.contentFingerprint=RssParser.generateFingerprint(revised.title,'','')
    assert.ok(await b.insertArticleIfAbsent(first,'feed'))
    await b.updateArticleReadStatus(1,true)
    for(const item of [revised,first,{...revised,link:revised.link+'/new',guid:revised.guid+'/new'}]){
      if(initial)assert.equal(await b.insertArticle(item),1)
      else assert.equal(await b.insertArticleIfAbsent(item,'feed'),false)
    }
    assert.deepEqual(db.prepare('select isRead from rss_articles').all().map(row=>row.isRead),[1])
  }
})

test('RSS keeps the read clock across eviction at every stage of a title replay followed by a URL change',async t=>{
  for(const stage of [0,1,2,3]){
    const {db,DBHelper:b,RssParser}=rssSyncPage(t)
    await b.migrateRssUniqueness()
    const first=rssRdfPaper(RssParser,1),revised={...first,title:'Revised'}
    revised.contentFingerprint=RssParser.generateFingerprint(revised.title,'','')
    assert.ok(await b.insertArticleIfAbsent(first,'feed'))
    await b.updateArticleReadStatus(1,true)
    const moved={...revised,link:revised.link+'/new',guid:revised.guid+'/new'}
    const events=[revised,first,moved]
    for(let i=0;i<=events.length;i++){
      if(i===stage){
        db.exec('update rss_articles set dateAdded=1')
        await b.cleanupAllExpiredArticles()
      }
      if(i<events.length)assert.equal(await b.insertArticleIfAbsent(events[i],'feed'),false)
    }
    assert.equal(db.prepare('select isRead from rss_pending_reads where articleKey=?').get(moved.guid).isRead,1)
  }
})

test('RSS first DOI after a protocol switch identifies a paper even with a colliding fingerprint',async t=>{
  for(const expired of [true,false]){
    const {db,DBHelper:b,RssParser}=rssSyncPage(t)
    await b.migrateRssUniqueness()
    const first=rssRdfPaper(RssParser,1),other=rssRdfPaper(RssParser,2)
    assert.ok(await b.insertArticleIfAbsent(first,'feed'))
    assert.ok(await b.insertArticleIfAbsent({...other,doi:''},'feed'))
    await b.updateArticleReadStatus(2,true)
    if(expired){
      db.exec('update rss_articles set dateAdded=1')
      await b.cleanupAllExpiredArticles()
    }
    const next={...other,guid:other.guid.replace('http:','https:')}
    assert.equal(await b.insertArticleIfAbsent(next,'feed'),false)
    assert.deepEqual(db.prepare('select doi,isRead from rss_articles order by id').all().map(row=>Object.values(row)),
      expired?[]:[[first.doi,0],[other.doi,1]])
    if(expired)assert.equal(db.prepare('select isRead from rss_pending_reads where articleKey=?').get(next.guid).isRead,1)
  }
})

test('RSS first DOI fills a citation across protocol upgrades without matching conflicting neighbours',async t=>{
  for(const expired of [false,true])for(const mode of ['both','guid','link','author conflict','date conflict','path']){
    const {db,DBHelper:b,RssParser}=rssSyncPage(t)
    await b.migrateRssUniqueness()
    const a=rssRdfPaper(RssParser,2)
    const first={...a,link:a.guid,doi:'',author:mode==='author conflict'?'Jones':'',publishDate:mode==='date conflict'?'2020':''}
    first.contentFingerprint=RssParser.generateFingerprint(first.title,first.author,first.publishDate)
    assert.ok(await b.insertArticleIfAbsent(rssRdfPaper(RssParser,1),'feed'))
    assert.ok(await b.insertArticleIfAbsent(first,'feed'))
    await b.updateArticleReadStatus(2,true)
    if(expired){db.exec('update rss_articles set dateAdded=1');await b.cleanupAllExpiredArticles()}
    const https=a.guid.replace('http:','https:')
    const revised={...a,guid:mode==='link'?a.guid:https,link:mode==='guid'?a.guid:https+(mode==='path'?'/other':''),
      author:'Smith',publishDate:'2026',contentFingerprint:RssParser.generateFingerprint(a.title,'Smith','2026')}
    const distinct=mode.includes('conflict')||mode==='path'
    assert.equal(await b.insertArticleIfAbsent(revised,'feed'),distinct,mode)
    const next={...revised,guid:revised.guid+'/new',link:revised.link+'/new'}
    assert.equal(await b.insertArticleIfAbsent(next,'feed'),false)
    const read=db.prepare('select isRead from rss_articles where guid=?').get(next.guid)?.isRead??
      db.prepare('select isRead from rss_pending_reads where articleKey=?').get(next.guid)?.isRead
    assert.equal(read,distinct?0:1,mode)
    if(!expired)assert.equal(db.prepare('select isRead from rss_articles where id=1').get().isRead,0)
  }
})

test('RSS upgrade separates older alias collisions without dropping either cached row or transferring read state',async t=>{
  for(const version of [4,5]){
    const a=rssRoundTripReplica(t,210,true,50),peer=rssRoundTripReplica(t,210,true,50)
    const first=rssRdfPaper(a.RssParser,1),next={...first,guid:first.guid.replace('http:','https:')}
    for(const x of [a,peer]){
      x.db.exec('delete from rss_articles')
      await x.DBHelper.migrateRssUniqueness()
      assert.ok(await x.DBHelper.insertArticleIfAbsent(first,'feed'))
    }
    assert.equal(await a.DBHelper.insertArticleIfAbsent(next,'feed'),false)
    // Older builds accepted a different article under an expired alias.
    const fp=a.RssParser.generateFingerprint('Other','','')
    a.db.prepare("insert into rss_articles(feedId,title,guid,link,contentFingerprint,dateAdded) values(1,'Other',?,?,?,?)")
      .run(first.guid,'https://journal.test/other',fp,Date.now())
    if(version===4)await a.DBHelper.migrateRssUniqueness()
    else {
      await a.DBHelper.writeMetadataVersion('databaseMaintenanceVersion',5)
      await a.DBHelper.runVersionedMaintenance()
      assert.equal(await a.DBHelper.readMetadataVersion('databaseMaintenanceVersion'),21)
      await a.DBHelper.runVersionedMaintenance()
    }
    await peer.DBHelper.updateArticleReadStatus(2,true)
    await relayRssArchive(peer,a)
    assert.deepEqual(a.db.prepare('select guid,isRead from rss_articles order by id').all().map(row=>Object.values(row)),
      [[next.guid,1],['',0]])
    assert.equal(await a.DBHelper.queryArticleIdByKey(1,fp),3)
    await a.DBHelper.updateArticleReadStatus(3,true)
    await a.DBHelper.updateArticleReadStatus(3,false)
    await relayRssArchive(a,peer)
    assert.equal(peer.db.prepare('select isRead from rss_articles where id=2').get().isRead,1)
  }
})

test('RSS migration keeps a reused alias private even when a peer owns the fallback fingerprint',async t=>{
  for(const [version,evicted,detached] of [[5,false,false],[5,true,false],[6,false,true],[6,true,false],
    [6,true,true],[7,true,true]]){
    const a=rssRoundTripReplica(t,210,true,50),peer=rssRoundTripReplica(t,210,true,50)
    const first=rssRdfPaper(a.RssParser,1),next={...first,guid:first.guid.replace('http:','https:')}
    const fp=a.RssParser.generateFingerprint('Other','','')
    for(const x of [a,peer]){
      x.db.exec('delete from rss_articles')
      await x.DBHelper.migrateRssUniqueness()
      assert.ok(await x.DBHelper.insertArticleIfAbsent(first,'feed'))
    }
    await a.DBHelper.insertArticleIfAbsent(next,'feed')
    const foreign={...rssRdfPaper(a.RssParser,2),title:'Other',contentFingerprint:fp,link:'https://journal.test/other2'}
    assert.ok(await peer.DBHelper.insertArticleIfAbsent(foreign,'feed'))
    a.db.prepare("insert into rss_articles(feedId,title,guid,link,contentFingerprint,dateAdded) values(1,'Other',?,?,?,?)")
      .run(first.guid,'https://journal.test/other',fp,Date.now())
    a.db.prepare('update rss_seen_articles set lastSeenAt=? where identityKey=?').run(Date.now(),first.guid)
    if(detached)a.db.exec("update rss_articles set guid='' where id=3")
    await a.DBHelper.updateArticleReadStatus(3,true)
    if(evicted){
      a.db.exec('update rss_articles set dateAdded=1 where id=3')
      await a.DBHelper.cleanupAllExpiredArticles()
      assert.equal(a.db.prepare('select isRead from rss_pending_reads where articleKey=?').get(detached?fp:first.guid).isRead,1)
    }
    const normal={...foreign,guid:'',guidFromRdf:false,title:'Normal',doi:'',link:'https://journal.test/normal',
      contentFingerprint:a.RssParser.generateFingerprint('Normal','','')}
    assert.ok(await a.DBHelper.insertArticleIfAbsent(normal,'feed'))
    await a.DBHelper.writeMetadataVersion('databaseMaintenanceVersion',version)
    await a.DBHelper.runVersionedMaintenance()
    await a.DBHelper.runVersionedMaintenance()
    assert.equal(a.db.prepare("select contentFingerprint from rss_articles where title='Normal'").get().contentFingerprint,
      normal.contentFingerprint)
    if(!evicted){
      assert.equal(a.db.prepare('select isRead from rss_articles where id=3').get().isRead,1)
      assert.equal(await a.DBHelper.queryArticleIdByKey(1,fp,false),0)
    }else if(detached){
      assert.equal(a.db.prepare('select isRead from rss_pending_reads where articleKey=?').get(fp),undefined)
      assert.equal(a.db.prepare('select isRead from rss_pending_reads').get().isRead,1)
    }
    await relayRssArchive(a,peer)
    assert.deepEqual(peer.db.prepare('select isRead from rss_articles order by id').all().map(row=>row.isRead),[0,0])
    a.db.exec('update rss_articles set dateAdded=1')
    await a.DBHelper.cleanupAllExpiredArticles()
    await relayRssArchive(a,peer)
    assert.deepEqual(peer.db.prepare('select isRead from rss_articles order by id').all().map(row=>row.isRead),[0,0])
    await peer.DBHelper.updateArticleReadStatus(2,true)
    await relayRssArchive(peer,a)
    assert.equal(a.db.prepare('select isRead from rss_pending_reads where articleKey=?').get(next.guid).isRead,1)
  }
})

test('RSS detached fingerprint reads follow only the same GUID-less link across upgrade and relay',async t=>{
  for(const version of [6,7,8,9])for(const late of [false,true]){
    const a=rssRoundTripReplica(t,210,true,50),peer=rssRoundTripReplica(t,210,true,50),
      foreign=rssRoundTripReplica(t,210,true,50)
    const first=rssRdfPaper(a.RssParser,1),next={...first,guid:first.guid.replace('http:','https:')}
    const normal={...first,guid:'',guidFromRdf:false,title:'Other',doi:'',link:'https://journal.test/other',
      contentFingerprint:a.RssParser.generateFingerprint('Other','','')}
    const old=Date.now()-4*86400000
    await a.DBHelper.insertArticleIfAbsent(first,'feed')
    await a.DBHelper.insertArticleIfAbsent(normal,'feed')
    a.db.prepare('update rss_articles set dateAdded=? where id=3').run(old)
    a.db.prepare('update rss_seen_articles set lastSeenAt=? where identityKey in (?,?)')
      .run(old,normal.contentFingerprint,'\x1flink:'+normal.link)
    await a.DBHelper.insertArticleIfAbsent(next,'feed')
    await a.DBHelper.updateArticleReadStatus(3,true)
    await a.DBHelper.cleanupAllExpiredArticles()
    // v6's detached article and a normal GUID-less row can leave the
    // same metadata. A later alias refresh must not change the result.
    if(late){
      for(const paper of [first,next])await a.DBHelper.insertArticleIfAbsent(paper,'feed')
      a.db.prepare('update rss_seen_articles set lastSeenAt=? where identityKey=?').run(Date.now()+1,first.guid)
      // Replaying the article reinitializes both single-key observations,
      // but the link and fingerprint pair from eviction still exists.
      assert.equal(await a.DBHelper.insertArticleIfAbsent(normal,'feed'),false)
      assert.equal(a.db.prepare('select retainedAt from rss_seen_articles where identityKey=?').get(normal.contentFingerprint).retainedAt,0)
    }
    if(version===8)a.db.prepare('update rss_pending_reads set articleKey=?')
      .run('\x1frdfprivate:evicted:'+normal.contentFingerprint)
    await a.DBHelper.writeMetadataVersion('databaseMaintenanceVersion',version)
    await a.DBHelper.runVersionedMaintenance()
    await a.DBHelper.runVersionedMaintenance()
    if(!late)await peer.DBHelper.insertArticleIfAbsent(normal,'feed')
    await foreign.DBHelper.insertArticleIfAbsent({...normal,guid:late?'https://journal.test/foreign':'',
      link:late?normal.link:'https://journal.test/foreign',doi:'10.7777/foreign'},'feed')
    await relayRssArchive(a,peer)
    if(late)await peer.DBHelper.insertArticleIfAbsent(normal,'feed')
    assert.equal(peer.db.prepare('select isRead from rss_articles where id=2').get().isRead,1)
    await relayRssArchive(a,foreign)
    await relayRssArchive(peer,foreign)
    assert.equal(foreign.db.prepare('select isRead from rss_articles where id=2').get().isRead,0)
    await peer.DBHelper.updateArticleReadStatus(2,false)
    await relayRssArchive(peer,a)
    assert.deepEqual(a.db.prepare('select isRead from rss_pending_reads').all().map(row=>row.isRead),[0])
  }
})

test('RSS paired reads stay paired across provisional removal, eviction, correction and forwarding',async t=>{
  for(const signed of [false,true])for(const upgrade of ['none','before eviction','after eviction']){
    const b=rssRoundTripReplica(t,210,true,50),stale=rssRoundTripReplica(t,200,false,50),
      foreign=rssRoundTripReplica(t,210,true,50),same=rssRoundTripReplica(t,210,true,50)
    const paper={...rssRdfPaper(b.RssParser,1),guid:'',guidFromRdf:false,doi:'',
      link:'https://journal.test/article'+(signed?'?token=TEST_ONLY':'')}
    for(const x of [b,same])await x.DBHelper.insertArticleIfAbsent(paper,'feed')
    await foreign.DBHelper.insertArticleIfAbsent(rssRdfPaper(b.RssParser,2),'feed')
    const key='\x1frssread:'+paper.contentFingerprint+':'+paper.link
    await b.DBHelper.commitArchiveSubscriptions([],[],[
      {feedUrl:'feed',addedKeys:[key],addedAt:[150],removedKeys:[]}],new Map(),await b.DBHelper.queryRetiredFeeds())
    await relayRssArchive(stale,b)
    assert.equal(b.db.prepare('select articleKey from rss_deferred_reads').get().articleKey,key)
    if(upgrade!=='none'){
      b.db.prepare('update rss_deferred_reads set articleKey=?').run(paper.contentFingerprint)
      await b.DBHelper.writeMetadataVersion('databaseMaintenanceVersion',9)
      if(upgrade==='before eviction')await b.DBHelper.runVersionedMaintenance()
    }
    b.db.exec('update rss_articles set dateAdded=1 where id=2')
    await b.DBHelper.cleanupAllExpiredArticles()
    if(upgrade==='after eviction')await b.DBHelper.runVersionedMaintenance()
    await stale.DBHelper.repairSurvivingFeedsUnlocked()
    await relayRssArchive(stale,b)
    assert.equal(b.db.prepare('select articleKey from rss_pending_reads').get().articleKey,key)
    await relayRssArchive(b,foreign)
    await relayRssArchive(b,same)
    assert.equal(foreign.db.prepare('select isRead from rss_articles where id=2').get().isRead,0)
    assert.equal(same.db.prepare('select isRead from rss_articles where id=2').get().isRead,1)
  }
})

test('RSS paired rollback follows a new GUID through promotion and v10 upgrade',async t=>{
  for(const mode of ['current','without DOI','evicted','v10 deferred','v10 pending','v10 edited']){
    const x=rssRoundTripReplica(t,210,true,50),stale=rssRoundTripReplica(t,200,false,50)
    const {db,DBHelper:b,RssParser}=x
    const paper={...rssRdfPaper(RssParser,1),guid:'',guidFromRdf:false,doi:'',link:'https://journal.test/view?id=1'}
    const local='\x1frssread:'+paper.contentFingerprint+':'+paper.link
    const promoted={...paper,guid:'https://journal.test/doi/1',guidFromRdf:true,doi:mode==='without DOI'?'':'10.7777/one'}
    await b.commitArchiveSubscriptions([],[],[{feedUrl:'feed',addedKeys:[b.rssArchiveKey(local)],addedAt:[150],
      removedKeys:[]}],new Map(),await b.queryRetiredFeeds())
    await b.insertArticleIfAbsent(paper,'feed')
    assert.equal(db.prepare('select isRead from rss_articles where id=2').get().isRead,1)
    await relayRssArchive(stale,x)
    assert.equal(db.prepare('select articleKey from rss_deferred_reads').get().articleKey,local)
    if(mode.startsWith('v10')){
      // v10 promoted the live row but left the pre-promotion key deferred.
      db.prepare('update rss_articles set guid=?,doi=? where id=2').run(promoted.guid,promoted.doi)
      if(mode==='v10 edited')db.exec('update rss_articles set readModifiedAt=170 where id=2')
    }else assert.equal(await b.insertArticleIfAbsent(promoted,'feed'),false)
    if(mode==='evicted'){
      db.exec('update rss_articles set dateAdded=1 where id=2')
      await b.cleanupAllExpiredArticles()
    }
    await stale.DBHelper.repairSurvivingFeedsUnlocked()
    if(mode==='v10 pending')await relayRssArchive(stale,x)
    if(mode.startsWith('v10')){
      await b.writeMetadataVersion('databaseMaintenanceVersion',10)
      await b.runVersionedMaintenance()
      await b.runVersionedMaintenance()
    }
    await relayRssArchive(stale,x)
    const row=mode==='evicted'?db.prepare('select isRead,readModifiedAt from rss_pending_reads where articleKey=?').get(promoted.guid):
      db.prepare('select isRead,readModifiedAt from rss_articles where guid=?').get(promoted.guid)
    assert.deepEqual(Object.values(row),mode==='v10 edited'?[0,170]:[1,150],mode)
    assert.equal(db.prepare('select count(*) n from rss_pending_reads where articleKey<>?').get(promoted.guid).n,0)
    assert.equal(db.prepare('select count(*) n from rss_deferred_reads').get().n,0)
  }
})

test('RSS a paired choice deferred before download follows the promoted owner across v11 recovery',async t=>{
  for(const mode of ['plain','digest','v11 deferred','v11 pending','different link','eviction',
    'v11 evicted deferred','v11 evicted pending','v12 evicted pending',
    'v11 no DOI evicted deferred','v11 no DOI evicted pending','v13 no DOI evicted pending',
    'v11 no DOI evicted late deferred','v11 no DOI evicted late pending','v14 no DOI evicted late pending',
    'v15 no DOI evicted late pending','no DOI evicted late pending']){
    const x=rssRoundTripReplica(t,210,true,50),stale=rssRoundTripReplica(t,200,false,50)
    const {db,DBHelper:b,RssParser}=x
    const link='https://journal.test/article'+(mode==='plain'?'':'?id=1')
    const paper={...rssRdfPaper(RssParser,1),guid:'',guidFromRdf:false,doi:'',link}
    const local='\x1frssread:'+paper.contentFingerprint+':'+link
    await b.commitArchiveSubscriptions([],[],[{feedUrl:'feed',addedKeys:[b.rssArchiveKey(local)],addedAt:[150],
      removedKeys:[]}],new Map(),await b.queryRetiredFeeds())
    await relayRssArchive(stale,x)
    if(mode==='different link')paper.link=link+'2'
    assert.ok(await b.insertArticleIfAbsent(paper,'feed'))
    const promoted={...paper,guid:'https://journal.test/doi/1',guidFromRdf:true,doi:mode.includes('no DOI')?'':'10.7777/one'}
    if(mode.startsWith('v1')){
      // v11 left a deferred pair and only standalone fingerprint/URL markers.
      db.prepare('update rss_articles set guid=?,doi=? where id=2').run(promoted.guid,promoted.doi)
    }else assert.equal(await b.insertArticleIfAbsent(promoted,'feed'),false)
    const evicted=mode==='eviction'||mode.includes('evicted')
    if(evicted){
      db.exec('update rss_articles set dateAdded=1 where id=2')
      await b.cleanupAllExpiredArticles()
      if(mode.includes('late')){
        promoted.doi='10.7777/one'
        assert.equal(await b.insertArticleIfAbsent(promoted,'feed'),false)
        const key=db.prepare('select doi,fingerprint from rss_rdf_keys where articleKey=?').get(promoted.guid)
        assert.equal(key.doi,promoted.doi)
        assert.equal(key.fingerprint,paper.contentFingerprint)
        // v11–15 retained the complete citation even after supplying a DOI.
        if(mode.startsWith('v'))db.prepare('update rss_rdf_keys set fingerprint=? where articleKey=?')
          .run(b.rdfRevision(paper),promoted.guid)
      }
    }
    await stale.DBHelper.repairSurvivingFeedsUnlocked()
    if(mode.endsWith('pending'))await relayRssArchive(stale,x)
    if(mode.startsWith('v1')){
      await b.writeMetadataVersion('databaseMaintenanceVersion',Number(mode.slice(1,3)))
      await b.runVersionedMaintenance()
    }
    await relayRssArchive(stale,x)
    const row=evicted?db.prepare('select isRead,readModifiedAt from rss_pending_reads where articleKey=?').get(promoted.guid):
      db.prepare('select isRead,readModifiedAt from rss_articles where guid=?').get(promoted.guid)
    assert.deepEqual(Object.values(row),mode==='different link'?[0,0]:[1,150],mode)
    if(evicted){
      const peer=rssRoundTripReplica(t,210,true,50)
      await peer.DBHelper.insertArticleIfAbsent(promoted,'feed')
      await relayRssArchive(x,peer)
      assert.equal(peer.db.prepare('select isRead from rss_articles where guid=?').get(promoted.guid).isRead,1)
      if(mode.includes('late')){
        const earliest=rssRoundTripReplica(t,210,true,50)
        await earliest.DBHelper.insertArticleIfAbsent(paper,'feed')
        await relayRssArchive(x,earliest)
        assert.equal(earliest.db.prepare('select isRead from rss_articles where id=2').get().isRead,1,mode)
        const earlier=rssRoundTripReplica(t,210,true,50)
        await earlier.DBHelper.insertArticleIfAbsent({...paper,doi:promoted.doi},'feed')
        await relayRssArchive(x,earlier)
        assert.equal(earlier.db.prepare('select isRead from rss_articles where id=2').get().isRead,1,mode)
        await earlier.DBHelper.updateArticleReadStatus(2,false)
        await relayRssArchive(earlier,x)
        assert.equal(db.prepare('select isRead from rss_pending_reads where articleKey=?').get(promoted.guid).isRead,0)
      }
    }
    assert.equal(db.prepare('select count(*) n from rss_pending_reads where articleKey<>?').get(promoted.guid).n,
      mode==='different link'?1:0)
    assert.equal(db.prepare('select count(*) n from rss_deferred_reads').get().n,0)
  }
})

test('RSS paired choices absorb a matching evicted bare read before relay and on v10 upgrade',async t=>{
  for(const mode of ['plain','digest','legacy','v10 digest','tie','older','wrong link']){
    const x=rssRoundTripReplica(t,210,true,50),other=rssRoundTripReplica(t,210,true,50)
    const {db,DBHelper:b,RssParser}=x
    const link='https://journal.test/view'+(mode==='plain'?'':'?id=1')
    const paper={...rssRdfPaper(RssParser,1),guid:'',guidFromRdf:false,doi:'',link}
    await b.insertArticleIfAbsent(paper,'feed')
    db.exec('update rss_articles set dateAdded=1,isRead=1,readModifiedAt=150 where id=2')
    await b.cleanupAllExpiredArticles()
    assert.equal(db.prepare('select articleKey from rss_pending_reads').get().articleKey,paper.contentFingerprint)
    const local='\x1frssread:'+paper.contentFingerprint+':'+(mode==='wrong link'?link+'2':link)
    const wire=b.rssArchiveKey(local),stamp=mode==='tie'?150:mode==='older'?140:200
    if(mode==='legacy'||mode==='v10 digest'){
      db.prepare('insert into rss_pending_reads values(1,?,0,?)').run(mode==='legacy'?local:wire,stamp)
      await b.writeMetadataVersion('databaseMaintenanceVersion',mode==='legacy'?9:10)
      await b.runVersionedMaintenance()
    }else await b.commitArchiveSubscriptions([],[],[{feedUrl:'feed',addedKeys:[],removedKeys:[wire],removedAt:[stamp]}],
      new Map(),await b.queryRetiredFeeds())
    const rows=db.prepare('select articleKey,isRead,readModifiedAt from rss_pending_reads').all()
    if(mode==='wrong link'){
      assert.equal(rows.length,2)
      assert.equal(rows.find(r=>r.articleKey===paper.contentFingerprint).isRead,1)
      continue
    }
    assert.deepEqual(rows.map(r=>Object.values(r)),[[local,mode==='older'?1:0,Math.max(stamp,150)]],mode)
    // A replay of the original archive after a corrected link-aware
    // archive must not recreate a second, globally visible bare choice.
    for(const replay of [150,149]){
      await b.commitArchiveSubscriptions([],[],[{feedUrl:'feed',addedKeys:[paper.contentFingerprint],
        addedAt:[replay],removedKeys:[]}],new Map(),await b.queryRetiredFeeds())
      assert.deepEqual(db.prepare('select articleKey,isRead,readModifiedAt from rss_pending_reads').all(),rows,mode)
    }
    await other.DBHelper.insertArticleIfAbsent({...paper,guid:'https://journal.test/different',guidFromRdf:true,
      doi:'10.7777/foreign',link:'https://journal.test/foreign'},'feed')
    await relayRssArchive(x,other)
    assert.deepEqual(Object.values(other.db.prepare('select isRead,readModifiedAt from rss_articles where id=2').get()),[0,0])
  }
})

test('RSS independent same-title bare edits cannot replace the earlier link at a relay',async t=>{
  for(const mode of ['live','expired','legacy']){
    const relay=rssRoundTripReplica(t,210,true,50),source=rssRoundTripReplica(t,210,true,50),
      peer=rssRoundTripReplica(t,210,true,50)
    const {db,DBHelper:b,RssParser}=relay
    const first={...rssRdfPaper(RssParser,1),guid:'',guidFromRdf:false,doi:'',link:'https://journal.test/first'}
    const next={...first,link:'https://journal.test/next?article=2'}
    const local='\x1frssread:'+first.contentFingerprint+':'+first.link
    await b.insertArticleIfAbsent(first,'feed')
    db.exec('update rss_articles set dateAdded=1,isRead=1,readModifiedAt=150 where id=2')
    await b.cleanupAllExpiredArticles()
    const previous={feedUrl:'feed',addedKeys:[],removedKeys:[local],removedAt:[200]}
    await b.commitArchiveSubscriptions([],[],[previous],new Map(),await b.queryRetiredFeeds())
    if(mode==='legacy'){
      await b.commitArchiveSubscriptions([],[],[{feedUrl:'feed',addedKeys:[next.contentFingerprint],addedAt:[250],
        removedKeys:[]}],new Map(),await b.queryRetiredFeeds())
    }else{
      await source.DBHelper.insertArticleIfAbsent(next,'feed')
      await source.DBHelper.updateArticleReadStatus(2,true)
      if(mode==='expired'){
        source.db.exec('update rss_articles set dateAdded=1 where id=2')
        await source.DBHelper.cleanupAllExpiredArticles()
      }
      await relayRssArchive(source,relay)
    }
    await b.commitArchiveSubscriptions([],[],[previous],new Map(),await b.queryRetiredFeeds())
    await b.writeMetadataVersion('databaseMaintenanceVersion',12)
    await b.runVersionedMaintenance()
    assert.deepEqual(Object.values(db.prepare('select isRead,readModifiedAt from rss_pending_reads where articleKey=?')
      .get(local)),[0,200],mode)
    assert.equal(db.prepare('select count(*) n from rss_pending_reads').get().n,2,mode)
    if(mode==='legacy'){
      for(const clock of [300,350,300]){
        await b.commitArchiveSubscriptions([],[],[{...previous,removedAt:[clock]}],new Map(),await b.queryRetiredFeeds())
        assert.deepEqual(Object.values(db.prepare('select isRead,readModifiedAt from rss_pending_reads where articleKey=?')
          .get(next.contentFingerprint)),[1,250])
      }
      await b.writeMetadataVersion('databaseMaintenanceVersion',13)
      await b.runVersionedMaintenance()
      assert.equal(db.prepare('select readModifiedAt from rss_pending_reads where articleKey=?').get(local).readModifiedAt,350)
      // Q's cancellation arrives after P's newer update. Its timestamp
      // is older than P's but newer than Q's, so the two must not merge.
      for(const clock of [275,260,275]){
        await b.commitArchiveSubscriptions([],[],[{...previous,removedKeys:[next.contentFingerprint],removedAt:[clock]}],
          new Map(),await b.queryRetiredFeeds())
        assert.deepEqual(Object.values(db.prepare('select isRead,readModifiedAt from rss_pending_reads where articleKey=?')
          .get(next.contentFingerprint)),[0,275])
      }
      assert.equal(db.prepare('select readModifiedAt from rss_pending_reads where articleKey=?').get(local).readModifiedAt,350)
    }
    await peer.DBHelper.insertArticleIfAbsent(next,'feed')
    await relayRssArchive(relay,peer)
    assert.equal(peer.db.prepare('select isRead from rss_articles where id=2').get().isRead,mode==='legacy'?0:1,mode)
    if(mode==='legacy')assert.equal(peer.db.prepare('select readModifiedAt from rss_articles where id=2').get().readModifiedAt,275)
    if(mode!=='legacy'){
      const earlier=rssRoundTripReplica(t,210,true,50)
      await earlier.DBHelper.insertArticleIfAbsent(first,'feed')
      await relayRssArchive(relay,earlier)
      assert.equal(earlier.db.prepare('select isRead from rss_articles where id=2').get().isRead,0,mode)
    }
  }
})

test('RSS independent bare and paired reads both survive rollback and an upgrade while deferred',async t=>{
  for(const upgrade of [false,true])for(const third of [false,true]){
    const relay=rssRoundTripReplica(t,710,true,50),stale=rssRoundTripReplica(t,650,false,50),
      peer=rssRoundTripReplica(t,710,true,50)
    const {db,DBHelper:b,RssParser}=relay
    const first={...rssRdfPaper(RssParser,1),guid:'',guidFromRdf:false,doi:'',link:'https://journal.test/first'}
    const other={...first,link:'https://journal.test/other'}
    const local='\x1frssread:'+first.contentFingerprint+':'+first.link
    await b.insertArticleIfAbsent(first,'feed')
    db.exec('update rss_articles set dateAdded=1,isRead=1,readModifiedAt=150 where id=2')
    await b.cleanupAllExpiredArticles()
    const send=async(k,read,clock)=>b.commitArchiveSubscriptions([],[],[{feedUrl:'feed',addedKeys:read?[k]:[],
      addedAt:read?[clock]:[],removedKeys:read?[]:[k],removedAt:read?[]:[clock]}],new Map(),await b.queryRetiredFeeds())
    await send(local,false,200)
    await send(other.contentFingerprint,true,250)
    if(third)await send(local,false,300)
    await relayRssArchive(stale,relay)
    assert.equal(db.prepare('select count(*) n from rss_deferred_reads').get().n,2)
    if(upgrade){
      await b.writeMetadataVersion('databaseMaintenanceVersion',15)
      await b.runVersionedMaintenance()
    }
    await stale.DBHelper.repairSurvivingFeedsUnlocked()
    await relayRssArchive(stale,relay)
    await peer.DBHelper.insertArticleIfAbsent(other,'feed')
    await relayRssArchive(relay,peer)
    assert.deepEqual(Object.values(peer.db.prepare('select isRead,readModifiedAt from rss_articles where id=2').get()),[1,250])
    assert.equal(db.prepare('select count(*) n from rss_pending_reads').get().n,2)
    assert.deepEqual(Object.values(db.prepare('select isRead,readModifiedAt from rss_pending_reads where articleKey=?')
      .get(local)),[0,third?300:200])
  }
})

test('RSS matching DOI and fingerprint bridge GUID assignment and link changes without crossing DOI boundaries',async t=>{
  for(const mode of ['cached','late','tracking','expired','retired peer','collision','different title','v13','newer unread']){
    const source=rssRoundTripReplica(t,210,true,50),peer=rssRoundTripReplica(t,210,true,50)
    const first={...rssRdfPaper(source.RssParser,1),guid:'',guidFromRdf:false,link:'https://journal.test/art?id=1'}
    const next={...first,guid:mode==='tracking'?'':'https://journal.test/guid/1',guidFromRdf:mode!=='tracking',
      doi:mode==='collision'?'10.7777/another':first.doi.toUpperCase(),
      link:first.link+(mode==='tracking'?'&utm_campaign=feed':'')}
    if(mode==='different title'){
      next.title='Different paper'
      next.contentFingerprint=peer.RssParser.generateFingerprint(next.title,'','')
    }
    await source.DBHelper.insertArticleIfAbsent(first,'feed')
    source.db.exec('update rss_articles set isRead=1,readModifiedAt=150 where id=2')
    if(mode!=='late')await peer.DBHelper.insertArticleIfAbsent(next,'feed')
    if(mode==='expired'){
      source.db.exec('update rss_articles set dateAdded=1 where id=2')
      await source.DBHelper.cleanupAllExpiredArticles()
    }
    if(mode==='retired peer'){
      peer.db.exec('update rss_articles set dateAdded=1 where id=2')
      await peer.DBHelper.cleanupAllExpiredArticles()
    }
    if(mode==='newer unread')peer.db.exec('update rss_articles set readModifiedAt=151 where id=2')
    if(mode==='v13'){
      const state={feedUrl:'feed',addedKeys:[],removedKeys:[]}
      await source.DBHelper.exportReadState(1,state,0)
      assert.equal(state.addedKeys.length,2)
      assert.match(state.addedKeys[0],/^\x1frssdoi:/)
      assert.match(state.addedKeys[1],/^\x1frssproof:[a-f0-9]{64}:/)
      assert.doesNotMatch(state.addedKeys[0],/id=1/)
      peer.db.prepare('insert into rss_pending_reads values(1,?,1,150)').run(state.addedKeys[0])
      await peer.DBHelper.writeMetadataVersion('databaseMaintenanceVersion',13)
      await peer.DBHelper.runVersionedMaintenance()
    }else await relayRssArchive(source,peer)
    if(mode==='late')await peer.DBHelper.insertArticleIfAbsent(next,'feed')
    const row=mode==='retired peer'?peer.db.prepare('select isRead from rss_pending_reads where articleKey=?').get(next.guid):
      peer.db.prepare('select isRead from rss_articles where id=2').get()
    assert.equal(row?.isRead,['collision','different title','newer unread'].includes(mode)?0:1,mode)
    if(['cached','tracking','late','v13'].includes(mode)){
      await peer.DBHelper.updateArticleReadStatus(2,false)
      await relayRssArchive(peer,source)
      assert.equal(source.db.prepare('select isRead from rss_articles where id=2').get().isRead,0,mode)
    }
  }
})

test('RSS GUID-less late DOI refresh verifies the whole citation before taking a pending read',async t=>{
  for(const mode of ['refresh','insert','newer unread','other link','other author','other DOI','other title','other date']){
    const a=rssRoundTripReplica(t,210,true,50),peer=rssRoundTripReplica(t,210,true,50)
    const paper={...rssRdfPaper(a.RssParser,1),guid:'',guidFromRdf:false,link:'https://journal.test/art?id=1'}
    const cached={...paper,doi:mode==='other DOI'?'10.7777/other':''}
    if(mode==='other link')cached.link+='2'
    if(mode==='other author')cached.author='Smith'
    if(mode==='other date')cached.publishDate='2025'
    if(mode==='other title')cached.title+=' II'
    await a.DBHelper.insertArticleIfAbsent(paper,'feed')
    await peer.DBHelper.insertArticleIfAbsent(cached,'feed')
    a.db.exec('update rss_articles set isRead=1,readModifiedAt=150 where id=2')
    if(mode==='newer unread')peer.db.exec('update rss_articles set readModifiedAt=155 where id=2')
    await relayRssArchive(a,peer)
    if(mode==='insert')assert.equal(await peer.DBHelper.insertArticle(paper),2)
    else assert.equal(await peer.DBHelper.insertArticleIfAbsent(paper,'feed'),false)
    const valid=!mode.startsWith('other')
    const row=peer.db.prepare('select doi,isRead,readModifiedAt from rss_articles where id=2').get()
    assert.deepEqual(Object.values(row),[valid?paper.doi:cached.doi,valid&&mode!=='newer unread'?1:0,
      valid?(mode==='newer unread'?155:150):0],mode)
    assert.equal(peer.db.prepare('select count(*) n from rss_pending_reads').get().n,valid?0:1,mode)
    await relayRssArchive(a,peer)
    assert.deepEqual(peer.db.prepare('select doi,isRead,readModifiedAt from rss_articles where id=2').get(),row)
  }
})

test('RSS only the sender acquires a DOI and its exact previous link still bridges the read',async t=>{
  for(const mode of ['live','relay','late','expired','first expired','with GUID','GUID expired',
    'different link','foreign DOI','newer unread']){
    const a=rssRoundTripReplica(t,210,true,50),peer=rssRoundTripReplica(t,210,true,50)
    const paper={...rssRdfPaper(a.RssParser,1),guid:'',guidFromRdf:false,link:'https://journal.test/art?id=1'}
    const plain={...paper,doi:''}
    if(mode!=='first expired')await a.DBHelper.insertArticleIfAbsent(plain,'feed')
    if(mode!=='late')await peer.DBHelper.insertArticleIfAbsent({...plain,doi:mode==='foreign DOI'?'10.7777/b':'',
      link:mode==='different link'?paper.link+'2':paper.link},'feed')
    await a.DBHelper.insertArticleIfAbsent(mode.includes('GUID')?
      {...paper,guid:'https://journal.test/new-id',guidFromRdf:true}:paper,'feed')
    a.db.exec('update rss_articles set isRead=1,readModifiedAt=150,dateAdded=1 where id=2')
    if(mode.endsWith('expired'))await a.DBHelper.cleanupAllExpiredArticles()
    if(mode==='newer unread')peer.db.exec('update rss_articles set readModifiedAt=200 where id=2')
    if(mode==='relay'){
      const relay=rssRoundTripReplica(t,210,true,50)
      await relayRssArchive(a,relay)
      await relayRssArchive(relay,peer)
    }else await relayRssArchive(a,peer)
    if(mode==='late')await peer.DBHelper.insertArticleIfAbsent(plain,'feed')
    assert.equal(peer.db.prepare('select isRead from rss_articles where id=2').get().isRead,
      ['different link','foreign DOI','newer unread'].includes(mode)?0:1,mode)
    if(mode==='live'){
      await peer.DBHelper.updateArticleReadStatus(2,false)
      await relayRssArchive(peer,a)
      assert.equal(a.db.prepare('select isRead from rss_articles where id=2').get().isRead,0)
    }
  }
})

test('RSS a DOI-less relay retains the read constraint even if its own publisher later disagrees',async t=>{
  for(const mode of ['live','late','evicted','same DOI','different DOI','different DOI and GUID','newer unread','rollback','confirmed']){
    const a=rssRoundTripReplica(t,710,true,50),b=rssRoundTripReplica(t,710,true,50),c=rssRoundTripReplica(t,710,true,50)
    const plain={...rssRdfPaper(a.RssParser,1),guid:'',guidFromRdf:false,doi:'',link:'https://journal.test/art?id=1'}
    const paper={...plain,doi:'10.7777/a'},other={...plain,doi:'10.7777/b'}
    await a.DBHelper.insertArticleIfAbsent(plain,'feed')
    await a.DBHelper.insertArticleIfAbsent(paper,'feed')
    if(mode!=='late')await b.DBHelper.insertArticleIfAbsent(plain,'feed')
    await c.DBHelper.insertArticleIfAbsent(other,'feed')
    a.db.exec('update rss_articles set isRead=1,readModifiedAt=150 where id=2')
    await relayRssArchive(a,b)
    if(mode==='late')await b.DBHelper.insertArticleIfAbsent(plain,'feed')
    assert.deepEqual(Object.values(b.db.prepare('select doi,isRead,readDoiKey from rss_articles where id=2').get()),
      ['',1,'\x1frssdoi:'+paper.contentFingerprint+':'+paper.doi],mode)
    if(mode==='confirmed'){
      const replacement=rssRoundTripReplica(t,910,true,800)
      await replacement.DBHelper.insertArticleIfAbsent(other,'feed')
      replacement.db.exec('update rss_articles set isRead=1,readModifiedAt=850 where id=2')
      await relayRssArchive(replacement,b)
      assert.deepEqual(Object.values(b.db.prepare('select isRead,readModifiedAt,readDoiKey from rss_articles where id=2').get()),
        [1,850,'\x1frssdoi:'+other.contentFingerprint+':'+other.doi])
      continue
    }
    if(mode==='evicted'){
      b.db.exec('update rss_articles set dateAdded=1 where id=2')
      await b.DBHelper.cleanupAllExpiredArticles()
    }
    if(mode==='rollback'){
      const stale=rssRoundTripReplica(t,650,false,50)
      await relayRssArchive(stale,b)
      assert.equal(b.db.prepare('select isRead from rss_articles where id=2').get().isRead,0)
      await stale.DBHelper.repairSurvivingFeedsUnlocked()
      await relayRssArchive(stale,b)
      assert.equal(b.db.prepare('select isRead from rss_articles where id=2').get().isRead,1)
    }
    if(mode==='same DOI'){
      await b.DBHelper.insertArticleIfAbsent(paper,'feed')
      assert.equal(b.db.prepare('select isRead from rss_articles where id=2').get().isRead,1)
    }
    if(mode.startsWith('different DOI')){
      await b.DBHelper.insertArticleIfAbsent(mode.endsWith('GUID')?
        {...other,guid:'https://journal.test/b',guidFromRdf:true}:other,'feed')
      assert.deepEqual(Object.values(b.db.prepare('select doi,isRead,readModifiedAt from rss_articles where id=2').get()),
        [other.doi,0,0],mode)
      assert.equal(b.db.prepare('select readModifiedAt from rss_pending_reads where articleKey=?')
        .get('\x1frssdoi:'+paper.contentFingerprint+':'+paper.doi).readModifiedAt,150)
    }
    if(mode==='newer unread'){
      await b.DBHelper.updateArticleReadStatus(2,false)
      c.db.exec('update rss_articles set isRead=1,readModifiedAt=180 where id=2')
      await relayRssArchive(b,a)
      assert.equal(a.db.prepare('select isRead from rss_articles where id=2').get().isRead,0)
    }
    await relayRssArchive(b,c)
    assert.deepEqual(Object.values(c.db.prepare('select isRead,readModifiedAt from rss_articles where id=2').get()),
      mode==='newer unread'?[1,180]:[0,0],mode)
  }
})

test('RSS stale DOI witnesses cannot claim newer local choices before the publisher supplies its own DOI',async t=>{
  for(const [remote,stamp,local] of [[0,150,1],[1,150,0],[1,250,0],[1,250,1],[0,250,0]]){
    const a=rssRoundTripReplica(t,710,true,50),b=rssRoundTripReplica(t,710,true,50),c=rssRoundTripReplica(t,710,true,50)
    const plain={...rssRdfPaper(a.RssParser,1),guid:'',guidFromRdf:false,doi:'',link:'https://journal.test/art?id=1'}
    const paper={...plain,doi:'10.7777/a'},other={...plain,doi:'10.7777/b'}
    await a.DBHelper.insertArticleIfAbsent(paper,'feed')
    await b.DBHelper.insertArticleIfAbsent(plain,'feed')
    await c.DBHelper.insertArticleIfAbsent(other,'feed')
    a.db.prepare('update rss_articles set isRead=?,readModifiedAt=? where id=2').run(remote,stamp)
    b.db.prepare('update rss_articles set isRead=?,readModifiedAt=250 where id=2').run(local)
    await relayRssArchive(a,b)
    await relayRssArchive(a,b)
    assert.deepEqual(Object.values(b.db.prepare('select isRead,readModifiedAt,readDoiKey from rss_articles where id=2').get()),
      [local,250,''])
    await b.DBHelper.insertArticleIfAbsent(other,'feed')
    await relayRssArchive(b,c)
    assert.deepEqual(Object.values(c.db.prepare('select isRead,readModifiedAt from rss_articles where id=2').get()),[local,250])
    assert.equal(b.db.prepare('select count(*) n from rss_pending_reads').get().n,0)
  }
})

test('RSS v17 retired DOI recovery needs evidence of the original GUID-less row',async t=>{
  const a=rssRoundTripReplica(t,710,true,50),b=rssRoundTripReplica(t,710,true,50)
  const paper={...rssRdfPaper(a.RssParser,1),guid:'',guidFromRdf:false,doi:'10.7777/a',link:'https://journal.test/art?id=1'}
  await a.DBHelper.insertArticleIfAbsent(paper,'feed')
  await b.DBHelper.insertArticleIfAbsent({...paper,doi:'',guid:'https://test/b',guidFromRdf:true},'feed')
  a.db.exec('update rss_articles set isRead=1,readModifiedAt=150 where id=2')
  await relayRssArchive(a,b)
  b.db.exec('update rss_articles set isRead=0,readModifiedAt=250,dateAdded=1 where id=2')
  await b.DBHelper.cleanupAllExpiredArticles()
  await b.DBHelper.writeMetadataVersion('databaseMaintenanceVersion',17)
  await b.DBHelper.runVersionedMaintenance()
  assert.equal(b.db.prepare("select readDoiKey from rss_rdf_keys where articleKey='https://test/b'").get().readDoiKey,'')
  await relayRssArchive(b,a)
  assert.equal(a.db.prepare('select isRead from rss_articles where id=2').get().isRead,1)
})

test('RSS v17 and v18 upgrades preserve separate DOI choices received after GUID promotion',async t=>{
  for(const version of [17,18])for(const deferred of [false,true]){
    const a=rssRoundTripReplica(t,710,true,50),b=rssRoundTripReplica(t,710,true,50)
    const plain={...rssRdfPaper(a.RssParser,1),guid:'',guidFromRdf:false,doi:'',link:'https://journal.test/art?id=1'}
    const paper={...plain,doi:'10.7777/a'},promoted={...plain,guid:'https://journal.test/item',guidFromRdf:true}
    const doiKey='\x1frssdoi:'+paper.contentFingerprint+':'+paper.doi
    await a.DBHelper.insertArticleIfAbsent(paper,'feed')
    await b.DBHelper.insertArticleIfAbsent(plain,'feed')
    a.db.exec('update rss_articles set isRead=0,readModifiedAt=150 where id=2')
    b.db.exec('update rss_articles set isRead=1,readModifiedAt=250 where id=2')
    await b.DBHelper.insertArticleIfAbsent(promoted,'feed')
    await relayRssArchive(a,b)
    b.db.exec('update rss_articles set dateAdded=1 where id=2')
    await b.DBHelper.cleanupAllExpiredArticles()
    const before={feedUrl:'feed',addedKeys:[],removedKeys:[]}
    await b.DBHelper.exportReadState(1,before,0)
    assert.deepEqual(before.addedKeys,[promoted.guid])
    assert.ok(before.removedKeys.includes(doiKey))
    const stale=rssRoundTripReplica(t,650,false,50)
    if(deferred)await relayRssArchive(stale,b)
    if(version===17){
      b.db.exec('alter table rss_rdf_keys drop column readDoiKey;create table if not exists websites(id integer);'+
        'create table if not exists collections(id integer)')
      await b.DBHelper.migrateFeedColumns()
    }else{
      // This is the inferred association written when v18 first opened a v17 database.
      b.db.prepare('update rss_rdf_keys set readDoiKey=? where articleKey=?').run(doiKey,promoted.guid)
    }
    await b.DBHelper.writeMetadataVersion('databaseMaintenanceVersion',version)
    await b.DBHelper.runVersionedMaintenance()
    await b.DBHelper.runVersionedMaintenance()
    assert.equal(b.db.prepare('select readDoiKey from rss_rdf_keys where articleKey=?').get(promoted.guid).readDoiKey,'')
    if(deferred){
      await stale.DBHelper.repairSurvivingFeedsUnlocked()
      await relayRssArchive(stale,b)
    }
    const after={feedUrl:'feed',addedKeys:[],removedKeys:[]}
    await b.DBHelper.exportReadState(1,after,0)
    assert.deepEqual(after,before)
    await relayRssArchive(b,a)
    assert.deepEqual(Object.values(a.db.prepare('select isRead,readModifiedAt from rss_articles where id=2').get()),[0,150])
  }
})

test('RSS isolated v16 reads recover only on matching DOI and citation when a GUID arrives',async t=>{
  for(const mode of ['rdf','native','native late','native to RDF','native to plain','v18 cached','v18 newer local',
    'v19 cached','conflict','wrong link','wrong author','guid only']){
    const a=rssRoundTripReplica(t,710,true,50),b=rssRoundTripReplica(t,710,true,50),c=rssRoundTripReplica(t,710,true,50)
    const plain={...rssRdfPaper(a.RssParser,1),guid:'',guidFromRdf:false,doi:'',link:'https://journal.test/art?id=1'}
    const paper={...plain,doi:'10.7777/a'}
    const local='\x1frssread:'+plain.contentFingerprint+':'+plain.link
    await a.DBHelper.insertArticleIfAbsent(paper,'feed')
    await b.DBHelper.insertArticleIfAbsent(plain,'feed')
    await c.DBHelper.insertArticleIfAbsent(paper,'feed')
    a.db.exec('update rss_articles set isRead=1,readModifiedAt=150 where id=2')
    await relayRssArchive(a,b)
    b.db.exec("update rss_articles set readDoiKey='' where id=2")
    await b.DBHelper.markRssArticleSeen(1,local)
    b.db.exec('update rss_articles set dateAdded=1 where id=2')
    await b.DBHelper.cleanupAllExpiredArticles()
    await b.DBHelper.writeMetadataVersion('databaseMaintenanceVersion',16)
    await b.DBHelper.runVersionedMaintenance()
    const saved=b.db.prepare('select articleKey,readModifiedAt from rss_pending_reads').get()
    assert.match(saved.articleKey,/^\x1frdfprivate:unverified:/)
    const refreshed={...paper,guid:'https://journal.test/item',guidFromRdf:!mode.startsWith('native')}
    if(mode==='native late'||mode.startsWith('native to ')){
      await b.DBHelper.insertArticleIfAbsent({...refreshed,doi:''},'feed')
      if(mode==='native to RDF')refreshed.guidFromRdf=true
      if(mode==='native to plain')refreshed.guid=''
    }
    if(mode==='conflict')refreshed.doi='10.7777/b'
    if(mode==='wrong link')refreshed.link+='2'
    if(mode==='wrong author')refreshed.author='Another'
    if(mode==='guid only')refreshed.doi=''
    if(mode.startsWith('v18')||mode==='v19 cached'){
      b.db.prepare('insert into rss_articles(feedId,guid,doi,contentFingerprint,link,title,author,publishDate,isRead,readModifiedAt) '+
        'values(1,?,?,?,?,?,?,?,0,?)').run(refreshed.guid,paper.doi,paper.contentFingerprint,paper.link,
        paper.title,paper.author,paper.publishDate,mode==='v18 newer local'?250:0)
      await b.DBHelper.writeMetadataVersion('databaseMaintenanceVersion',mode==='v19 cached'?19:18)
      await b.DBHelper.runVersionedMaintenance()
    }else{
      await b.DBHelper.insertArticleIfAbsent(refreshed,'feed')
      await b.DBHelper.insertArticleIfAbsent(refreshed,'feed')
    }
    const matches=mode.startsWith('native')||mode==='rdf'||mode.startsWith('v18')||mode==='v19 cached'
    if(!matches)assert.deepEqual(b.db.prepare('select articleKey,readModifiedAt from rss_pending_reads').get(),saved)
    else assert.equal(b.db.prepare('select count(*) n from rss_pending_reads where articleKey=?').get(saved.articleKey).n,0)
    await relayRssArchive(b,c)
    assert.deepEqual(Object.values(c.db.prepare('select isRead,readModifiedAt from rss_articles where id=2').get()),
      mode==='v18 newer local'?[0,250]:matches?[1,150]:[0,0],mode)
  }
})

test('RSS a late DOI reconciles isolated choices with newer expired native GUID edits',async t=>{
  for(const mode of ['native','RDF','plain','v19 released','deferred','tie','newer private','conflict']){
    const a=rssRoundTripReplica(t,710,true,50),b=rssRoundTripReplica(t,710,true,50),c=rssRoundTripReplica(t,710,true,50)
    const plain={...rssRdfPaper(a.RssParser,1),guid:'',guidFromRdf:false,doi:'',link:'https://journal.test/art?id=1'}
    const paper={...plain,doi:'10.7777/a'},native={...plain,guid:'https://journal.test/item'}
    const local='\x1frssread:'+plain.contentFingerprint+':'+plain.link
    const key='\x1frssdoi:'+plain.contentFingerprint+':'+paper.doi
    await a.DBHelper.insertArticleIfAbsent(paper,'feed')
    await b.DBHelper.insertArticleIfAbsent(plain,'feed')
    await c.DBHelper.insertArticleIfAbsent(paper,'feed')
    a.db.exec('update rss_articles set isRead=1,readModifiedAt=150 where id=2')
    await relayRssArchive(a,b)
    b.db.exec("update rss_articles set readDoiKey='',dateAdded=1 where id=2")
    await b.DBHelper.markRssArticleSeen(1,local)
    await b.DBHelper.cleanupAllExpiredArticles()
    await b.DBHelper.writeMetadataVersion('databaseMaintenanceVersion',16)
    await b.DBHelper.runVersionedMaintenance()
    await b.DBHelper.insertArticleIfAbsent(native,'feed')
    const stamp=mode==='tie'?150:mode==='newer private'?120:250
    b.db.prepare('update rss_articles set isRead=0,readModifiedAt=?,dateAdded=1 where guid=?').run(stamp,native.guid)
    await b.DBHelper.cleanupAllExpiredArticles()
    const refreshed={...native,doi:mode==='conflict'?'10.7777/b':paper.doi,guidFromRdf:mode==='RDF'}
    if(mode==='plain')refreshed.guid=''
    if(mode==='v19 released'){
      // v19 had already exposed the link read as a DOI, leaving the
      // newer explicit unread in a separate retired GUID clock.
      b.db.prepare('update rss_pending_reads set articleKey=? where articleKey=?')
        .run(key,'\x1frdfprivate:unverified:'+local)
      b.db.prepare('delete from rss_seen_articles where identityKey=?').run('\x1frdfprivate:unverified:'+local)
      await b.DBHelper.markRssArticleSeen(1,key)
      await b.DBHelper.writeMetadataVersion('databaseMaintenanceVersion',19)
      await b.DBHelper.runVersionedMaintenance()
    }
    const stale=rssRoundTripReplica(t,650,false,50)
    if(mode==='deferred')await relayRssArchive(stale,b)
    for(let i=0;i<2;i++)assert.equal(await b.DBHelper.insertArticleIfAbsent(refreshed,'feed'),false)
    if(mode==='deferred'){
      await stale.DBHelper.repairSurvivingFeedsUnlocked()
      await relayRssArchive(stale,b)
    }
    const state={feedUrl:'feed',addedKeys:[],removedKeys:[]}
    await b.DBHelper.exportReadState(1,state,0)
    assert.equal(state.addedKeys.includes(key),mode==='newer private',mode)
    assert.equal(state.removedKeys.includes(key),!['newer private','conflict'].includes(mode),mode)
    await relayRssArchive(b,c)
    assert.deepEqual(Object.values(c.db.prepare('select isRead,readModifiedAt from rss_articles where id=2').get()),
      mode==='conflict'?[0,0]:mode==='newer private'?[1,150]:[0,stamp],mode)
  }
})

test('RSS ordinary pending DOI edits follow an exact native GUID refresh before or after eviction',async t=>{
  for(const expired of [false,true])for(const mode of ['newer local','tie','newer remote','relay without DOI',
    'deferred','other link','other author','other DOI','other GUID','no proof','conflicting proofs']){
    const make=()=>rssRoundTripReplica(t,710,true,50),a=make(),b=make(),c=make()
    const paper={...rssRdfPaper(a.RssParser,1),guid:'',guidFromRdf:false,doi:'10.7777/a',author:'Aa',
      link:'https://journal.test/art?id=1'}
    paper.contentFingerprint=a.RssParser.generateFingerprint(paper.title,paper.author,paper.publishDate)
    const native={...paper,guid:'https://journal.test/item',doi:''}
    const key='\x1frssdoi:'+paper.contentFingerprint+':'+paper.doi
    const refreshed={...native,doi:'https://doi.org/10.7777/A'}
    if(mode==='other link')native.link+='2'
    if(mode==='other author'){
      native.author='BB'
      assert.equal(a.RssParser.generateFingerprint(native.title,native.author,native.publishDate),paper.contentFingerprint)
    }
    if(mode==='other DOI')refreshed.doi='10.7777/b'
    if(mode==='other GUID')refreshed.guid+='2'
    await a.DBHelper.insertArticleIfAbsent(paper,'feed')
    await c.DBHelper.insertArticleIfAbsent(mode==='relay without DOI'?{...paper,doi:''}:paper,'feed')
    a.db.exec('update rss_articles set isRead=1,readModifiedAt=150 where id=2')
    await relayRssArchive(a,b)
    if(mode==='no proof')b.db.exec("delete from rss_seen_articles where identityKey like char(31)||'rssproof:%'")
    if(mode==='conflicting proofs'){
      const d=make()
      await d.DBHelper.insertArticleIfAbsent({...paper,doi:'10.7777/b'},'feed')
      d.db.exec('update rss_articles set isRead=1,readModifiedAt=170 where id=2')
      await relayRssArchive(d,b)
    }
    await b.DBHelper.insertArticleIfAbsent(native,'feed')
    const stamp=mode==='tie'?150:['newer remote','relay without DOI'].includes(mode)?120:250
    b.db.prepare('update rss_articles set isRead=0,readModifiedAt=?,dateAdded=1 where id=2').run(stamp)
    if(expired)await b.DBHelper.cleanupAllExpiredArticles()
    const stale=mode==='deferred'?rssRoundTripReplica(t,650,false,50):null
    if(stale)await relayRssArchive(stale,b)
    for(let i=0;i<2;i++)await b.DBHelper.insertArticleIfAbsent(refreshed,'feed')
    if(stale){
      await stale.DBHelper.repairSurvivingFeedsUnlocked()
      await relayRssArchive(stale,b)
    }
    const matches=['newer local','tie','newer remote','relay without DOI','deferred'].includes(mode)
    if(!expired&&mode==='relay without DOI'){
      const old=Date.now()-181*86400000
      b.db.exec('update rss_feeds set readRetentionDays=365,unreadRetentionDays=365 where id=1')
      b.db.prepare('update rss_articles set dateAdded=? where id=2').run(old)
      b.db.prepare('update rss_seen_articles set lastSeenAt=? where feedId=1').run(old)
      await b.DBHelper.cleanupAllExpiredArticles()
    }
    const owner=expired?b.db.prepare('select doi from rss_rdf_keys where articleKey=?').get(native.guid):
      b.db.prepare('select doi from rss_articles where id=2').get()
    assert.equal(owner.doi,matches?paper.doi:'',mode)
    const state={feedUrl:'feed',addedKeys:[],removedKeys:[]}
    await b.DBHelper.exportReadState(1,state,0)
    const winner=matches&&stamp>=150?[0,stamp]:[1,150]
    assert.equal(state.addedKeys.includes(key),winner[0]===1,mode)
    assert.equal(state.removedKeys.includes(key),winner[0]===0,mode)
    await relayRssArchive(b,c)
    assert.deepEqual(Object.values(c.db.prepare('select isRead,readModifiedAt from rss_articles where id=2').get()),
      winner,mode)
    if(matches)assert.equal(b.db.prepare('select count(*) n from rss_pending_reads where articleKey=?').get(key).n,0)
  }
})

test('RSS exact native publisher DOI can precede the remote proof while live or expired',async t=>{
  for(const order of ['live','expired first','expired later'])for(const mode of ['local','remote','wrong link','other guid']){
    const make=()=>rssRoundTripReplica(t,710,true,50),a=make(),b=make(),c=make()
    const paper={...rssRdfPaper(a.RssParser,1),guid:'',guidFromRdf:false,doi:'10.7777/a',link:'https://journal.test/art?id=1'}
    const native={...paper,guid:'https://journal.test/native',doi:''}
    const updated={...native,doi:'https://doi.org/10.7777/A'}
    if(mode==='wrong link')updated.link+='2'
    if(mode==='other guid')updated.guid+='2'
    await a.DBHelper.insertArticleIfAbsent(paper,'feed')
    await c.DBHelper.insertArticleIfAbsent(paper,'feed')
    await b.DBHelper.insertArticleIfAbsent(native,'feed')
    a.db.exec('update rss_articles set isRead=1,readModifiedAt=150 where id=2')
    b.db.prepare('update rss_articles set dateAdded=1,isRead=0,readModifiedAt=? where id=2').run(mode==='remote'?120:250)
    if(order==='expired first')await b.DBHelper.cleanupAllExpiredArticles()
    await b.DBHelper.insertArticleIfAbsent(updated,'feed')
    if(order==='expired later')await b.DBHelper.cleanupAllExpiredArticles()
    // No repeat publisher refresh after the earlier read arrives.
    await relayRssArchive(a,b)
    await relayRssArchive(b,c)
    assert.deepEqual(Object.values(c.db.prepare('select isRead,readModifiedAt from rss_articles where id=2').get()),
      mode==='local'?[0,250]:[1,150],order+' '+mode)
    if(!['local','remote'].includes(mode)){
      const owner=order==='live'?b.db.prepare('select doi from rss_articles where id=2').get():
        b.db.prepare('select doi from rss_rdf_keys where articleKey=?').get(native.guid)
      assert.equal(owner.doi,'',order+' '+mode)
    }
  }
})

test('RSS a verified native relay keeps all witnessed URLs without transferring a reused GUID',async t=>{
  for(const expired of [false,true])for(const before of [false,true]){
    const make=()=>rssRoundTripReplica(t,710,true,50)
    const a=make(),tracked=make(),b=make(),same=make(),plain=make(),foreign=make(),other=make()
    const paper={...rssRdfPaper(a.RssParser,1),guid:'',guidFromRdf:false,doi:'10.7777/a',link:'https://journal.test/art?id=1'}
    const campaign={...paper,link:paper.link+'&utm_campaign=feed'}
    const native={...paper,guid:'https://journal.test/native',doi:''}
    const reused={...native,doi:'10.7777/b',title:'Unrelated second issue article',link:'https://journal.test/art?id=2'}
    reused.contentFingerprint=a.RssParser.generateFingerprint(reused.title,reused.author,reused.publishDate)
    await a.DBHelper.insertArticleIfAbsent(paper,'feed')
    await tracked.DBHelper.insertArticleIfAbsent(campaign,'feed')
    a.db.exec('update rss_articles set isRead=1,readModifiedAt=150 where id=2')
    tracked.db.exec('update rss_articles set isRead=1,readModifiedAt=160 where id=2')
    await relayRssArchive(a,b)
    await relayRssArchive(tracked,b)
    await b.DBHelper.insertArticleIfAbsent(native,'feed')
    if(expired){
      b.db.exec('update rss_articles set dateAdded=1 where id=2')
      await b.DBHelper.cleanupAllExpiredArticles()
    }
    await b.DBHelper.insertArticleIfAbsent({...native,doi:paper.doi},'feed')
    const state={feedUrl:'feed',addedKeys:[],removedKeys:[]}
    await b.DBHelper.exportReadState(1,state,0)
    assert.ok(!state.addedKeys.includes(native.guid))
    assert.equal(new Set(state.addedKeys).size,state.addedKeys.length)
    assert.ok(!JSON.stringify(state).includes('utm_campaign'))
    for(const [peer,item,expected] of [[same,native,1],[plain,{...campaign,doi:''},1],[foreign,reused,0]]){
      if(before)await peer.DBHelper.insertArticleIfAbsent(item,'feed')
      await relayRssArchive(b,peer)
      if(!before)await peer.DBHelper.insertArticleIfAbsent(item,'feed')
      assert.deepEqual(Object.values(peer.db.prepare('select isRead,readModifiedAt from rss_articles where id=2').get()),
        [expected,expected?160:0])
    }
    await other.DBHelper.insertArticleIfAbsent({...reused,guid:''},'feed')
    await relayRssArchive(same,foreign)
    await relayRssArchive(foreign,other)
    assert.equal(other.db.prepare('select isRead from rss_articles where id=2').get().isRead,0)
    await same.DBHelper.updateArticleReadStatus(2,false)
    await relayRssArchive(same,a)
    assert.equal(a.db.prepare('select isRead from rss_articles where id=2').get().isRead,0)
  }
})

test('RSS a corrected publisher DOI supersedes only that native GUID candidate',async t=>{
  for(const order of ['live','expired first','expired between','expired last','legacy conflict','reverted']){
    const make=()=>rssRoundTripReplica(t,710,true,50),old=make(),owner=make(),current=make(),peer=make()
    const paper={...rssRdfPaper(old.RssParser,1),guid:'',guidFromRdf:false,doi:'10.7777/a',link:'https://journal.test/art?id=1'}
    const next={...paper,doi:'10.7777/b'},native={...paper,doi:'',guid:'https://journal.test/a_%'}
    const first={...native,doi:paper.doi},second={...native,doi:next.doi}
    const key='\x1frssdoi:'+paper.contentFingerprint+':'
    const candidate='\x1frdfprivate:published:'+key
    const expire=async()=>{
      owner.db.exec('update rss_articles set dateAdded=1 where id=2')
      await owner.DBHelper.cleanupAllExpiredArticles()
    }
    await old.DBHelper.insertArticleIfAbsent(paper,'feed')
    await current.DBHelper.insertArticleIfAbsent(next,'feed')
    await owner.DBHelper.insertArticleIfAbsent(native,'feed')
    await peer.DBHelper.insertArticleIfAbsent(paper,'feed')
    old.db.exec('update rss_articles set isRead=1,readModifiedAt=150 where id=2')
    current.db.exec('update rss_articles set isRead=1,readModifiedAt=180 where id=2')
    owner.db.exec('update rss_articles set isRead=0,readModifiedAt=250 where id=2')
    const unrelated=candidate+'10.7777/third\x1fhttps://journal.test/a12'
    await owner.DBHelper.markRssArticleSeen(1,unrelated)
    if(order==='expired first')await expire()
    await owner.DBHelper.insertArticleIfAbsent(first,'feed')
    if(order==='expired between')await expire()
    if(order==='legacy conflict'){
      // Earlier builds persisted both observations with no reliable order.
      await owner.DBHelper.markRssArticleSeen(1,candidate+next.doi+'\x1f'+native.guid)
      await relayRssArchive(old,owner)
      assert.equal(owner.db.prepare('select doi from rss_articles where id=2').get().doi,'')
    }
    await owner.DBHelper.insertArticleIfAbsent(second,'feed')
    if(order==='reverted')await owner.DBHelper.insertArticleIfAbsent(first,'feed')
    if(order==='expired last')await expire()
    const reverted=order==='reverted'
    await relayRssArchive(reverted?current:old,owner)
    await relayRssArchive(owner,peer)
    const stored=()=>order.startsWith('expired')?
      owner.db.prepare('select doi from rss_rdf_keys where articleKey=?').get(native.guid).doi:
      owner.db.prepare('select doi from rss_articles where id=2').get().doi
    assert.equal(stored(),'',order)
    if(!reverted)assert.deepEqual(Object.values(peer.db.prepare('select isRead,readModifiedAt from rss_articles where id=2').get()),[1,150])
    await relayRssArchive(reverted?old:current,owner)
    assert.equal(stored(),reverted?paper.doi:next.doi,order)
    assert.ok(await owner.DBHelper.hasRssSeenArticle(1,unrelated),order)
    const exported={feedUrl:'feed',addedKeys:[],removedKeys:[]}
    await owner.DBHelper.exportReadState(1,exported,0)
    assert.ok(exported.addedKeys.includes(key+(reverted?next.doi:paper.doi)),order)
    assert.ok(exported.removedKeys.includes(key+(reverted?paper.doi:next.doi)),order)
  }
})

test('RSS DOI relays retain GUID scope after tracking changes, rotation and eviction',async t=>{
  for(const mode of ['tracking','no link','expired','expired tracking','rotated','expired rotated','archive first','legacy proof','aged sender']){
    const make=()=>rssRoundTripReplica(t,710,true,50)
    const source=make(),bridge=make(),relay=make(),foreign=make(),valid=make()
    const paper={...rssRdfPaper(source.RssParser,1),guid:'',guidFromRdf:false,doi:'10.7777/a',link:'https://journal.test/art?id=1'}
    const native={...paper,doi:'',guid:'https://journal.test/item'}
    const tracked={...paper,guid:native.guid+(mode.includes('rotated')?'2':''),
      link:mode==='no link'?'':paper.link+(mode==='expired'?'':'&utm_campaign=feed')}
    const reused={...tracked,doi:'10.7777/b',title:'Second article',link:'https://journal.test/art?id=2'}
    reused.contentFingerprint=source.RssParser.generateFingerprint(reused.title,reused.author,reused.publishDate)
    await source.DBHelper.insertArticleIfAbsent(paper,'feed')
    source.db.exec('update rss_articles set isRead=1,readModifiedAt=150 where id=2')
    await relayRssArchive(source,bridge)
    await bridge.DBHelper.insertArticleIfAbsent(native,'feed')
    await bridge.DBHelper.insertArticleIfAbsent({...native,doi:paper.doi},'feed')
    if(mode==='aged sender'){
      bridge.db.exec('update rss_articles set dateAdded=1 where id=2')
      await bridge.DBHelper.cleanupAllExpiredArticles()
      // The feed still serves this retired identity after ordinary proof expiry.
      bridge.db.exec("update rss_seen_articles set lastSeenAt=1,retainedAt=0 where identityKey like char(31)||'rssproof:%'")
      await bridge.DBHelper.cleanupAllExpiredArticles()
    }
    if(mode!=='archive first')await relay.DBHelper.insertArticleIfAbsent(tracked,'feed')
    if(mode.startsWith('expired')){
      relay.db.exec('update rss_articles set dateAdded=1 where id=2')
      await relay.DBHelper.cleanupAllExpiredArticles()
    }
    if(mode==='legacy proof'){
      const state={feedUrl:'feed',addedKeys:[],removedKeys:[]}
      await bridge.DBHelper.exportReadState(1,state,0)
      const key='\x1frssdoi:'+paper.contentFingerprint+':'+paper.doi
      const scope=state.addedKeys.indexOf(bridge.DBHelper.rssGuidProof('',key))
      assert.ok(scope>=0)
      state.addedKeys.splice(scope,1)
      state.addedAt.splice(scope,1)
      await relay.DBHelper.commitArchiveSubscriptions([],[],[state],new Map(),await bridge.DBHelper.queryRetiredFeeds())
    }else await relayRssArchive(bridge,relay)
    if(mode==='archive first')await relay.DBHelper.insertArticleIfAbsent(tracked,'feed')
    await foreign.DBHelper.insertArticleIfAbsent(reused,'feed')
    await valid.DBHelper.insertArticleIfAbsent(paper,'feed')
    await relayRssArchive(relay,foreign)
    await relayRssArchive(relay,valid)
    assert.deepEqual(Object.values(foreign.db.prepare('select isRead,readModifiedAt from rss_articles where id=2').get()),[0,0],mode)
    assert.deepEqual(Object.values(valid.db.prepare('select isRead,readModifiedAt from rss_articles where id=2').get()),[1,150],mode)
  }
})

test('RSS corrected candidates cannot send or receive bare GUID edits during confirmation',async t=>{
  for(const mode of ['live','expired','expired first','v20 replaced','v20 ambiguous','expired v20']){
    const make=()=>rssRoundTripReplica(t,710,true,50),old=make(),owner=make(),next=make(),foreign=make(),same=make()
    const paper={...rssRdfPaper(old.RssParser,1),guid:'',guidFromRdf:false,doi:'10.7777/a',link:'https://journal.test/art?id=1'}
    const native={...paper,guid:'https://journal.test/native',doi:''}
    const current={...paper,doi:'10.7777/b'},other={...native,doi:'10.7777/c',title:'Unrelated',link:paper.link+'2'}
    other.contentFingerprint=old.RssParser.generateFingerprint(other.title,other.author,other.publishDate)
    for(const [device,item] of [[owner,native],[old,paper],[next,current],[foreign,other],[same,{...native,doi:paper.doi}]]){
      await device.DBHelper.insertArticleIfAbsent(item,'feed')
      device.db.exec('update rss_articles set isRead=1,readModifiedAt=150 where id=2')
    }
    const expire=async()=>{
      owner.db.exec('update rss_articles set dateAdded=1 where id=2')
      await owner.DBHelper.cleanupAllExpiredArticles()
    }
    owner.db.exec('update rss_articles set isRead=0,readModifiedAt=250 where id=2')
    if(mode==='expired first')await expire()
    await owner.DBHelper.insertArticleIfAbsent({...native,doi:paper.doi},'feed')
    if(mode==='v20 ambiguous'){
      await owner.DBHelper.markRssArticleSeen(1,'\x1frdfprivate:published:\x1frssdoi:'+paper.contentFingerprint+
        ':'+current.doi+'\x1f'+native.guid)
    }else await owner.DBHelper.insertArticleIfAbsent({...native,doi:current.doi},'feed')
    if(mode==='expired'||mode==='expired v20')await expire()
    if(mode.includes('v20')){
      owner.db.exec("delete from rss_seen_articles where identityKey like char(31)||'rdfprivate:held:%'")
      await owner.DBHelper.writeMetadataVersion('databaseMaintenanceVersion',20)
      await owner.DBHelper.runVersionedMaintenance()
    }
    await relayRssArchive(old,owner)
    for(const peer of [foreign,same]){
      await relayRssArchive(owner,peer)
      assert.deepEqual(Object.values(peer.db.prepare('select isRead,readModifiedAt from rss_articles where id=2').get()),[1,150],mode)
    }
    foreign.db.exec('update rss_articles set readModifiedAt=350 where id=2')
    await relayRssArchive(foreign,owner)
    if(mode==='v20 ambiguous')await owner.DBHelper.insertArticleIfAbsent({...native,doi:current.doi},'feed')
    await relayRssArchive(next,owner)
    await relayRssArchive(foreign,owner)
    await relayRssArchive(owner,next)
    assert.deepEqual(Object.values(next.db.prepare('select isRead,readModifiedAt from rss_articles where id=2').get()),[0,250],mode)
  }
})

test('RSS a rotated GUID keeps the scope of legacy proof pairs across upgrade and expiry',async t=>{
  for(const mode of ['live','expired','archive first','v20 live','v20 expired','v20 pending','aged pending']){
    const make=()=>rssRoundTripReplica(t,710,true,50),source=make(),bridge=make(),receiver=make(),peer=make(),valid=make()
    const paper={...rssRdfPaper(source.RssParser,1),guid:'',guidFromRdf:false,doi:'10.7777/a',link:'https://journal.test/art?id=1'}
    const native={...paper,guid:'https://journal.test/original',doi:''}
    const rotated={...paper,guid:'https://journal.test/rotated',link:paper.link+'&utm_campaign=test'}
    const reused={...rotated,doi:'10.7777/b',title:'Other paper',link:'https://journal.test/art?id=2'}
    reused.contentFingerprint=source.RssParser.generateFingerprint(reused.title,reused.author,reused.publishDate)
    await source.DBHelper.insertArticleIfAbsent(paper,'feed')
    source.db.exec('update rss_articles set isRead=1,readModifiedAt=150 where id=2')
    await relayRssArchive(source,bridge)
    await bridge.DBHelper.insertArticleIfAbsent(native,'feed')
    await bridge.DBHelper.insertArticleIfAbsent({...native,doi:paper.doi},'feed')
    const state={feedUrl:'feed',addedKeys:[],removedKeys:[]}
    await bridge.DBHelper.exportReadState(1,state,0)
    const key='\x1frssdoi:'+paper.contentFingerprint+':'+paper.doi
    const scope=state.addedKeys.indexOf(bridge.DBHelper.rssGuidProof('',key))
    assert.ok(scope>=0)
    state.addedKeys.splice(scope,1)
    state.addedAt.splice(scope,1)
    const late=mode==='archive first'||mode.endsWith('pending')
    if(!late)await receiver.DBHelper.insertArticleIfAbsent(rotated,'feed')
    if(mode.includes('expired')){
      receiver.db.exec('update rss_articles set dateAdded=1 where id=2')
      await receiver.DBHelper.cleanupAllExpiredArticles()
    }
    await receiver.DBHelper.commitArchiveSubscriptions([],[],[state],new Map(),await bridge.DBHelper.queryRetiredFeeds())
    if(mode.startsWith('v20')){
      // Keep exactly the two proof digests carried by pre-scope archives.
      receiver.db.exec("delete from rss_seen_articles where identityKey like char(31)||'rdfprivate:scope:%' "+
        "or identityKey like char(31)||'rdfprivate:verified:%' or identityKey like char(31)||'rssproof:%'")
      for(const token of state.addedKeys)if(token.startsWith('\x1frssproof:'))await receiver.DBHelper.markRssArticleSeen(1,token)
      await receiver.DBHelper.writeMetadataVersion('databaseMaintenanceVersion',20)
      await receiver.DBHelper.runVersionedMaintenance()
    }
    if(mode==='aged pending'){
      receiver.db.exec("update rss_seen_articles set lastSeenAt=1,retainedAt=0 where identityKey like char(31)||'rssproof:%' "+
        "or identityKey like char(31)||'rdfprivate:scope:%'")
      await receiver.DBHelper.cleanupAllExpiredArticles()
      const held={feedUrl:'feed',addedKeys:[],removedKeys:[]}
      await receiver.DBHelper.exportReadState(1,held,0)
      for(const token of state.addedKeys)assert.ok(held.addedKeys.includes(token),token)
    }
    if(late)await receiver.DBHelper.insertArticleIfAbsent(rotated,'feed')
    await peer.DBHelper.insertArticleIfAbsent(reused,'feed')
    await valid.DBHelper.insertArticleIfAbsent(paper,'feed')
    await relayRssArchive(receiver,peer)
    await relayRssArchive(receiver,valid)
    assert.deepEqual(Object.values(peer.db.prepare('select isRead,readModifiedAt from rss_articles where id=2').get()),[0,0],mode)
    assert.deepEqual(Object.values(valid.db.prepare('select isRead,readModifiedAt from rss_articles where id=2').get()),[1,150],mode)
    // The unrelated peer may edit its own paper and send the same raw
    // GUID back. The scoped receiver must not transfer that clock to /a.
    peer.db.exec('update rss_articles set isRead=0,readModifiedAt=350 where id=2')
    await relayRssArchive(peer,receiver)
    await relayRssArchive(receiver,valid)
    assert.deepEqual(Object.values(valid.db.prepare('select isRead,readModifiedAt from rss_articles where id=2').get()),[1,150],mode)
    // The receiver must still accept genuine edits through the DOI.
    valid.db.exec('update rss_articles set isRead=0,readModifiedAt=400 where id=2')
    await relayRssArchive(valid,receiver)
    await relayRssArchive(receiver,source)
    assert.deepEqual(Object.values(source.db.prepare('select isRead,readModifiedAt from rss_articles where id=2').get()),[0,400],mode)
  }
})

test('RSS pending reverse GUID edits cannot outrank scoped DOI evidence on first download',async t=>{
  for(const mode of ['scope first','raw first','native without DOI']){
    const make=()=>rssRoundTripReplica(t,710,true,50),source=make(),bridge=make(),receiver=make(),peer=make()
    const paper={...rssRdfPaper(source.RssParser,1),guid:'',guidFromRdf:false,doi:'10.7777/a',link:'https://journal.test/art?id=1'}
    const native={...paper,guid:'urn:test:1',doi:''}
    const downloaded=mode==='native without DOI'?native:{...paper,guid:'urn:test:2'}
    const reused={...downloaded,doi:'10.7777/b',title:'Other paper',link:'https://journal.test/art?id=2'}
    reused.contentFingerprint=source.RssParser.generateFingerprint(reused.title,reused.author,reused.publishDate)
    await source.DBHelper.insertArticleIfAbsent(paper,'feed')
    source.db.exec('update rss_articles set isRead=1,readModifiedAt=150 where id=2')
    await relayRssArchive(source,bridge)
    await bridge.DBHelper.insertArticleIfAbsent(native,'feed')
    await bridge.DBHelper.insertArticleIfAbsent({...native,doi:paper.doi},'feed')
    await peer.DBHelper.insertArticleIfAbsent(reused,'feed')
    peer.db.exec('update rss_articles set isRead=0,readModifiedAt=350 where id=2')
    for(const device of mode==='raw first'?[peer,bridge]:[bridge,peer])await relayRssArchive(device,receiver)
    await receiver.DBHelper.insertArticleIfAbsent(downloaded,'feed')
    await relayRssArchive(receiver,source)
    for(const x of [receiver,source])assert.deepEqual(Object.values(x.db.prepare(
      'select isRead,readModifiedAt from rss_articles where id=2').get()),[1,150],mode)
  }
})

test('RSS an unrelated first archive cannot override an existing DOI through a reused GUID',async t=>{
  for(const mode of ['live','expired','legacy','expired legacy','bulk']){
    const make=()=>rssRoundTripReplica(t,710,true,50),source=make(),bridge=make(),receiver=make(),peer=make()
    const paper={...rssRdfPaper(source.RssParser,1),guid:'',guidFromRdf:false,doi:'10.7777/a',link:'https://journal.test/art?id=1'}
    const native={...paper,guid:'urn:test:1',doi:''},downloaded={...paper,guid:'urn:test:2'}
    const reused={...downloaded,doi:'10.7777/b',title:'Other paper',link:'https://journal.test/art?id=2'}
    reused.contentFingerprint=source.RssParser.generateFingerprint(reused.title,reused.author,reused.publishDate)
    await source.DBHelper.insertArticleIfAbsent(paper,'feed')
    source.db.exec('update rss_articles set isRead=1,readModifiedAt=150 where id=2')
    await relayRssArchive(source,bridge)
    await bridge.DBHelper.insertArticleIfAbsent(native,'feed')
    await bridge.DBHelper.insertArticleIfAbsent({...native,doi:paper.doi},'feed')
    await receiver.DBHelper.insertArticleIfAbsent(downloaded,'feed')
    if(mode.includes('expired')){
      receiver.db.exec('update rss_articles set dateAdded=1 where id=2')
      await receiver.DBHelper.cleanupAllExpiredArticles()
    }
    await peer.DBHelper.insertArticleIfAbsent(reused,'feed')
    if(mode==='bulk')await peer.DBHelper.insertArticleIfAbsent({...paper,guid:'urn:test:3',doi:'10.7777/c'},'feed')
    peer.db.exec('update rss_articles set isRead=0,readModifiedAt=350 where id>=2')
    if(mode.includes('legacy')){
      // Old clients did not include a GUID digest beside their DOI.
      const state={feedUrl:'feed',addedKeys:[],removedKeys:[]}
      await peer.DBHelper.exportReadState(1,state,0)
      const key='\x1frssdoi:'+reused.contentFingerprint+':'+reused.doi
      const ix=state.removedKeys.indexOf(peer.DBHelper.rssGuidProof(reused.guid,key))
      assert.ok(ix>=0)
      state.removedKeys.splice(ix,1)
      state.removedAt.splice(ix,1)
      await receiver.DBHelper.commitArchiveSubscriptions([],[],[state],new Map(),await peer.DBHelper.queryRetiredFeeds())
    }else await relayRssArchive(peer,receiver)
    await relayRssArchive(bridge,receiver)
    await relayRssArchive(receiver,source)
    const retained=mode.includes('expired')?receiver.db.prepare('select isRead,readModifiedAt from rss_pending_reads where articleKey=?').get(downloaded.guid):
      receiver.db.prepare('select isRead,readModifiedAt from rss_articles where id=2').get()
    assert.deepEqual(Object.values(retained),[1,150],mode)
    assert.deepEqual(Object.values(source.db.prepare('select isRead,readModifiedAt from rss_articles where id=2').get()),[1,150],mode)
  }
})

test('RSS legacy DOI snapshots cannot claim a reused GUID before download or publisher confirmation',async t=>{
  for(const mode of ['download later','DOI later','two old choices','old bare only','old bare early','old bare before DOI']){
    const make=()=>rssRoundTripReplica(t,710,true,50),reader=make(),peer=make(),source=make(),bridge=make()
    const article={...rssRdfPaper(source.RssParser,1),guid:'urn:test:1',guidFromRdf:false,doi:'10.7777/a',link:'https://journal.test/art?id=1'}
    const bare={...article,doi:''}
    await source.DBHelper.insertArticleIfAbsent({...article,guid:''},'feed')
    source.db.exec('update rss_articles set isRead=1,readModifiedAt=150 where id=2')
    await relayRssArchive(source,bridge)
    await bridge.DBHelper.insertArticleIfAbsent(bare,'feed')
    await bridge.DBHelper.insertArticleIfAbsent(article,'feed')
    if(mode==='DOI later'||mode==='old bare before DOI')await reader.DBHelper.insertArticleIfAbsent(bare,'feed')
    if(mode==='old bare only')await reader.DBHelper.insertArticleIfAbsent(article,'feed')
    const foreign={...article,title:'Other paper',link:'https://journal.test/art?id=2',doi:'10.7777/b'}
    foreign.contentFingerprint=peer.RssParser.generateFingerprint(foreign.title,foreign.author,foreign.publishDate)
    await peer.DBHelper.insertArticleIfAbsent(foreign,'feed')
    peer.db.exec('update rss_articles set isRead=0,readModifiedAt=350 where id=2')
    const state={feedUrl:'feed',addedKeys:[],removedKeys:[]}
    await peer.DBHelper.exportReadState(1,state,0)
    const key='\x1frssdoi:'+foreign.contentFingerprint+':'+foreign.doi
    // Archive format before per-GUID proofs. A bulk clock cannot prove
    // which of the GUIDs belongs to a DOI.
    state.removedKeys=mode.startsWith('old bare')?[article.guid]:
      state.removedKeys.filter(k=>k!==peer.DBHelper.rssGuidProof(foreign.guid,key))
    if(mode==='two old choices')state.removedKeys.push('urn:test:2','\x1frssdoi:123:10.7777/c')
    state.removedAt=state.removedKeys.map(()=>350)
    await reader.DBHelper.commitArchiveSubscriptions([],[],[state],new Map(),await peer.DBHelper.queryRetiredFeeds())
    if(mode==='old bare early'){
      reader.db.exec("update rss_seen_articles set lastSeenAt=1 where identityKey like char(31)||'rdfprivate:legacy-guid:%'")
      await reader.DBHelper.cleanupAllExpiredArticles()
    }
    await reader.DBHelper.insertArticleIfAbsent(article,'feed')
    await relayRssArchive(bridge,reader)
    await relayRssArchive(reader,source)
    for(const device of [reader,source])assert.deepEqual(Object.values(device.db.prepare(
      'select isRead,readModifiedAt from rss_articles where id=2').get()),[1,150],mode)
  }
})

test('RSS DOI-less GUID edits require matching citation evidence before and after retention',async t=>{
  for(const mode of ['live','expired sender','expired reader','download later','through relay','no link','same title']){
    const make=()=>rssRoundTripReplica(t,710,true,50),sender=make(),reader=make(),same=make(),relay=make()
    const first={...rssRdfPaper(sender.RssParser,1),guid:'urn:test:1',guidFromRdf:false,doi:'',
      link:mode==='no link'?'':'https://journal.test/art?id=1'}
    const foreign={...first,doi:'10.7777/b',title:mode==='same title'?first.title:'Other paper',
      link:mode==='no link'?'':'https://journal.test/art?id=2'}
    foreign.contentFingerprint=sender.RssParser.generateFingerprint(foreign.title,foreign.author,foreign.publishDate)
    await sender.DBHelper.insertArticleIfAbsent(first,'feed')
    sender.db.exec('update rss_articles set isRead=1,readModifiedAt=350 where id=2')
    const late=mode==='download later'||mode==='through relay'
    if(!late){
      await reader.DBHelper.insertArticleIfAbsent(foreign,'feed')
      await same.DBHelper.insertArticleIfAbsent({...first,doi:'10.7777/a'},'feed')
    }
    if(mode.startsWith('expired')){
      const expired=mode==='expired sender'?sender:reader
      expired.db.exec('update rss_articles set dateAdded=1 where id=2')
      await expired.DBHelper.cleanupAllExpiredArticles()
    }
    const state={feedUrl:'feed',addedKeys:[],removedKeys:[]}
    await sender.DBHelper.exportReadState(1,state,0)
    assert.match(state.guidEvidence[0],/^[a-f0-9]{64}:[a-f0-9]{64}$/)
    assert.ok(!JSON.stringify(state).includes('art?id='))
    if(mode==='through relay')await relayRssArchive(sender,relay)
    for(const x of [reader,same])await relayRssArchive(mode==='through relay'?relay:sender,x)
    if(late){
      await reader.DBHelper.insertArticleIfAbsent(foreign,'feed')
      await same.DBHelper.insertArticleIfAbsent({...first,doi:'10.7777/a'},'feed')
    }
    if(mode==='expired reader')assert.equal(reader.db.prepare(
      'select count(*) n from rss_pending_reads where articleKey=?').get(foreign.guid).n,0)
    else assert.deepEqual(Object.values(reader.db.prepare('select isRead,readModifiedAt from rss_articles where id=2').get()),[0,0],mode)
    assert.deepEqual(Object.values(same.db.prepare('select isRead,readModifiedAt from rss_articles where id=2').get()),[1,350],mode)
  }
})

test('RSS v21 upgrade isolates legacy GUIDs queued before the first download',async t=>{
  for(const withDoi of [false,true]){
    const reader=rssRoundTripReplica(t,710,true,50),peer=rssRoundTripReplica(t,710,true,50)
    const article={...rssRdfPaper(peer.RssParser,1),guid:'urn:test:1',guidFromRdf:false,
      doi:'10.7777/a',link:'https://journal.test/art?id=1'}
    const helper=reader.DBHelper
    reader.db.prepare('insert into rss_pending_reads values(1,?,0,350)').run(article.guid)
    if(withDoi)reader.db.prepare('insert into rss_pending_reads values(1,?,0,350)').run('\x1frssdoi:123:10.7777/b')
    await helper.writeMetadataVersion('databaseMaintenanceVersion',21)
    await helper.runVersionedMaintenance()
    await helper.runVersionedMaintenance()
    await helper.insertArticleIfAbsent(article,'feed')
    await peer.DBHelper.insertArticleIfAbsent(article,'feed')
    peer.db.exec('update rss_articles set isRead=1,readModifiedAt=150 where id=2')
    await relayRssArchive(peer,reader)
    await relayRssArchive(reader,peer)
    for(const device of [reader,peer])assert.deepEqual(Object.values(device.db.prepare(
      'select isRead,readModifiedAt from rss_articles where id=2').get()),[1,150])
  }
})

test('RSS bulk read keeps pre-upgrade unowned GUIDs isolated until download',async t=>{
  for(const scope of ['feed','all']){
    const make=()=>rssRoundTripReplica(t,710,true,50),reader=make(),peer=make()
    const paper={...rssRdfPaper(reader.RssParser,1),guid:'urn:test:1',guidFromRdf:false,
      doi:'10.7777/a',link:'https://journal.test/art?id=1'}
    reader.db.prepare('insert into rss_pending_reads values(1,?,0,350)').run(paper.guid)
    await reader.DBHelper.writeMetadataVersion('databaseMaintenanceVersion',21)
    await reader.DBHelper.runVersionedMaintenance()
    if(scope==='feed')await reader.DBHelper.markAllReadByFeedId(1)
    else await reader.DBHelper.markAllRssArticlesRead()
    await reader.DBHelper.insertArticleIfAbsent(paper,'feed')
    await peer.DBHelper.insertArticleIfAbsent(paper,'feed')
    peer.db.exec('update rss_articles set isRead=0,readModifiedAt=150 where id=2')
    await relayRssArchive(reader,peer)
    assert.deepEqual(Object.values(reader.db.prepare('select isRead,readModifiedAt from rss_articles where id=2').get()),[0,0])
    assert.deepEqual(Object.values(peer.db.prepare('select isRead,readModifiedAt from rss_articles where id=2').get()),[0,150])
  }
})

async function legacyNativeRead(t,paper,read,stamp){
  const sender=rssRoundTripReplica(t,710,true,50)
  await sender.DBHelper.insertArticleIfAbsent(paper,'feed')
  sender.db.prepare('update rss_articles set isRead=?,readModifiedAt=? where id=2').run(read,stamp)
  const state={feedUrl:'feed',addedKeys:[],removedKeys:[]}
  await sender.DBHelper.exportReadState(1,state,0)
  const doi='\x1frssdoi:'+paper.contentFingerprint+':'+paper.doi
  const keys=read?'addedKeys':'removedKeys'
  state[keys]=state[keys].filter(k=>k!==sender.DBHelper.rssGuidProof(paper.guid,doi))
  state[read?'addedAt':'removedAt']=state[keys].map(()=>stamp)
  return async reader=>reader.DBHelper.commitArchiveSubscriptions([],[],[state],new Map(),
    await sender.DBHelper.queryRetiredFeeds())
}

test('RSS upgrade replays parked joint proofs without a second archive',async t=>{
  for(const mode of ['matched','local newer','other link','other guid']){
    const reader=rssRoundTripReplica(t,710,true,50),b=reader.DBHelper
    const paper={...rssRdfPaper(reader.RssParser,1),guid:'urn:test:1',guidFromRdf:false,
      doi:'10.7777/a',link:'https://journal.test/art?id=1'}
    const local={...paper,doi:''}
    if(mode==='other link')local.link+='2'
    if(mode==='other guid')local.guid+='2'
    await b.insertArticleIfAbsent(local,'feed')
    if(mode==='local newer')reader.db.exec('update rss_articles set isRead=0,readModifiedAt=500 where id=2')
    // v21 retained the proof but did not yet recognize the joint digest.
    const bind=b.bindScopedRssGuidUnlocked
    b.bindScopedRssGuidUnlocked=async()=>{}
    await (await legacyNativeRead(t,paper,1,350))(reader)
    b.bindScopedRssGuidUnlocked=bind
    await b.writeMetadataVersion('databaseMaintenanceVersion',21)
    await b.writeMetadataVersion('rssLegacyGuidVersion',1)
    await b.runVersionedMaintenance()
    await b.runVersionedMaintenance()
    assert.deepEqual(Object.values(reader.db.prepare('select isRead,readModifiedAt from rss_articles where id=2').get()),
      mode==='matched'?[1,350]:mode==='local newer'?[0,500]:[0,0],mode)
    assert.equal(reader.db.prepare('select count(*) n from rss_pending_reads').get().n,mode.startsWith('other')?1:0)
  }
})

test('RSS parked native proof can reunite an expired choice across upgrade',async t=>{
  for(const mode of ['upgrade','archive after upgrade','other link']){
    const make=()=>rssRoundTripReplica(t,710,true,50),reader=make(),peer=make(),b=reader.DBHelper
    const paper={...rssRdfPaper(reader.RssParser,1),guid:'urn:test:1',guidFromRdf:false,
      doi:'10.7777/a',link:'https://journal.test/art?id=1'}
    const local={...paper,doi:'',link:mode==='other link'?paper.link+'2':paper.link}
    await b.insertArticleIfAbsent(local,'feed')
    reader.db.exec('update rss_articles set isRead=0,readModifiedAt=500,dateAdded=1 where id=2')
    await b.cleanupAllExpiredArticles()
    const receive=await legacyNativeRead(t,paper,1,350)
    if(mode!=='archive after upgrade'){
      const bind=b.bindScopedRssGuidUnlocked
      b.bindScopedRssGuidUnlocked=async()=>{}
      await receive(reader)
      b.bindScopedRssGuidUnlocked=bind
    }
    await b.writeMetadataVersion('databaseMaintenanceVersion',21)
    await b.runVersionedMaintenance()
    if(mode==='archive after upgrade')await receive(reader)
    await peer.DBHelper.insertArticleIfAbsent({...paper,guid:'urn:other'},'feed')
    await relayRssArchive(reader,peer)
    assert.deepEqual(Object.values(peer.db.prepare('select isRead,readModifiedAt from rss_articles where id=2').get()),
      mode==='other link'?[1,350]:[0,500],mode)
  }
})

test('RSS publisher confirmation and corrections replace inferred native DOI bindings',async t=>{
  for(const mode of ['same','before','after','expired same','expired before','expired after','wrong link']){
    const make=()=>rssRoundTripReplica(t,710,true,50),reader=make(),peer=make()
    const paper={...rssRdfPaper(reader.RssParser,1),guid:'urn:test:1',guidFromRdf:false,
      doi:'10.7777/a',link:'https://journal.test/art?id=1'}
    const old={...paper,doi:'10.7777/b'}
    const same=mode.endsWith('same'),expired=mode.startsWith('expired')
    await reader.DBHelper.insertArticleIfAbsent({...paper,doi:''},'feed')
    await (await legacyNativeRead(t,old,1,350))(reader)
    if(expired){
      reader.db.exec('update rss_articles set dateAdded=1 where id=2')
      await reader.DBHelper.cleanupAllExpiredArticles()
    }
    const corrected=await legacyNativeRead(t,paper,0,150)
    if(mode.endsWith('before'))await corrected(reader)
    await reader.DBHelper.insertArticleIfAbsent(same?old:mode==='wrong link'?{...paper,link:paper.link+'2'}:paper,'feed')
    if(mode.endsWith('after'))await corrected(reader)
    const owner=expired?reader.db.prepare('select doi,readDoiKey from rss_rdf_keys where articleKey=?').get(paper.guid):
      reader.db.prepare('select doi,readDoiKey from rss_articles where id=2').get()
    if(mode==='wrong link'){
      assert.equal(owner.doi,'')
      assert.ok(owner.readDoiKey.endsWith(old.doi))
      continue
    }
    assert.deepEqual(Object.values(owner),[same?old.doi:paper.doi,''],mode)
    const choice=expired?reader.db.prepare('select isRead,readModifiedAt from rss_pending_reads where articleKey=?').get(paper.guid):
      reader.db.prepare('select isRead,readModifiedAt from rss_articles where id=2').get()
    assert.deepEqual(Object.values(choice),same?[1,350]:[0,150],mode)
    await peer.DBHelper.insertArticleIfAbsent({...old,guid:'urn:other'},'feed')
    await relayRssArchive(reader,peer)
    assert.deepEqual(Object.values(peer.db.prepare('select isRead,readModifiedAt from rss_articles where id=2').get()),[1,350],mode)
  }
})

test('RSS exact and normalized GUID evidence survives legacy eviction and unloaded relays',async t=>{
  for(const link of ['http://journal.test/art?id=1','https://journal.test/art?id=1&utm_source=feed']){
    const make=()=>rssRoundTripReplica(t,710,true,50),sender=make(),retired=make(),peer=make(),bridge=make(),legacy=make(),late=make()
    const paper={...rssRdfPaper(sender.RssParser,1),guid:'urn:test:1',guidFromRdf:false,doi:'10.7777/a',link}
    await sender.DBHelper.insertArticleIfAbsent({...paper,doi:''},'feed')
    sender.db.exec('update rss_articles set isRead=0,readModifiedAt=350 where id=2')
    for(const device of [retired,peer,legacy]){
      await device.DBHelper.insertArticleIfAbsent(device===peer?{...paper,guid:'urn:other'}:paper,'feed')
      device.db.exec('update rss_articles set isRead=1,readModifiedAt=150 where id=2')
    }
    retired.db.exec('update rss_articles set dateAdded=1 where id=2')
    await retired.DBHelper.cleanupAllExpiredArticles()
    retired.db.exec("delete from rss_seen_articles where identityKey like char(31)||'rdfprivate:native:%'")
    await relayRssArchive(sender,retired)
    await relayRssArchive(retired,peer)
    await relayRssArchive(sender,bridge)
    const state={feedUrl:'feed',addedKeys:[],removedKeys:[]}
    await bridge.DBHelper.exportReadState(1,state,0)
    assert.ok(!JSON.stringify(state).includes('art?id='))
    // A previous receiver can only recognize its exact URL digest.
    delete state.guidEvidence
    legacy.DBHelper.nativeGuidDigests=(guid,description)=>[require('node:crypto').createHash('sha256')
      .update('\x1fnative:'+guid+'\x1f'+description).digest('hex')]
    await legacy.DBHelper.commitArchiveSubscriptions([],[],[state],new Map(),await bridge.DBHelper.queryRetiredFeeds())
    await relayRssArchive(bridge,late)
    await late.DBHelper.insertArticleIfAbsent({...paper,link:'https://journal.test/art?id=1&utm_source=reader'},'feed')
    for(const device of [peer,legacy,late])assert.deepEqual(Object.values(device.db.prepare(
      'select isRead,readModifiedAt from rss_articles where id=2').get()),[0,350],link)
  }
})

test('RSS stale GUID markers are repaired before first download even without a link',async t=>{
  for(const mode of ['v1','v2','linkless','linkless aged']){
    const make=()=>rssRoundTripReplica(t,710,true,50),reader=make(),peer=make(),b=reader.DBHelper
    const paper={...rssRdfPaper(reader.RssParser,1),guid:'urn:test:1',guidFromRdf:false,
      doi:'10.7777/a',link:mode.startsWith('linkless')?'':'https://journal.test/art?id=1'}
    const stale=mode.startsWith('v')
    reader.db.prepare('insert into rss_pending_reads values(1,?,?,?)').run(paper.guid,stale?1:0,stale?500:350)
    reader.db.prepare('insert into rss_pending_reads values(1,?,?,?)').run('\x1frssdoi:123:10.7777/b',stale?1:0,stale?500:350)
    if(stale){
      await b.markRssArticleSeen(1,'\x1frdfprivate:legacy-guid:'+paper.guid+'\x1f350:0')
      await b.writeMetadataVersion('rssLegacyGuidVersion',Number(mode.slice(1)))
    }
    await b.writeMetadataVersion('databaseMaintenanceVersion',21)
    await b.runVersionedMaintenance()
    if(!stale)await b.markAllReadByFeedId(1)
    await b.insertArticleIfAbsent(stale?paper:{...paper,doi:''},'feed')
    if(mode.endsWith('aged')){
      reader.db.exec('update rss_articles set dateAdded=1 where id=2')
      await b.cleanupAllExpiredArticles()
    }
    await peer.DBHelper.insertArticleIfAbsent(paper,'feed')
    peer.db.exec('update rss_articles set isRead=0,readModifiedAt=150 where id=2')
    await relayRssArchive(reader,peer)
    assert.deepEqual(Object.values(peer.db.prepare('select isRead,readModifiedAt from rss_articles where id=2').get()),[0,150],mode)
  }
})

test('RSS shared retired links discriminate joint proofs before testing uniqueness',async t=>{
  for(const order of ['upgrade','archive']){
    const make=()=>rssRoundTripReplica(t,710,true,50),reader=make(),peer=make(),b=reader.DBHelper
    const paper={...rssRdfPaper(reader.RssParser,1),guid:'urn:test:1',guidFromRdf:false,
      doi:'10.7777/a',link:'https://journal.test/issue'}
    await b.insertArticleIfAbsent({...paper,doi:''},'feed')
    const other={...paper,guid:'urn:test:2',title:'Another article',doi:''}
    other.contentFingerprint=reader.RssParser.generateFingerprint(other.title,other.author,other.publishDate)
    await b.insertArticleIfAbsent(other,'feed')
    reader.db.exec('update rss_articles set isRead=0,readModifiedAt=500,dateAdded=1 where id>=2')
    await b.cleanupAllExpiredArticles()
    const receive=await legacyNativeRead(t,paper,1,350)
    if(order==='upgrade'){
      const bind=b.bindScopedRssGuidUnlocked
      b.bindScopedRssGuidUnlocked=async()=>{}
      await receive(reader)
      b.bindScopedRssGuidUnlocked=bind
    }
    await b.writeMetadataVersion('databaseMaintenanceVersion',21)
    await b.writeMetadataVersion('rssLegacyGuidVersion',2)
    await b.runVersionedMaintenance()
    if(order==='archive')await receive(reader)
    assert.equal(reader.db.prepare('select readDoiKey from rss_rdf_keys where articleKey=?').get('urn:test:2').readDoiKey,'')
    await peer.DBHelper.insertArticleIfAbsent({...paper,guid:'urn:other'},'feed')
    await relayRssArchive(reader,peer)
    assert.deepEqual(Object.values(peer.db.prepare('select isRead,readModifiedAt from rss_articles where id=2').get()),[0,500],order)
  }
})

test('RSS verified native DOI may be corrected a second time without moving the old edit',async t=>{
  for(const mode of ['before','after','expired','wrong title','wrong URL']){
    const make=()=>rssRoundTripReplica(t,710,true,50),reader=make(),peer=make(),b=reader.DBHelper
    const paper={...rssRdfPaper(reader.RssParser,1),guid:'urn:test:1',guidFromRdf:false,
      doi:'10.7777/a',link:'https://journal.test/art?id=1',title:'Aa'}
    paper.contentFingerprint=reader.RssParser.generateFingerprint(paper.title,paper.author,paper.publishDate)
    const old={...paper,doi:'10.7777/b'}
    await b.insertArticleIfAbsent({...paper,doi:''},'feed')
    await (await legacyNativeRead(t,old,1,350))(reader)
    await b.insertArticleIfAbsent(old,'feed')
    if(mode==='expired'||mode==='wrong title'){
      reader.db.exec('update rss_articles set dateAdded=1 where id=2')
      await b.cleanupAllExpiredArticles()
    }
    const receive=await legacyNativeRead(t,paper,0,150)
    if(mode==='before')await receive(reader)
    await b.insertArticleIfAbsent(mode==='wrong title'?{...paper,title:'BB'}:
      mode==='wrong URL'?{...paper,link:paper.link+'2'}:paper,'feed')
    if(mode!=='before')await receive(reader)
    const expired=mode==='expired'||mode==='wrong title'
    const owner=expired?reader.db.prepare('select doi from rss_rdf_keys where articleKey=?').get(paper.guid):
      reader.db.prepare('select doi from rss_articles where id=2').get()
    assert.equal(owner.doi,mode.startsWith('wrong')?old.doi:paper.doi,mode)
    const choice=expired?reader.db.prepare('select isRead,readModifiedAt from rss_pending_reads where articleKey=?').get(paper.guid):
      reader.db.prepare('select isRead,readModifiedAt from rss_articles where id=2').get()
    assert.deepEqual(Object.values(choice),mode.startsWith('wrong')?[1,350]:[0,150],mode)
    await peer.DBHelper.insertArticleIfAbsent({...old,guid:'urn:other'},'feed')
    await relayRssArchive(reader,peer)
    assert.deepEqual(Object.values(peer.db.prepare('select isRead,readModifiedAt from rss_articles where id=2').get()),[1,350],mode)
  }
})

test('RSS unloaded tracking aliases share one clock through bulk reads, upgrade and legacy relays',async t=>{
  for(const mode of ['bulk','upgrade','legacy','forward','exact first','exact later']){
    const make=()=>rssRoundTripReplica(t,710,true,50),a=make(),b=make(),reader=make(),bridge=make(),peer=make()
    const article={...rssRdfPaper(a.RssParser,1),guid:'urn:test:1',guidFromRdf:false,doi:'',link:'https://journal.test/art?id=1'}
    const old={...article,link:article.link+(mode.startsWith('exact')?'&utm_source=reader':'&utm_source=feed')}
    const other={...article,link:article.link+'&utm_source=reader'}
    await a.DBHelper.insertArticleIfAbsent(old,'feed')
    await b.DBHelper.insertArticleIfAbsent(other,'feed')
    a.db.exec('update rss_articles set isRead=0,readModifiedAt=150 where id=2')
    b.db.exec('update rss_articles set isRead=1,readModifiedAt=350 where id=2')
    if(mode.startsWith('exact')){
      const state={feedUrl:'feed',addedKeys:[],removedKeys:[]}
      await a.DBHelper.exportReadState(1,state,0)
      const exact=require('node:crypto').createHash('sha256').update('\x1fguid:'+article.guid).digest('hex')
      state.guidEvidence=state.guidEvidence.filter(k=>k.startsWith(exact+':'))
      const replay=async()=>reader.DBHelper.commitArchiveSubscriptions([],[],[state],new Map(),await a.DBHelper.queryRetiredFeeds())
      if(mode==='exact first')await replay()
      await relayRssArchive(b,reader)
      if(mode==='exact later')await replay()
    }else if(mode==='upgrade'){
      for(const [item,read,stamp] of [[old,0,150],[other,1,350]]){
        const [web,exact]=reader.DBHelper.nativeGuidDigests(item.guid,item.link+reader.DBHelper.rdfRevision(item))
        reader.db.prepare('insert into rss_pending_reads values(1,?,?,?)').run(
          '\x1frssguid:'+web+':'+item.guid+'\x1f'+exact,read,stamp)
      }
      await reader.DBHelper.writeMetadataVersion('databaseMaintenanceVersion',21)
      await reader.DBHelper.writeMetadataVersion('rssLegacyGuidVersion',2)
      await reader.DBHelper.runVersionedMaintenance()
    }else{
      await relayRssArchive(b,reader)
      if(mode==='bulk')await relayRssArchive(a,reader)
    }
    const bulk=mode==='bulk'||mode==='upgrade'||mode.startsWith('exact')
    if(bulk)await reader.DBHelper.markAllReadByFeedId(1)
    await peer.DBHelper.insertArticleIfAbsent({...old,doi:'10.7777/a'},'feed')
    peer.db.prepare('update rss_articles set isRead=0,readModifiedAt=? where id=2').run(bulk?500:120)
    const state={feedUrl:'feed',addedKeys:[],removedKeys:[]}
    await reader.DBHelper.exportReadState(1,state,0)
    if(!bulk)delete state.guidEvidence
    const target=mode==='forward'?bridge:peer
    await target.DBHelper.commitArchiveSubscriptions([],[],[state],new Map(),await reader.DBHelper.queryRetiredFeeds())
    if(mode==='forward')await relayRssArchive(bridge,peer)
    assert.deepEqual(Object.values(peer.db.prepare('select isRead,readModifiedAt from rss_articles where id=2').get()),
      bulk?[0,500]:[1,350],mode)
    assert.equal(reader.db.prepare('select count(*) n from rss_pending_reads').get().n,1)
  }
})

test('RSS upgrade reconciles leftover relay digests with the actual cached or expired article',async t=>{
  for(const mode of ['cached','expired','newer pending','other article']){
    const make=()=>rssRoundTripReplica(t,710,true,50),reader=make(),peer=make(),b=reader.DBHelper
    const paper={...rssRdfPaper(reader.RssParser,1),guid:'urn:test:1',guidFromRdf:false,
      doi:'10.7777/a',link:'https://journal.test/art?id=1&utm_source=feed'}
    const local=mode==='other article'?{...paper,link:'https://journal.test/art?id=2'}:paper
    await b.insertArticleIfAbsent(local,'feed')
    reader.db.exec('update rss_articles set isRead=1,readModifiedAt=350 where id=2')
    if(mode==='expired'){
      reader.db.exec('update rss_articles set dateAdded=1 where id=2')
      await b.cleanupAllExpiredArticles()
    }
    // Older clients consumed the exact key, leaving the normalized
    // duplicate parked under a simple (single digest) scoped key.
    const digest=b.nativeGuidDigests(paper.guid,paper.link+b.rdfRevision(paper))[0]
    const wire='\x1frssguid:'+digest+':'+paper.guid
    reader.db.prepare('insert into rss_pending_reads values(1,?,0,?)').run(wire,mode==='newer pending'?450:150)
    await b.writeMetadataVersion('databaseMaintenanceVersion',21)
    await b.writeMetadataVersion('rssLegacyGuidVersion',3)
    await b.runVersionedMaintenance()
    await b.runVersionedMaintenance()
    assert.equal(reader.db.prepare('select count(*) n from rss_pending_reads where articleKey=?').get(wire).n,
      mode==='other article'?1:0,mode)
    if(mode!=='expired')assert.deepEqual(Object.values(reader.db.prepare(
      'select isRead,readModifiedAt from rss_articles where id=2').get()),mode==='newer pending'?[0,450]:[1,350],mode)
    if(mode==='cached'||mode==='expired'){
      await b.markAllReadByFeedId(1)
      await peer.DBHelper.insertArticleIfAbsent(paper,'feed')
      peer.db.exec('update rss_articles set isRead=0,readModifiedAt=500 where id=2')
      await relayRssArchive(reader,peer)
      assert.deepEqual(Object.values(peer.db.prepare('select isRead,readModifiedAt from rss_articles where id=2').get()),[0,500])
    }
  }
})

test('RSS exact-only replay uses the normalized alias on live and retired readers in either order',async t=>{
  for(const mode of ['live','expired','exact first','expired exact first','other link']){
    const make=()=>rssRoundTripReplica(t,710,true,50),source=make(),reader=make(),peer=make()
    const paper={...rssRdfPaper(reader.RssParser,1),guid:'urn:test:1',guidFromRdf:false,
      doi:'10.7777/a',link:'https://journal.test/art?id=1&utm_source=feed'}
    await source.DBHelper.insertArticleIfAbsent({...paper,doi:''},'feed')
    source.db.exec('update rss_articles set isRead=0,readModifiedAt=350 where id=2')
    const state={feedUrl:'feed',addedKeys:[],removedKeys:[]}
    await source.DBHelper.exportReadState(1,state,0)
    const exact=require('node:crypto').createHash('sha256').update('\x1fguid:'+paper.guid).digest('hex')
    state.guidEvidence=state.guidEvidence.filter(k=>k.startsWith(exact+':'))
    const replay=async()=>reader.DBHelper.commitArchiveSubscriptions([],[],[state],new Map(),await source.DBHelper.queryRetiredFeeds())
    source.db.exec('update rss_articles set isRead=1,readModifiedAt=150 where id=2')
    await reader.DBHelper.insertArticleIfAbsent({...paper,link:mode==='other link'?'https://journal.test/art?id=2':
      'https://journal.test/art?id=1&utm_source=reader'},'feed')
    reader.db.exec('update rss_articles set isRead=1,readModifiedAt=125 where id=2')
    if(mode.startsWith('expired')){
      reader.db.exec('update rss_articles set dateAdded=1 where id=2')
      await reader.DBHelper.cleanupAllExpiredArticles()
    }
    if(mode.endsWith('first'))await replay()
    await relayRssArchive(source,reader)
    if(!mode.endsWith('first'))await replay()
    await peer.DBHelper.insertArticleIfAbsent({...paper,guid:'urn:other'},'feed')
    await relayRssArchive(reader,peer)
    assert.deepEqual(Object.values(peer.db.prepare('select isRead,readModifiedAt from rss_articles where id=2').get()),
      mode==='other link'?[1,125]:[0,350],mode)
  }
})

test('RSS a different live GUID with a colliding fingerprint does not obscure a proven retired owner',async t=>{
  for(const mode of ['same title','hash collision','upgrade']){
    const make=()=>rssRoundTripReplica(t,710,true,50),reader=make(),peer=make(),b=reader.DBHelper
    const paper={...rssRdfPaper(reader.RssParser,1),guid:'urn:test:1',guidFromRdf:false,
      doi:'10.7777/a',link:'https://journal.test/art?id=1',title:'Aa'}
    paper.contentFingerprint=reader.RssParser.generateFingerprint(paper.title,paper.author,paper.publishDate)
    await b.insertArticleIfAbsent({...paper,doi:''},'feed')
    reader.db.exec('update rss_articles set isRead=0,readModifiedAt=350,dateAdded=1 where id=2')
    await b.cleanupAllExpiredArticles()
    const other={...paper,guid:'urn:test:2',doi:'',title:mode==='same title'?'Aa':'BB',link:paper.link+'2'}
    assert.equal(reader.RssParser.generateFingerprint(other.title,other.author,other.publishDate),paper.contentFingerprint)
    assert.ok(await b.insertArticleIfAbsent(other,'feed'))
    const receive=await legacyNativeRead(t,paper,1,150)
    if(mode==='upgrade'){
      const bind=b.bindScopedRssGuidUnlocked
      b.bindScopedRssGuidUnlocked=async()=>{}
      await receive(reader)
      b.bindScopedRssGuidUnlocked=bind
      await b.writeMetadataVersion('databaseMaintenanceVersion',21)
      await b.writeMetadataVersion('rssLegacyGuidVersion',3)
      await b.runVersionedMaintenance()
    }else await receive(reader)
    assert.deepEqual(Object.values(reader.db.prepare('select isRead,readModifiedAt,readDoiKey from rss_articles where guid=?')
      .get(other.guid)),[0,0,''])
    await peer.DBHelper.insertArticleIfAbsent({...paper,guid:'urn:other'},'feed')
    await relayRssArchive(reader,peer)
    assert.deepEqual(Object.values(peer.db.prepare('select isRead,readModifiedAt from rss_articles where id=2').get()),[0,350],mode)
  }
})

test('RSS upgraded linkless legacy reads stay isolated until matching evidence arrives',async t=>{
  for(const mode of ['before upgrade','before download','after download','different article']){
    const related=mode!=='different article'
    const make=()=>rssRoundTripReplica(t,710,true,50),sender=make(),reader=make(),b=reader.DBHelper
    const article={...rssRdfPaper(reader.RssParser,1),guid:'urn:test:1',guidFromRdf:false,doi:'',link:''}
    await sender.DBHelper.insertArticleIfAbsent({...article,title:related?article.title:'Unrelated'},'feed')
    sender.db.exec('update rss_articles set isRead=1,readModifiedAt=350 where id=2')
    await b.commitArchiveSubscriptions([],[],[{feedUrl:'feed',addedKeys:[article.guid],removedKeys:[],addedAt:[350]}],
      new Map(),await sender.DBHelper.queryRetiredFeeds())
    if(mode==='before upgrade')await relayRssArchive(sender,reader)
    await b.writeMetadataVersion('databaseMaintenanceVersion',21)
    await b.runVersionedMaintenance()
    if(mode==='before download')await relayRssArchive(sender,reader)
    await b.insertArticleIfAbsent(article,'feed')
    if(!mode.startsWith('before')){
      assert.equal(reader.db.prepare('select isRead from rss_articles where id=2').get().isRead,0)
      await relayRssArchive(sender,reader)
    }
    assert.equal(reader.db.prepare('select isRead from rss_articles where id=2').get().isRead,related?1:0)
    assert.equal(reader.db.prepare('select count(*) n from rss_pending_reads where articleKey=?').get(
      '\x1frdfprivate:legacy-guid:'+article.guid).n,related?0:1)
  }
})

test('RSS exact native publisher correction does not require a previous peer sync',async t=>{
  for(const mode of ['live','expired','archive before','different URL','different title']){
    const make=()=>rssRoundTripReplica(t,710,true,50),reader=make(),peer=make(),b=reader.DBHelper
    const paper={...rssRdfPaper(reader.RssParser,1),guid:'urn:test:1',guidFromRdf:false,
      doi:'10.7777/a',link:'https://journal.test/art?id=1',title:'Aa'}
    paper.contentFingerprint=reader.RssParser.generateFingerprint(paper.title,paper.author,paper.publishDate)
    const old={...paper,doi:'10.7777/b'}
    await b.insertArticleIfAbsent(old,'feed')
    reader.db.exec('update rss_articles set isRead=1,readModifiedAt=150 where id=2')
    if(mode==='expired'){
      reader.db.exec('update rss_articles set dateAdded=1 where id=2')
      await b.cleanupAllExpiredArticles()
    }
    const receive=await legacyNativeRead(t,paper,0,350)
    if(mode==='archive before')await receive(reader)
    await b.insertArticleIfAbsent(mode==='different URL'?{...paper,link:paper.link+'2'}:
      mode==='different title'?{...paper,title:'BB'}:paper,'feed')
    if(mode!=='archive before')await receive(reader)
    const doi=mode==='expired'?reader.db.prepare('select doi from rss_rdf_keys where articleKey=?').get(paper.guid).doi:
      reader.db.prepare('select doi from rss_articles where id=2').get().doi
    assert.equal(doi,mode.startsWith('different')?old.doi:paper.doi,mode)
    await peer.DBHelper.insertArticleIfAbsent({...old,guid:'urn:other'},'feed')
    await relayRssArchive(reader,peer)
    assert.deepEqual(Object.values(peer.db.prepare('select isRead,readModifiedAt from rss_articles where id=2').get()),[1,150])
  }
})

test('RSS old joint GUID and citation proof identifies a DOI before publisher confirmation',async t=>{
  const sender=rssRoundTripReplica(t,710,true,50)
  const first={...rssRdfPaper(sender.RssParser,1),guid:'urn:test:1',guidFromRdf:false,
    doi:'10.7777/a',link:'https://journal.test/art?id=1'}
  await sender.DBHelper.insertArticleIfAbsent(first,'feed')
  sender.db.exec('update rss_articles set isRead=1,readModifiedAt=350 where id=2')
  const state={feedUrl:'feed',addedKeys:[],removedKeys:[]}
  await sender.DBHelper.exportReadState(1,state,0)
  const doi='\x1frssdoi:'+first.contentFingerprint+':'+first.doi
  state.addedKeys=state.addedKeys.filter(k=>k!==sender.DBHelper.rssGuidProof(first.guid,doi))
  state.addedAt=state.addedKeys.map(()=>350)
  assert.equal(state.addedKeys.length,3)
  for(const late of [false,true])for(const override of [{},{guid:'urn:test:other'},{link:first.link+'2'}]){
    const reader=rssRoundTripReplica(t,710,true,50),article={...first,doi:'',...override}
    if(!late)await reader.DBHelper.insertArticleIfAbsent(article,'feed')
    await reader.DBHelper.commitArchiveSubscriptions([],[],[state],new Map(),await sender.DBHelper.queryRetiredFeeds())
    if(late)await reader.DBHelper.insertArticleIfAbsent(article,'feed')
    assert.deepEqual(Object.values(reader.db.prepare('select isRead,readModifiedAt,doi from rss_articles where id=2').get()),
      Object.keys(override).length?[0,0,'']:[1,350,''])
  }
  const conflict=rssRoundTripReplica(t,710,true,50)
  const other='\x1frssdoi:'+first.contentFingerprint+':10.7777/b'
  state.addedKeys.push(other,sender.DBHelper.rssGuidProof(first.guid,other))
  state.addedAt.push(350,350)
  await conflict.DBHelper.commitArchiveSubscriptions([],[],[state],new Map(),await sender.DBHelper.queryRetiredFeeds())
  await conflict.DBHelper.insertArticleIfAbsent({...first,doi:''},'feed')
  assert.deepEqual(Object.values(conflict.db.prepare(
    'select isRead,readModifiedAt,readDoiKey from rss_articles where id=2').get()),[0,0,''])
})

test('RSS expired native GUID retains DOI-less edits without a link or after verification',async t=>{
  for(const link of ['','https://journal.test/art?id=1']){
    const make=()=>rssRoundTripReplica(t,710,true,50),sender=make(),reader=make(),peer=make()
    const first={...rssRdfPaper(sender.RssParser,1),guid:'urn:test:1',guidFromRdf:false,doi:'',link}
    const published={...first,doi:'10.7777/a'}
    await sender.DBHelper.insertArticleIfAbsent(first,'feed')
    sender.db.exec('update rss_articles set isRead=0,readModifiedAt=350 where id=2')
    for(const x of [reader,peer]){
      await x.DBHelper.insertArticleIfAbsent(published,'feed')
      x.db.exec('update rss_articles set isRead=1,readModifiedAt=150 where id=2')
    }
    if(link)await relayRssArchive(peer,reader)
    reader.db.exec('update rss_articles set dateAdded=1 where id=2')
    await reader.DBHelper.cleanupAllExpiredArticles()
    await relayRssArchive(sender,reader)
    assert.deepEqual(reader.db.prepare('select articleKey,isRead,readModifiedAt from rss_pending_reads').all()
      .map(row=>Object.values(row)),[[first.guid,0,350]])
    await relayRssArchive(reader,peer)
    assert.deepEqual(Object.values(peer.db.prepare('select isRead,readModifiedAt from rss_articles where id=2').get()),[0,350])
  }
})

test('RSS native GUID tolerates tracking and scheme changes while retaining publication parameters',async t=>{
  for(const mode of ['live','expired sender','download later','expired reader']){
    const make=()=>rssRoundTripReplica(t,710,true,50),sender=make()
    const first={...rssRdfPaper(sender.RssParser,1),guid:'urn:test:1',guidFromRdf:false,doi:'',
      link:'http://journal.test/art?id=1&utm_source=feed#v2'}
    await sender.DBHelper.insertArticleIfAbsent(first,'feed')
    sender.db.exec('update rss_articles set isRead=1,readModifiedAt=350 where id=2')
    if(mode==='expired sender'){
      sender.db.exec('update rss_articles set dateAdded=1 where id=2')
      await sender.DBHelper.cleanupAllExpiredArticles()
    }
    if(mode==='live'){
      const state={feedUrl:'feed',addedKeys:[],removedKeys:[]}
      await sender.DBHelper.exportReadState(1,state,0)
      const digest=s=>require('node:crypto').createHash('sha256').update(s).digest('hex')
      const old=digest('\x1fguid:'+first.guid)+':'+digest('\x1fnative:'+first.guid+'\x1f'+first.link+
        '\x1f'+first.title+'\x1f'+first.author+'\x1f'+first.publishDate)
      assert.ok(state.guidEvidence.includes(old))
      assert.ok(!JSON.stringify(state).includes('utm_source'))
      const legacy=make()
      await legacy.DBHelper.commitArchiveSubscriptions([],[],[{...state,guidEvidence:[old]}],
        new Map(),await sender.DBHelper.queryRetiredFeeds())
      await legacy.DBHelper.insertArticleIfAbsent(first,'feed')
      assert.deepEqual(Object.values(legacy.db.prepare('select isRead,readModifiedAt from rss_articles where id=2').get()),[1,350])
    }
    for(const id of [1,2]){
      const reader=make(),local={...first,doi:'10.7777/a',link:'https://journal.test/art?utm_source=reader&id='+id+'#v2'}
      if(mode!=='download later')await reader.DBHelper.insertArticleIfAbsent(local,'feed')
      if(mode==='expired reader'){
        reader.db.exec('update rss_articles set dateAdded=1 where id=2')
        await reader.DBHelper.cleanupAllExpiredArticles()
      }
      await relayRssArchive(sender,reader)
      if(mode==='download later')await reader.DBHelper.insertArticleIfAbsent(local,'feed')
      if(mode==='expired reader')assert.equal(reader.db.prepare(
        'select count(*) n from rss_pending_reads where articleKey=? and isRead=1 and readModifiedAt=350').get(first.guid).n,id===1?1:0)
      else assert.deepEqual(Object.values(reader.db.prepare('select isRead,readModifiedAt from rss_articles where id=2').get()),
        id===1?[1,350]:[0,0],mode)
    }
  }
})

test('RSS mixed bulk with a GUID-less DOI preserves an independent native GUID read',async t=>{
  const sender=rssRoundTripReplica(t,710,true,50),receiver=rssRoundTripReplica(t,710,true,50)
  const first={...rssRdfPaper(sender.RssParser,1),guid:'urn:test:1',guidFromRdf:false,doi:'',link:'https://journal.test/art?id=1'}
  const other={...first,guid:'',doi:'10.7777/b',title:'Another article',link:'https://journal.test/art?id=2'}
  other.contentFingerprint=sender.RssParser.generateFingerprint(other.title,other.author,other.publishDate)
  for(const x of [sender,receiver]){
    await x.DBHelper.insertArticleIfAbsent(x===sender?first:{...first,doi:'10.7777/a'},'feed')
    await x.DBHelper.insertArticleIfAbsent(other,'feed')
  }
  await sender.DBHelper.markAllReadByFeedId(1)
  await relayRssArchive(sender,receiver)
  const choices=x=>x.db.prepare('select isRead,readModifiedAt from rss_articles where id>=2 order by id').all()
  assert.deepEqual(choices(receiver),choices(sender))
  assert.ok(choices(receiver).every(r=>r.isRead===1&&r.readModifiedAt>0))
})

test('RSS a mixed bulk read preserves separate bare GUID and paired DOI edits at the same clock',async t=>{
  const sender=rssRoundTripReplica(t,710,true,50),receiver=rssRoundTripReplica(t,710,true,50)
  const first={...rssRdfPaper(sender.RssParser,1),guid:'urn:test:1',guidFromRdf:false,doi:'',link:'https://journal.test/art?id=1'}
  const other={...first,guid:'urn:test:2',doi:'10.7777/b',title:'Another article',link:'https://journal.test/art?id=2'}
  other.contentFingerprint=sender.RssParser.generateFingerprint(other.title,other.author,other.publishDate)
  for(const x of [sender,receiver]){
    await x.DBHelper.insertArticleIfAbsent(x===sender?first:{...first,doi:'10.7777/a'},'feed')
    await x.DBHelper.insertArticleIfAbsent(other,'feed')
  }
  sender.db.exec('update rss_articles set isRead=1,readModifiedAt=250 where id>=2')
  await relayRssArchive(sender,receiver)
  assert.deepEqual(receiver.db.prepare('select isRead,readModifiedAt from rss_articles where id>=2 order by id').all()
    .map(row=>Object.values(row)),[[1,250],[1,250]])
})

test('RSS citation edits keep one clock only when the same GUID and DOI are proven',async t=>{
  for(const mode of ['title','author','date','expired','archive first','other GUID','other DOI','URL DOI']){
    const make=()=>rssRoundTripReplica(t,710,true,50),source=make(),owner=make(),peer=make()
    const paper={...rssRdfPaper(source.RssParser,1),guid:'',guidFromRdf:false,doi:'10.7777/a',link:'https://journal.test/art?id=1'}
    const native={...paper,guid:'urn:test:1',doi:''}
    const revised={...paper,guid:native.guid}
    if(mode==='author')revised.author+=' Coauthor'
    else if(mode==='date')revised.publishDate='2026-03-04'
    else revised.title+=' revised'
    if(mode==='other GUID')revised.guid+='2'
    if(mode==='other DOI')revised.doi='10.7777/b'
    if(mode==='URL DOI')revised.doi='https://doi.org/10.7777/A'
    revised.contentFingerprint=source.RssParser.generateFingerprint(revised.title,revised.author,revised.publishDate)
    await source.DBHelper.insertArticleIfAbsent(paper,'feed')
    source.db.exec('update rss_articles set isRead=1,readModifiedAt=150 where id=2')
    await relayRssArchive(source,owner)
    await owner.DBHelper.insertArticleIfAbsent(native,'feed')
    await owner.DBHelper.insertArticleIfAbsent({...native,doi:paper.doi},'feed')
    if(mode==='expired'){
      owner.db.exec('update rss_articles set dateAdded=1 where id=2')
      await owner.DBHelper.cleanupAllExpiredArticles()
    }
    if(mode==='archive first')await relayRssArchive(owner,peer)
    await peer.DBHelper.insertArticleIfAbsent(revised,'feed')
    if(mode!=='archive first')await relayRssArchive(owner,peer)
    const valid=!mode.startsWith('other')
    assert.deepEqual(Object.values(peer.db.prepare('select isRead,readModifiedAt from rss_articles where id=2').get()),
      valid?[1,150]:[0,0],mode)
    peer.db.exec('update rss_articles set isRead=0,readModifiedAt=350 where id=2')
    await relayRssArchive(peer,owner)
    await relayRssArchive(owner,source)
    assert.deepEqual(Object.values(source.db.prepare('select isRead,readModifiedAt from rss_articles where id=2').get()),
      valid?[0,350]:[1,150],mode)
  }
})

test('RSS revised titles recognize canonical DOI spellings, linked choices and live RDF aliases',async t=>{
  for(const mode of ['spaced DOI','DOI URL','expired DOI URL','linked','expired linked','RDF alias','expired RDF alias']){
    const make=()=>rssRoundTripReplica(t,710,true,50),owner=make(),peer=make(),bridge=make(),source=make()
    const first=rssRdfPaper(owner.RssParser,1),revised={...first,title:first.title+' revised'}
    revised.contentFingerprint=owner.RssParser.generateFingerprint(revised.title,revised.author,revised.publishDate)
    if(mode.includes('linked')){
      const native={...first,guidFromRdf:false,doi:''}
      await source.DBHelper.insertArticleIfAbsent({...first,guid:'',guidFromRdf:false},'feed')
      source.db.exec('update rss_articles set isRead=1,readModifiedAt=150 where id=2')
      await relayRssArchive(source,bridge)
      await bridge.DBHelper.insertArticleIfAbsent(native,'feed')
      await bridge.DBHelper.insertArticleIfAbsent({...native,doi:first.doi},'feed')
      await owner.DBHelper.insertArticleIfAbsent(native,'feed')
      await relayRssArchive(bridge,owner)
      assert.equal(owner.db.prepare('select readDoiKey from rss_articles where id=2').get().readDoiKey,
        '\x1frssdoi:'+first.contentFingerprint+':'+first.doi)
    }else{
      const doi=mode.includes('URL')?'doi: https://doi.org/'+first.doi.toUpperCase():
        mode==='spaced DOI'?'doi:   '+first.doi:first.doi
      await owner.DBHelper.insertArticleIfAbsent({...first,doi},'feed')
      if(mode.includes('alias'))await owner.DBHelper.insertArticleIfAbsent({...first,guid:first.guid.replace('http:','https:')},'feed')
      owner.db.exec('update rss_articles set isRead=1,readModifiedAt=150 where id=2')
    }
    if(mode.startsWith('expired')){
      owner.db.exec('update rss_articles set dateAdded=1 where id=2')
      await owner.DBHelper.cleanupAllExpiredArticles()
    }
    await peer.DBHelper.insertArticleIfAbsent(revised,'feed')
    peer.db.exec('update rss_articles set isRead=0,readModifiedAt=350 where id=2')
    await relayRssArchive(peer,owner)
    const rows=mode.startsWith('expired')?owner.db.prepare('select isRead,readModifiedAt from rss_pending_reads').all():
      owner.db.prepare('select isRead,readModifiedAt from rss_articles where id=2').all()
    assert.ok(rows.length&&rows.every(r=>r.isRead===0&&r.readModifiedAt===350),mode)
  }
})

test('RSS native GUID witnesses confirm a corrected DOI only for the exact paper',async t=>{
  for(const mode of ['local','remote','archive first','expired owner','expired sender','aged sender','wrong link','wrong GUID','wrong title','v20']){
    const make=()=>rssRoundTripReplica(t,710,true,50),owner=make(),peer=make(),other=make()
    const paper={...rssRdfPaper(owner.RssParser,1),guid:'urn:test:1',guidFromRdf:false,doi:'',title:'Aa',
      link:'https://journal.test/art?id=1'}
    paper.contentFingerprint=owner.RssParser.generateFingerprint(paper.title,paper.author,paper.publishDate)
    const latest={...paper,doi:'10.7777/b'},actual={...latest}
    if(mode==='wrong link')actual.link+='2'
    if(mode==='wrong GUID')actual.guid+='2'
    if(mode==='wrong title'){
      actual.title='BB'
      assert.equal(owner.RssParser.generateFingerprint(actual.title,actual.author,actual.publishDate),paper.contentFingerprint)
    }
    await owner.DBHelper.insertArticleIfAbsent(paper,'feed')
    await owner.DBHelper.insertArticleIfAbsent({...paper,doi:'10.7777/a'},'feed')
    owner.db.exec('update rss_articles set isRead=0,readModifiedAt=250 where id=2')
    await peer.DBHelper.insertArticleIfAbsent(actual,'feed')
    const stamp=mode==='remote'?350:150
    peer.db.prepare('update rss_articles set isRead=1,readModifiedAt=? where id=2').run(stamp)
    if(mode==='expired sender'||mode==='aged sender'){
      peer.db.exec('update rss_articles set dateAdded=1 where id=2')
      await peer.DBHelper.cleanupAllExpiredArticles()
      if(mode==='aged sender'){
        peer.db.exec('update rss_seen_articles set lastSeenAt=1,retainedAt=1')
        await peer.DBHelper.insertArticleIfAbsent(actual,'feed')
        await peer.DBHelper.cleanupAllExpiredArticles()
      }
    }
    if(mode==='archive first')await relayRssArchive(peer,owner)
    await owner.DBHelper.insertArticleIfAbsent(latest,'feed')
    if(mode==='expired owner'){
      owner.db.exec('update rss_articles set dateAdded=1 where id=2')
      await owner.DBHelper.cleanupAllExpiredArticles()
    }
    if(mode==='v20'){
      owner.db.exec("delete from rss_seen_articles where identityKey like char(31)||'rdfprivate:held:%'")
      await owner.DBHelper.writeMetadataVersion('databaseMaintenanceVersion',20)
      await owner.DBHelper.runVersionedMaintenance()
    }
    if(mode!=='archive first')await relayRssArchive(peer,owner)
    const row=mode==='expired owner'?owner.db.prepare('select doi from rss_rdf_keys where articleKey=?').get(paper.guid):
      owner.db.prepare('select doi from rss_articles where id=2').get()
    const matches=!mode.startsWith('wrong')
    assert.equal(row.doi,matches?latest.doi:'',mode)
    await other.DBHelper.insertArticleIfAbsent({...latest,guid:''},'feed')
    await relayRssArchive(owner,other)
    assert.deepEqual(Object.values(other.db.prepare('select isRead,readModifiedAt from rss_articles where id=2').get()),
      matches&&stamp===150?[0,250]:[1,stamp],mode)
    // The native-specific proof alone cannot give a DOI-less, GUID-less
    // paper ownership of the same citation.
    const bare=make()
    await bare.DBHelper.insertArticleIfAbsent({...actual,guid:'',doi:''},'feed')
    await relayRssArchive(peer,bare)
    assert.equal(bare.db.prepare('select isRead from rss_articles where id=2').get().isRead,0,mode)
  }
})

test('RSS publisher corrections outlive the 180-day prune and v21 partial histories',async t=>{
  const now=Date.now
  t.after(()=>{Date.now=now})
  for(const mode of ['live','refreshed','expired','v21 missing replacement','v21 no observations','v20']){
    let time=now()
    Date.now=()=>time
    const make=()=>rssRoundTripReplica(t,710,true,50),owner=make(),old=make(),bridge=make(),next=make()
    const first={...rssRdfPaper(owner.RssParser,1),guid:'',guidFromRdf:false,doi:'10.7777/a',link:'https://journal.test/art?id=1'}
    const native={...first,guid:'urn:test:1',doi:''},current={...first,doi:'10.7777/b'}
    const previous={...native,doi:first.doi},latest={...native,doi:current.doi}
    owner.db.exec('update rss_feeds set readRetentionDays=365,unreadRetentionDays=365')
    for(const [x,p] of [[old,first],[next,current]]){
      await x.DBHelper.insertArticleIfAbsent(p,'feed')
      x.db.exec('update rss_articles set isRead=1,readModifiedAt=150 where id=2')
    }
    await relayRssArchive(old,bridge)
    await bridge.DBHelper.insertArticleIfAbsent(native,'feed')
    await bridge.DBHelper.insertArticleIfAbsent(previous,'feed')
    await owner.DBHelper.insertArticleIfAbsent(native,'feed')
    owner.db.exec('update rss_articles set isRead=0,readModifiedAt=250 where id=2')
    await owner.DBHelper.insertArticleIfAbsent(previous,'feed')
    await owner.DBHelper.insertArticleIfAbsent(latest,'feed')
    await relayRssArchive(old,owner)
    if(mode==='v20'){
      owner.db.exec("delete from rss_seen_articles where identityKey like char(31)||'rdfprivate:held:%'")
      await owner.DBHelper.writeMetadataVersion('databaseMaintenanceVersion',20)
      await owner.DBHelper.runVersionedMaintenance()
    }
    time+=181*86400000
    if(mode==='refreshed')await owner.DBHelper.insertArticleIfAbsent(latest,'feed')
    if(mode==='expired')owner.db.exec('update rss_articles set dateAdded=1 where id=2')
    await owner.DBHelper.cleanupAllExpiredArticles()
    if(mode.startsWith('v21')){
      await owner.DBHelper.writeMetadataVersion('databaseMaintenanceVersion',21)
      owner.db.exec("delete from rss_seen_articles where identityKey like char(31)||'rdfprivate:replaced:%'")
      if(mode==='v21 no observations')owner.db.exec("delete from rss_seen_articles where identityKey like char(31)||'rdfprivate:published:%'")
      await owner.DBHelper.runVersionedMaintenance()
    }
    await relayRssArchive(bridge,owner)
    await relayRssArchive(owner,old)
    assert.deepEqual(Object.values(old.db.prepare('select isRead,readModifiedAt from rss_articles where id=2').get()),[1,150],mode)
    if(mode==='v21 no observations')await owner.DBHelper.insertArticleIfAbsent(latest,'feed')
    await relayRssArchive(next,owner)
    await relayRssArchive(owner,next)
    assert.deepEqual(Object.values(next.db.prepare('select isRead,readModifiedAt from rss_articles where id=2').get()),[0,250],mode)
  }
})

test('RSS GUID-only promotion keeps the read DOI after eviction and v17 upgrade',async t=>{
  for(const mode of ['current','v17','publisher agrees','publisher disagrees']){
    const a=rssRoundTripReplica(t,710,true,50),b=rssRoundTripReplica(t,710,true,50)
    const plain={...rssRdfPaper(a.RssParser,1),guid:'',guidFromRdf:false,doi:'',link:'https://journal.test/art?id=1'}
    const paper={...plain,doi:'10.7777/a'},promoted={...plain,guid:'https://journal.test/item',guidFromRdf:true}
    await a.DBHelper.insertArticleIfAbsent(paper,'feed')
    await b.DBHelper.insertArticleIfAbsent(plain,'feed')
    await a.DBHelper.updateArticleReadStatus(2,true)
    await relayRssArchive(a,b)
    await b.DBHelper.insertArticleIfAbsent(promoted,'feed')
    await b.DBHelper.updateArticleReadStatus(2,false)
    const before={feedUrl:'feed',addedKeys:[],removedKeys:[]}
    await b.DBHelper.exportReadState(1,before,0)
    b.db.exec('update rss_articles set dateAdded=1 where id=2')
    await b.DBHelper.cleanupAllExpiredArticles()
    if(mode==='v17'){
      b.db.exec('alter table rss_rdf_keys drop column readDoiKey;create table if not exists websites(id integer);'+
        'create table if not exists collections(id integer)')
      await b.DBHelper.writeMetadataVersion('databaseMaintenanceVersion',17)
      await b.DBHelper.migrateFeedColumns()
      await b.DBHelper.runVersionedMaintenance()
    }
    if(mode.startsWith('publisher'))await b.DBHelper.insertArticleIfAbsent({...promoted,
      doi:mode==='publisher agrees'?paper.doi:'10.7777/b'},'feed')
    const after={feedUrl:'feed',addedKeys:[],removedKeys:[]}
    await b.DBHelper.exportReadState(1,after,0)
    if(mode==='publisher disagrees'){
      assert.equal(after.removedKeys.includes(promoted.guid),false)
      assert.ok(after.removedKeys.includes('\x1frssdoi:'+paper.contentFingerprint+':'+paper.doi))
    }else assert.deepEqual(after,before,mode)
    await relayRssArchive(b,a)
    assert.equal(a.db.prepare('select isRead from rss_articles where id=2').get().isRead,0,mode)
    await a.DBHelper.updateArticleReadStatus(2,true)
    await relayRssArchive(a,b)
    assert.deepEqual(b.db.prepare('select isRead from rss_pending_reads').all().map(row=>row.isRead),[1])
  }
})

test('RSS v15 parked companions and v16 linked reads migrate without another source sync',async t=>{
  for(const version of [15,16]){
    const a=rssRoundTripReplica(t,210,true,50),b=rssRoundTripReplica(t,210,true,50)
    const plain={...rssRdfPaper(a.RssParser,1),guid:'',guidFromRdf:false,doi:'',link:'https://journal.test/art?id=1'}
    const paper={...plain,doi:'10.7777/a'}
    await a.DBHelper.insertArticleIfAbsent(paper,'feed')
    await b.DBHelper.insertArticleIfAbsent(plain,'feed')
    a.db.exec('update rss_articles set isRead=1,readModifiedAt=150 where id=2')
    const state={feedUrl:'feed',addedKeys:[],removedKeys:[]}
    await a.DBHelper.exportReadState(1,state,0)
    if(version===15){
      for(const key of state.addedKeys)b.db.prepare('insert into rss_pending_reads values(1,?,1,150)').run(key)
    }else{
      await relayRssArchive(a,b)
      // v16 applied the DOI choice via the paired link and kept that marker.
      await b.DBHelper.markRssArticleSeen(1,'\x1frssread:'+plain.contentFingerprint+':'+plain.link)
    }
    b.db.exec('drop trigger rss_apply_pending_read_v2;drop trigger rss_apply_promoted_guid;'+
      'alter table rss_articles drop column readDoiKey;create table if not exists websites(id integer);'+
      'create table if not exists collections(id integer)')
    await b.DBHelper.writeMetadataVersion('databaseMaintenanceVersion',version)
    await b.DBHelper.migrateFeedColumns()
    await b.DBHelper.runVersionedMaintenance()
    await b.DBHelper.runVersionedMaintenance()
    assert.deepEqual(Object.values(b.db.prepare('select doi,isRead,readModifiedAt,readDoiKey from rss_articles where id=2').get()),
      ['',1,150,state.addedKeys[0]],version)
    assert.equal(b.db.prepare('select count(*) n from rss_pending_reads').get().n,0)
    const after={feedUrl:'feed',addedKeys:[],removedKeys:[]}
    await b.DBHelper.exportReadState(1,after,0)
    assert.deepEqual(after,state,version)
  }
})

test('RSS v16 hidden and evicted link choices cannot relay a read across conflicting DOIs',async t=>{
  for(const mode of ['deferred','evicted','deferred evicted']){
    const a=rssRoundTripReplica(t,710,true,50),b=rssRoundTripReplica(t,710,true,50),
      c=rssRoundTripReplica(t,710,true,50),stale=rssRoundTripReplica(t,650,false,50)
    const plain={...rssRdfPaper(a.RssParser,1),guid:'',guidFromRdf:false,doi:'',link:'https://journal.test/art?id=1'}
    const paper={...plain,doi:'10.7777/a'},other={...plain,doi:'10.7777/b'}
    const local='\x1frssread:'+plain.contentFingerprint+':'+plain.link
    await a.DBHelper.insertArticleIfAbsent(paper,'feed')
    await b.DBHelper.insertArticleIfAbsent(plain,'feed')
    await c.DBHelper.insertArticleIfAbsent(other,'feed')
    a.db.exec('update rss_articles set isRead=1,readModifiedAt=150 where id=2')
    await relayRssArchive(a,b)
    // v16 had a link-scoped read and a separate proof; no readDoiKey.
    b.db.exec("update rss_articles set readDoiKey='' where id=2")
    await b.DBHelper.markRssArticleSeen(1,local)
    if(mode.includes('deferred'))await relayRssArchive(stale,b)
    if(mode.includes('evicted')){
      b.db.exec('update rss_articles set dateAdded=1 where id=2')
      await b.DBHelper.cleanupAllExpiredArticles()
    }
    await b.DBHelper.writeMetadataVersion('databaseMaintenanceVersion',16)
    await b.DBHelper.runVersionedMaintenance()
    if(mode.includes('deferred')){
      await stale.DBHelper.repairSurvivingFeedsUnlocked()
      await relayRssArchive(stale,b)
    }
    await relayRssArchive(b,c)
    assert.equal(c.db.prepare('select isRead from rss_articles where id=2').get().isRead,0,mode)
    if(mode.includes('evicted')){
      const saved=b.db.prepare('select articleKey,readModifiedAt from rss_pending_reads').get()
      assert.match(saved.articleKey,/^\x1frdfprivate:/)
      assert.equal(saved.readModifiedAt,150)
      for(const foreign of [other,{...plain,author:'Different author'}]){
        await b.DBHelper.insertArticleIfAbsent(foreign,'feed')
        assert.deepEqual(b.db.prepare('select articleKey,readModifiedAt from rss_pending_reads').get(),saved)
      }
      await b.DBHelper.insertArticleIfAbsent(plain,'feed')
    }
    const state={feedUrl:'feed',addedKeys:[],removedKeys:[]}
    await b.DBHelper.exportReadState(1,state,0)
    assert.ok(state.addedKeys.includes('\x1frssdoi:'+paper.contentFingerprint+':'+paper.doi),mode)
    await relayRssArchive(b,c)
    assert.equal(c.db.prepare('select isRead from rss_articles where id=2').get().isRead,0,mode)
  }
})

test('RSS alternate DOI spelling and malformed DOI use keys the receiver can consume',async t=>{
  for(const doi of ['https://doi.org/10.7777/A','doi: 10.7777/a','HTTP://DX.DOI.ORG/10.7777/a',
    'doi: https://doi.org/10.7777/a',
    '10.7777x/a','10.1234567890/a','10.7777/a\tb','10.7777/a\u00a0b','10.7777/a?x=1']){
    const a=rssRoundTripReplica(t,210,true,50),peer=rssRoundTripReplica(t,210,true,50)
    const valid=!doi.startsWith('10.')
    const paper={...rssRdfPaper(a.RssParser,1),guid:'',guidFromRdf:false,link:'https://journal.test/art?id=1',doi}
    await a.DBHelper.insertArticleIfAbsent(paper,'feed')
    await peer.DBHelper.insertArticleIfAbsent({...paper,doi:valid?'10.7777/a':doi},'feed')
    a.db.exec('update rss_articles set isRead=1,readModifiedAt=150 where id=2')
    const state={feedUrl:'feed',addedKeys:[],removedKeys:[]}
    await a.DBHelper.exportReadState(1,state,0)
    if(valid){
      assert.equal(state.addedKeys[0],'\x1frssdoi:'+paper.contentFingerprint+':10.7777/a')
      assert.match(state.addedKeys[1],/^\x1frssproof:[a-f0-9]{64}:/)
      if(doi.startsWith('doi: https:')){
        const late=rssRoundTripReplica(t,210,true,50)
        await relayRssArchive(a,late)
        await late.DBHelper.insertArticleIfAbsent(paper,'feed')
        assert.equal(late.db.prepare('select isRead from rss_articles where id=2').get().isRead,1)
      }
    }else{
      assert.equal(state.addedKeys.length,1)
      assert.match(state.addedKeys[0],/^\x1frssopaque:-?\d+:[a-f0-9]{64}$/)
      const foreign=rssRoundTripReplica(t,210,true,50),late=rssRoundTripReplica(t,210,true,50)
      await foreign.DBHelper.insertArticleIfAbsent({...paper,doi:'10.7777/foreign'},'feed')
      await relayRssArchive(a,foreign)
      assert.equal(foreign.db.prepare('select isRead from rss_articles where id=2').get().isRead,0,doi)
      await relayRssArchive(a,late)
      await late.DBHelper.insertArticleIfAbsent(paper,'feed')
      assert.equal(late.db.prepare('select isRead from rss_articles where id=2').get().isRead,1,doi)
    }
    assert.doesNotMatch(state.addedKeys.join(','),/[?#@]/)
    await relayRssArchive(a,peer)
    assert.equal(peer.db.prepare('select isRead from rss_articles where id=2').get().isRead,1,doi)
    await peer.DBHelper.updateArticleReadStatus(2,false)
    await relayRssArchive(peer,a)
    assert.equal(a.db.prepare('select isRead from rss_articles where id=2').get().isRead,0,doi)
    if(valid){
      const expired=rssRoundTripReplica(t,210,true,50)
      const guid='https://journal.test/art/1'
      await expired.DBHelper.insertArticleIfAbsent({...paper,guid,guidFromRdf:true},'feed')
      expired.db.exec('update rss_articles set dateAdded=1 where id=2')
      await expired.DBHelper.cleanupAllExpiredArticles()
      await relayRssArchive(peer,expired)
      assert.deepEqual(expired.db.prepare('select articleKey from rss_pending_reads').all().map(row=>row.articleKey),[guid],doi)
    }
  }
})

test('RSS opaque DOI keys stay scoped without a link and expire with their own seen marker',async t=>{
  for(const link of ['','https://journal.test/art?id=1']){
    const a=rssRoundTripReplica(t,210,true,50),same=rssRoundTripReplica(t,210,true,50),other=rssRoundTripReplica(t,210,true,50)
    const paper={...rssRdfPaper(a.RssParser,1),guid:'',guidFromRdf:false,link,doi:'10.7777x/a'}
    await a.DBHelper.insertArticleIfAbsent(paper,'feed')
    await other.DBHelper.insertArticleIfAbsent({...paper,doi:'10.7777/foreign'},'feed')
    await a.DBHelper.updateArticleReadStatus(2,true)
    a.db.exec('update rss_articles set dateAdded=1 where id=2')
    await a.DBHelper.cleanupAllExpiredArticles()
    await relayRssArchive(a,same)
    await same.DBHelper.insertArticleIfAbsent(paper,'feed')
    await relayRssArchive(a,other)
    assert.equal(same.db.prepare('select isRead from rss_articles where id=2').get().isRead,1)
    assert.equal(other.db.prepare('select isRead from rss_articles where id=2').get().isRead,0)
    await same.DBHelper.updateArticleReadStatus(2,false)
    await relayRssArchive(same,a)
    const pending=a.db.prepare('select articleKey,isRead from rss_pending_reads').all()
    assert.equal(pending.length,1)
    assert.equal(pending[0].isRead,0)
    const wire=a.DBHelper.rssArchiveKey(pending[0].articleKey)
    // Simulate v17 storing the reply under its second spelling.
    a.db.exec('update rss_pending_reads set isRead=1,readModifiedAt=100')
    a.db.prepare('insert into rss_pending_reads values(1,?,0,200)').run(wire)
    await a.DBHelper.writeMetadataVersion('databaseMaintenanceVersion',17)
    await a.DBHelper.runVersionedMaintenance()
    assert.deepEqual(a.db.prepare('select articleKey,isRead from rss_pending_reads').all(),pending)
    const before={feedUrl:'feed',addedKeys:[],removedKeys:[]}
    await a.DBHelper.exportReadState(1,before,0)
    assert.deepEqual(before.addedKeys,[])
    assert.deepEqual(before.removedKeys,[wire])
    const real=Date.now
    try{
      Date.now=()=>real()+181*86400000
      await a.DBHelper.cleanupAllExpiredArticles()
    }finally{Date.now=real}
    assert.equal(a.db.prepare('select count(*) n from rss_pending_reads').get().n,0)
    const after={feedUrl:'feed',addedKeys:[],removedKeys:[]}
    await a.DBHelper.exportReadState(1,after,0)
    assert.deepEqual(after.addedKeys,[])
    assert.deepEqual(after.removedKeys,[])
  }
})

test('RSS first link-scoped export reaches a promoted peer but not a GUID-only neighbour',async t=>{
  for(const mode of ['live','expired','different work']){
    const source=rssRoundTripReplica(t,210,true,50),peer=rssRoundTripReplica(t,210,true,50)
    const old={...rssRdfPaper(source.RssParser,1),guid:'',guidFromRdf:false,doi:'',link:'https://journal.test/art?id=1'}
    const promoted={...old,guid:'https://journal.test/guid/1',guidFromRdf:true,doi:'10.7777/one'}
    await source.DBHelper.insertArticleIfAbsent(old,'feed')
    if(mode!=='different work')await peer.DBHelper.insertArticleIfAbsent(old,'feed')
    await peer.DBHelper.insertArticleIfAbsent(promoted,'feed')
    if(mode==='expired'){
      peer.db.exec('update rss_articles set dateAdded=1 where id=2')
      await peer.DBHelper.cleanupAllExpiredArticles()
    }
    await source.DBHelper.updateArticleReadStatus(2,true)
    await relayRssArchive(source,peer)
    const row=mode==='expired'?peer.db.prepare('select isRead from rss_pending_reads where articleKey=?').get(promoted.guid):
      peer.db.prepare('select isRead from rss_articles where guid=?').get(promoted.guid)
    assert.equal(row?.isRead,mode==='different work'?0:1,mode)
  }
})

test('RSS paired keys conceal URL parameters, preserve exact queries and upgrade parked reads',async t=>{
  const a=rssRoundTripReplica(t,210,true,50)
  const paper={...rssRdfPaper(a.RssParser,1),guid:'',guidFromRdf:false,doi:'',
    link:'https://journal.test/view?item=1&token=TEST_ONLY#fragment'}
  const local='\x1frssread:'+paper.contentFingerprint+':'+paper.link
  await a.DBHelper.insertArticleIfAbsent(paper,'feed')
  await a.DBHelper.commitArchiveSubscriptions([],[],[
    {feedUrl:'feed',addedKeys:[local],addedAt:[150],removedKeys:[]}],new Map(),await a.DBHelper.queryRetiredFeeds())
  const readState=async x=>{
    const state={feedUrl:'feed',addedKeys:[],removedKeys:[]}
    await x.DBHelper.exportReadState(1,state,0)
    assert.doesNotMatch(JSON.stringify(state),/TEST_ONLY|item=|token=|fragment/)
    return state
  }
  const wire=await readState(a)
  assert.equal(wire.addedKeys.length,1)
  assert.match(wire.addedKeys[0],/^\x1frssread2:-?\d+:[a-f0-9]{64}$/)
  for(const mode of ['cached','late','wrong link','legacy','parked digest','newer unread']){
    const x=rssRoundTripReplica(t,210,true,50)
    if(mode!=='late')await x.DBHelper.insertArticleIfAbsent(mode==='wrong link'?
      {...paper,link:paper.link.replace('item=1','item=2')}:paper,'feed')
    if(['legacy','parked digest','newer unread'].includes(mode)){
      if(mode==='newer unread')x.db.exec('update rss_articles set readModifiedAt=151 where id=2')
      x.db.prepare('insert into rss_pending_reads values(1,?,1,150)').run(mode==='legacy'?local:wire.addedKeys[0])
      await x.DBHelper.writeMetadataVersion('databaseMaintenanceVersion',mode==='legacy'?8:9)
      await x.DBHelper.runVersionedMaintenance()
      await x.DBHelper.runVersionedMaintenance()
    }else await relayRssArchive(a,x)
    if(mode==='late')await x.DBHelper.insertArticleIfAbsent(paper,'feed')
    const unread=mode==='wrong link'||mode==='newer unread'
    assert.equal(x.db.prepare('select isRead from rss_articles where id=2').get().isRead,unread?0:1,mode)
    assert.equal(x.db.prepare('select count(*) n from rss_pending_reads').get().n,mode==='wrong link'?1:0,mode)
    const forwarded=await readState(x)
    assert.deepEqual(mode==='newer unread'?forwarded.removedKeys:forwarded.addedKeys,wire.addedKeys)
  }
})

test('RSS provisional removal before private-key migration restores only the local owner',async t=>{
  for(const version of [6,7,8,9,10,11])for(const neighbor of [false,true,'clock skew','guidless']){
    if(version===6&&neighbor)continue
    const b=rssRoundTripReplica(t,210,true,50),stale=rssRoundTripReplica(t,200,false,50)
    const first=rssRdfPaper(b.RssParser,1)
    await b.DBHelper.insertArticleIfAbsent(first,'feed')
    await b.DBHelper.insertArticleIfAbsent({...first,guid:first.guid.replace('http:','https:')},'feed')
    b.db.prepare("insert into rss_articles(feedId,title,guid,contentFingerprint,isRead,readModifiedAt,dateAdded) "+
      "values(1,'Other','','12456',1,150,?)").run(Date.now()-1000)
    await relayRssArchive(stale,b)
    assert.equal(b.db.prepare('select articleKey from rss_deferred_reads').get().articleKey,'12456')
    if(version>=7)b.db.prepare('update rss_articles set contentFingerprint=? where id=3').run('\x1frdfprivate:12456')
    if(neighbor)b.db.prepare("insert into rss_articles(feedId,title,guid,link,contentFingerprint,dateAdded) "+
      "values(1,'Other',?,'https://journal.test/foreign','12456',?)")
      .run(neighbor==='guidless'?'':'https://journal.test/foreign',neighbor==='clock skew'?140:Date.now())
    await b.DBHelper.writeMetadataVersion('databaseMaintenanceVersion',version)
    await b.DBHelper.runVersionedMaintenance()
    await stale.DBHelper.repairSurvivingFeedsUnlocked()
    await relayRssArchive(stale,b)
    assert.deepEqual(Object.values(b.db.prepare('select isRead,readModifiedAt from rss_articles where id=3').get()),[1,150])
    if(neighbor)assert.deepEqual(Object.values(b.db.prepare('select isRead,readModifiedAt from rss_articles where id=4').get()),[0,0])
    assert.equal(b.db.prepare('select count(*) n from rss_pending_reads').get().n,0)
    const state={feedUrl:'feed',addedKeys:[],removedKeys:[]}
    await b.DBHelper.exportReadState(1,state,0)
    assert.deepEqual(state.addedKeys,[])
  }
})

test('RSS migration refuses a future bare clock shared by two GUID-less owners',async t=>{
  for(const future of [true,false]){
    const now=Date.now(),stamp=future?now+30000:now-1000
    const x=rssRoundTripReplica(t,now+60000,true,50),stale=rssRoundTripReplica(t,now+50000,false,50)
    const {db,DBHelper:b}=x
    const insert=db.prepare('insert into rss_articles(feedId,title,guid,contentFingerprint,link,dateAdded) '+
      "values(1,'Other','',?,?,?)")
    insert.run('\x1frdfprivate:12456','https://journal.test/first',now-5000)
    insert.run('12456','https://journal.test/second',now-2000)
    db.prepare('update rss_articles set isRead=1,readModifiedAt=? where id=3').run(stamp)
    await relayRssArchive(stale,x)
    await b.writeMetadataVersion('databaseMaintenanceVersion',11)
    await b.runVersionedMaintenance()
    await stale.DBHelper.repairSurvivingFeedsUnlocked()
    await relayRssArchive(stale,x)
    assert.equal(db.prepare('select isRead from rss_articles where id=2').get().isRead,0)
    assert.equal(db.prepare('select isRead from rss_articles where id=3').get().isRead,future?0:1)
    const state={feedUrl:'feed',addedKeys:[],removedKeys:[]}
    await b.exportReadState(1,state,0)
    assert.deepEqual(state.addedKeys,future?[]:['12456'])
    if(future)assert.equal(db.prepare('select readModifiedAt from rss_pending_reads where articleKey=?')
      .get('\x1frdfprivate:ambiguous:12456').readModifiedAt,stamp)
  }
})

test('RSS a historical fast clock remains ambiguous after the wall clock catches up',async t=>{
  for(const version of [7,11,12]){
    const now=Date.now(),stamp=now-3600000
    const x=rssRoundTripReplica(t,now+60000,true,50),stale=rssRoundTripReplica(t,now+50000,false,50)
    const {db,DBHelper:b}=x
    db.prepare("insert into rss_articles(feedId,title,guid,contentFingerprint,link,dateAdded,isRead,readModifiedAt) "+
      "values(1,'Other','','12456','https://journal.test/first',?,1,?)").run(stamp-60000,stamp)
    await relayRssArchive(stale,x)
    db.prepare('update rss_articles set contentFingerprint=? where id=2').run('\x1frdfprivate:12456')
    db.prepare("insert into rss_articles(feedId,title,guid,contentFingerprint,link,dateAdded) "+
      "values(1,'Other','','12456','https://journal.test/second',?)").run(stamp-30000)
    await b.writeMetadataVersion('databaseMaintenanceVersion',version)
    await b.runVersionedMaintenance()
    await stale.DBHelper.repairSurvivingFeedsUnlocked()
    await relayRssArchive(stale,x)
    assert.deepEqual(db.prepare('select isRead from rss_articles where id>=2').all().map(row=>row.isRead),[0,0])
    assert.equal(db.prepare('select readModifiedAt from rss_pending_reads where articleKey=?')
      .get('\x1frdfprivate:ambiguous:12456').readModifiedAt,stamp)
    const state={feedUrl:'feed',addedKeys:[],removedKeys:[]}
    await b.exportReadState(1,state,0)
    assert.deepEqual(state.addedKeys,[])
  }
})

test('RSS v12 local read clock identifies a later GUID-less owner even after v13 isolation',async t=>{
  for(const mode of ['v12','v13 deferred','v13 parked','unknown']){
    const now=Date.now(),x=rssRoundTripReplica(t,now+60000,true,50),stale=rssRoundTripReplica(t,now+50000,false,50)
    const {db,DBHelper:b}=x
    const insert=db.prepare("insert into rss_articles(feedId,title,guid,contentFingerprint,link,dateAdded) "+
      "values(1,'Other','',?,?,?)")
    insert.run('\x1frdfprivate:12456','https://journal.test/first',now-5000)
    insert.run('12456','https://journal.test/second',now-2000)
    await b.updateArticleReadStatus(3,true)
    const stamp=db.prepare('select readModifiedAt from rss_articles where id=3').get().readModifiedAt
    await relayRssArchive(stale,x)
    db.exec("delete from rss_seen_articles where identityKey like char(31)||'rdfdeferred:%'")
    if(mode==='unknown')db.exec('update rss_feeds set dateModified=0')
    if(mode.startsWith('v13'))db.prepare('update rss_deferred_reads set articleKey=?').run('\x1frdfprivate:ambiguous:12456')
    await stale.DBHelper.repairSurvivingFeedsUnlocked()
    if(mode==='v13 parked')await relayRssArchive(stale,x)
    await b.writeMetadataVersion('databaseMaintenanceVersion',mode.startsWith('v13')?13:12)
    await b.runVersionedMaintenance()
    await relayRssArchive(stale,x)
    assert.equal(db.prepare('select isRead from rss_articles where id=2').get().isRead,0)
    assert.deepEqual(Object.values(db.prepare('select isRead,readModifiedAt from rss_articles where id=3').get()),
      mode==='unknown'?[0,0]:[1,stamp],mode)
    assert.equal(db.prepare('select count(*) n from rss_pending_reads').get().n,mode==='unknown'?1:0)
  }
})

test('RSS v12 earlier local edit survives a second read if the deferred reset still proves its order',async t=>{
  for(const mode of ['v12','v14 isolated','v12 newer witness','earlier reset','missing witness','later local edit','multiple resets']){
    const now=Date.now()-4000,x=rssRoundTripReplica(t,now+60000,true,50),stale=rssRoundTripReplica(t,now+50000,false,50)
    const {db,DBHelper:b}=x
    const insert=db.prepare("insert into rss_articles(feedId,title,guid,contentFingerprint,link,dateAdded) "+
      "values(1,'Other','',?,?,?)")
    insert.run('\x1frdfprivate:12456','https://journal.test/first',now-5000)
    insert.run('12456','https://journal.test/second',now-2000)
    const newer=mode==='v12 newer witness'||mode==='multiple resets'
    if(newer)db.exec("insert into rss_articles(feedId,title,guid) values(1,'Witness','newer')")
    const real=Date.now
    try{
      Date.now=()=>now
      await b.updateArticleReadStatus(3,true)
      Date.now=()=>now+1000
      await b.updateArticleReadStatus(newer?4:1,true)
    }finally{Date.now=real}
    await relayRssArchive(stale,x)
    // v12 did not write an explicit owner marker for the earlier choice.
    db.exec("delete from rss_seen_articles where identityKey like char(31)||'rdfdeferred:%'")
    if(mode==='v14 isolated')db.prepare("update rss_deferred_reads set articleKey=? where articleKey='12456'")
      .run('\x1frdfprivate:ambiguous:12456')
    if(mode==='earlier reset')db.exec("update rss_deferred_reads set rowid=0 where articleKey='12456'")
    if(mode==='multiple resets')db.exec("update citeora_app_metadata set metadataValue=replace(metadataValue,'|50,','|50,100,') "+
      "where metadataKey='rssRepair:feed'")
    if(mode==='missing witness')db.exec("delete from rss_deferred_reads where articleKey='cached'")
    if(mode==='later local edit')await b.updateArticleReadStatus(3,false)
    await b.writeMetadataVersion('databaseMaintenanceVersion',mode==='v14 isolated'?14:12)
    await b.runVersionedMaintenance()
    await stale.DBHelper.repairSurvivingFeedsUnlocked()
    await relayRssArchive(stale,x)
    const proven=mode.startsWith('v')
    assert.deepEqual(db.prepare('select isRead from rss_articles where id between 2 and 3 order by id').all().map(row=>row.isRead),
      [0,proven?1:0],mode)
    if(proven)assert.equal(db.prepare('select readModifiedAt from rss_articles where id=3').get().readModifiedAt,now)
    if(mode==='earlier reset'||mode==='missing witness')assert.equal(db.prepare(
      'select readModifiedAt from rss_pending_reads where articleKey=?').get('\x1frdfprivate:ambiguous:12456').readModifiedAt,now)
  }
})

test('RSS rollback restores local-only reads but rejects the same private key from external archives',async t=>{
  for(const evict of [false,true]){
    const b=rssRoundTripReplica(t,210,true,50),stale=rssRoundTripReplica(t,200,false,50)
    const first=rssRdfPaper(b.RssParser,1)
    await b.DBHelper.insertArticleIfAbsent(first,'feed')
    await b.DBHelper.insertArticleIfAbsent({...first,guid:first.guid.replace('http:','https:')},'feed')
    b.db.prepare("insert into rss_articles(feedId,title,guid,contentFingerprint,isRead,readModifiedAt,dateAdded) "+
      "values(1,'Other',?,'12456',1,150,?)").run(first.guid,Date.now())
    await b.DBHelper.writeMetadataVersion('databaseMaintenanceVersion',5)
    await b.DBHelper.runVersionedMaintenance()
    const key=b.db.prepare('select contentFingerprint from rss_articles where id=3').get().contentFingerprint
    assert.ok(key.startsWith('\x1frdfprivate:'))
    await relayRssArchive(stale,b)
    assert.equal(b.db.prepare('select readModifiedAt from rss_deferred_reads where articleKey=?').get(key).readModifiedAt,150)
    if(evict){b.db.exec('update rss_articles set dateAdded=1 where id=3');await b.DBHelper.cleanupAllExpiredArticles()}
    await stale.DBHelper.repairSurvivingFeedsUnlocked()
    await relayRssArchive(stale,b)
    await b.DBHelper.commitArchiveSubscriptions([],[],[{feedUrl:'feed',addedKeys:[],removedKeys:[key],removedAt:[500]}],new Map(),[])
    const row=evict?b.db.prepare('select isRead,readModifiedAt from rss_pending_reads where articleKey=?').get(key):
      b.db.prepare('select isRead,readModifiedAt from rss_articles where id=3').get()
    assert.deepEqual(Object.values(row),[1,150])
    assert.equal(b.db.prepare('select count(*) n from rss_deferred_reads').get().n,0)
    const state={feedUrl:'feed',addedKeys:[],removedKeys:[]}
    await b.DBHelper.exportReadState(1,state,0)
    assert.ok(!state.addedKeys.includes(key))
  }
})

test('RSS long-lived GUID-less cache survives v6 upgrade after unrelated alias refresh and marker pruning',async t=>{
  const a=rssRoundTripReplica(t,210,true,50),peer=rssRoundTripReplica(t,210,true,50)
  const first=rssRdfPaper(a.RssParser,1),next={...first,guid:first.guid.replace('http:','https:')}
  const normal={...first,guid:'',guidFromRdf:false,title:'Normal',doi:'',link:'https://journal.test/normal',
    contentFingerprint:a.RssParser.generateFingerprint('Normal','','')}
  for(const x of [a,peer]){
    x.db.exec('delete from rss_articles;update rss_feeds set unreadRetentionDays=365,readRetentionDays=365')
    await x.DBHelper.migrateRssUniqueness()
    for(const paper of [first,normal])assert.ok(await x.DBHelper.insertArticleIfAbsent(paper,'feed'))
  }
  const old=Date.now()-190*86400000
  a.db.prepare('update rss_articles set dateAdded=?').run(old)
  a.db.prepare('update rss_seen_articles set lastSeenAt=?,retainedAt=?').run(old,old)
  for(const paper of [next,first,next])await a.DBHelper.insertArticleIfAbsent(paper,'feed')
  await a.DBHelper.cleanupAllExpiredArticles()
  assert.equal(await a.DBHelper.hasRssSeenArticle(1,normal.contentFingerprint),false)
  await a.DBHelper.writeMetadataVersion('databaseMaintenanceVersion',6)
  await a.DBHelper.runVersionedMaintenance()
  assert.equal(a.db.prepare('select contentFingerprint from rss_articles where id=3').get().contentFingerprint,
    normal.contentFingerprint)
  await a.DBHelper.updateArticleReadStatus(3,true)
  await relayRssArchive(a,peer)
  assert.equal(peer.db.prepare('select isRead from rss_articles where id=3').get().isRead,1)
  // The same old article may already have expired when maintenance runs.
  a.db.prepare('update rss_articles set dateAdded=? where id=3').run(Date.now()-370*86400000)
  await a.DBHelper.cleanupAllExpiredArticles()
  await a.DBHelper.writeMetadataVersion('databaseMaintenanceVersion',6)
  await a.DBHelper.runVersionedMaintenance()
  assert.equal(a.db.prepare('select isRead from rss_pending_reads where articleKey=?').get(normal.contentFingerprint).isRead,1)
})

test('RSS a correction on a former GUID and URL requires the original pair after rotation',async t=>{
  for(const stage of [-1,0,1,2,3])for(const conflict of [false,true]){
    const {db,DBHelper:b,RssParser}=rssSyncPage(t)
    await b.migrateRssUniqueness()
    const first=rssRdfPaper(RssParser,1),next={...first,guid:first.guid+'/second',link:first.link+'/second'}
    const correction={...first,title:'Revised title',contentFingerprint:RssParser.generateFingerprint('Revised title','','')}
    const missing={...correction,doi:'',link:conflict?next.link:first.link}
    const moved={...correction,guid:first.guid+'/last',link:first.link+'/last'}
    await b.insertArticleIfAbsent(first,'feed')
    await b.updateArticleReadStatus(1,true)
    for(const [i,paper] of [next,missing,next,moved].entries()){
      if(i===stage){db.exec('update rss_articles set dateAdded=1');await b.cleanupAllExpiredArticles()}
      assert.equal(await b.insertArticleIfAbsent(paper,'feed'),i===3&&conflict)
    }
    const row=db.prepare('select isRead from rss_articles where guid=?').get(moved.guid)??
      db.prepare('select isRead from rss_pending_reads where articleKey=?').get(moved.guid)
    assert.equal(row.isRead,conflict?0:1)
  }
})

test('RSS returning to a GUID with another link preserves its first observed URL through further rotations',async t=>{
  for(const stage of [-1,0,1,2,3,4,5,'v9','v10'])for(const conflict of [false,true]){
    const {db,DBHelper:b,RssParser}=rssSyncPage(t)
    await b.migrateRssUniqueness()
    const a=rssRdfPaper(RssParser,1),second={...a,guid:a.guid+'/second',link:a.link+'/second'}
    const revived={...a,link:a.link+'/third'}
    const correction={...a,title:'New title',contentFingerprint:RssParser.generateFingerprint('New title','','')}
    const missing={...correction,doi:'',link:conflict?second.link:a.link}
    const moved={...correction,guid:a.guid+'/last',link:a.link+'/last'}
    await b.insertArticleIfAbsent(a,'feed')
    await b.updateArticleReadStatus(1,true)
    for(const [i,paper] of [second,revived,second,missing,second,moved].entries()){
      if(i===1&&typeof stage==='string'){
        // v9 did not yet record the original URL on the first rotation.
        db.prepare('delete from rss_seen_articles where identityKey=?').run('\x1frdfpair:1\x1f'+a.guid+'\x1f'+a.link)
        await b.writeMetadataVersion('databaseMaintenanceVersion',Number(stage.slice(1)))
        await b.runVersionedMaintenance()
      }
      if(i===stage){db.exec('update rss_articles set dateAdded=1');await b.cleanupAllExpiredArticles()}
      assert.equal(await b.insertArticleIfAbsent(paper,'feed'),i===5&&conflict,'stage '+stage+' item '+i)
    }
    const row=db.prepare('select isRead from rss_articles where guid=?').get(moved.guid)??
      db.prepare('select isRead from rss_pending_reads where articleKey=?').get(moved.guid)
    assert.equal(row.isRead,conflict?0:1)
  }
})

test('RSS upgrade backfills a GUID-only rotation before a later revision changes its URL',async t=>{
  for(const version of [9,10,11,12])for(const expire of [false,true])for(const rotations of [1,2,3]){
    const {db,DBHelper:b,RssParser}=rssSyncPage(t)
    await b.migrateRssUniqueness()
    const a=rssRdfPaper(RssParser,1),second={...a,guid:a.guid+'/second'}
    await b.insertArticleIfAbsent(a,'feed')
    await b.updateArticleReadStatus(1,true)
    for(let i=1;i<rotations;i++)await b.insertArticleIfAbsent({...a,guid:a.guid+'/old'+i},'feed')
    await b.insertArticleIfAbsent(second,'feed')
    db.exec("delete from rss_seen_articles where identityKey like char(31)||'rdfpair:%'")
    assert.equal(db.prepare('select count(*) n from rss_rdf_keys').get().n,0)
    await b.writeMetadataVersion('databaseMaintenanceVersion',version)
    await b.runVersionedMaintenance()
    const revision={...a,title:'Late title',contentFingerprint:RssParser.generateFingerprint('Late title','','')}
    const moved={...revision,guid:a.guid+'/last',link:a.link+'/last'}
    for(const paper of [{...a,link:a.link+'/third'},second,{...revision,doi:''},second]){
      assert.equal(await b.insertArticleIfAbsent(paper,'feed'),false)
    }
    if(expire){db.exec('update rss_articles set dateAdded=1');await b.cleanupAllExpiredArticles()}
    assert.equal(await b.insertArticleIfAbsent(moved,'feed'),false)
    const row=db.prepare('select isRead from rss_articles where guid=?').get(moved.guid)??
      db.prepare('select isRead from rss_pending_reads where articleKey=?').get(moved.guid)
    assert.equal(row.isRead,1)
  }
})

test('RSS a correction temporarily lacking DOI needs the exact GUID and URL and a returning matching DOI',async t=>{
  for(const stage of [-1,0,1,2,3])for(const variant of ['same','different link','different doi','revised link','original link']){
    const {db,DBHelper:b,RssParser}=rssSyncPage(t)
    await b.migrateRssUniqueness()
    const a={...rssRdfPaper(RssParser,1),link:'https://journal.test/article/1'}
    const change=title=>({...a,title,contentFingerprint:RssParser.generateFingerprint(title,'','')})
    const second=change('Second title'),third=change('Third title')
    if(variant==='revised link')second.link=third.link=a.link+'/revised'
    if(variant==='original link')second.link=a.link+'/revised'
    const missing={...third,doi:'',link:variant==='different link'?a.link+'/other':third.link}
    const moved={...third,guid:a.guid+'/new',link:a.link+'/new',doi:variant==='different doi'?a.doi+'-other':a.doi}
    assert.ok(await b.insertArticleIfAbsent(a,'feed'))
    await b.updateArticleReadStatus(1,true)
    for(const [i,paper] of [second,missing,second,moved].entries()){
      if(i===stage){db.exec('update rss_articles set dateAdded=1');await b.cleanupAllExpiredArticles()}
      assert.equal(await b.insertArticleIfAbsent(paper,'feed'),i===3&&variant.startsWith('different'),variant)
    }
    const read=db.prepare('select isRead from rss_articles where guid=?').get(moved.guid)?.isRead??
      db.prepare('select isRead from rss_pending_reads where articleKey=?').get(moved.guid)?.isRead
    assert.equal(read,variant.startsWith('different')?0:1)
  }
})

test('RSS a scheme switch before DOI enrichment preserves live, retired and legacy reads',async t=>{
  for(const cache of ['live','expired','hash'])for(const variant of ['same','author','path','already']){
    const {db,DBHelper:b,RssParser}=rssSyncPage(t)
    await b.migrateRssUniqueness()
    const a=rssRdfPaper(RssParser,1),author=variant==='author'?'Jones':''
    const first={...a,link:a.guid,author,doi:variant==='already'?a.doi:'',
      contentFingerprint:RssParser.generateFingerprint(a.title,author,'')}
    assert.ok(await b.insertArticleIfAbsent(first,'feed'))
    await b.updateArticleReadStatus(1,true)
    if(cache!=='live'){
      db.exec('update rss_articles set dateAdded=1')
      await b.cleanupAllExpiredArticles()
      if(cache==='hash')db.prepare('update rss_rdf_keys set fingerprint=?').run(first.contentFingerprint)
    }
    const guid=a.guid.replace('http:','https:'),different=variant==='author'||variant==='path'
    const next={...a,guid,link:variant==='path'?guid+'/different':guid,author:'Smith',publishDate:'2026',
      contentFingerprint:RssParser.generateFingerprint(a.title,'Smith','2026')}
    assert.equal(await b.insertArticleIfAbsent({...next,doi:''},'feed'),different,cache+variant)
    assert.equal(await b.insertArticleIfAbsent(next,'feed'),false)
    const moved={...next,guid:guid+'/new',link:guid+'/new'}
    assert.equal(await b.insertArticleIfAbsent(moved,'feed'),false)
    const read=db.prepare('select isRead from rss_articles where guid=?').get(moved.guid)?.isRead??
      db.prepare('select isRead from rss_pending_reads where articleKey=?').get(moved.guid)?.isRead
    assert.equal(read,different?0:1,cache+variant)
  }
})

test('RSS staged protocol upgrade of a retired paper with a suppressed fingerprint preserves its own read',async t=>{
  for(const legacy of [false,true,'revised','enriched','moved'])for(const conflict of [false,true]){
    const {db,DBHelper:b,RssParser}=rssSyncPage(t)
    await b.migrateRssUniqueness()
    const neighbor=rssRdfPaper(RssParser,2),a=rssRdfPaper(RssParser,1)
    await b.insertArticleIfAbsent(neighbor,'feed')
    await b.insertArticleIfAbsent({...a,link:a.guid},'feed')
    assert.equal(db.prepare('select contentFingerprint from rss_articles where id=2').get().contentFingerprint,'')
    await b.updateArticleReadStatus(2,true)
    if(typeof legacy==='string')await b.insertArticleIfAbsent({...a,link:legacy==='moved'?a.guid+'/revision':a.guid,title:'Changed',
      contentFingerprint:RssParser.generateFingerprint('Changed','','')},'feed')
    db.exec('update rss_articles set dateAdded=1')
    await b.cleanupAllExpiredArticles()
    if(legacy===true){
      db.exec("update rss_rdf_keys set fingerprint='' where articleId=2")
      await b.writeMetadataVersion('databaseMaintenanceVersion',8)
      await b.runVersionedMaintenance()
    }
    const guid=a.guid.replace('http:','https:'),moved={...a,guid,link:guid}
    if(legacy==='enriched'||legacy==='moved'){
      moved.author='Smith'
      moved.contentFingerprint=RssParser.generateFingerprint(moved.title,moved.author,'')
    }
    assert.equal(await b.insertArticleIfAbsent({...moved,doi:''},'feed'),false)
    if(typeof legacy==='string'){
      db.exec("delete from rss_seen_articles where identityKey like char(31)||'rdfitem:%'")
      if(legacy==='moved')db.exec('update rss_seen_articles set lastSeenAt=1,retainedAt=1')
      assert.equal(await b.insertArticleIfAbsent({...moved,doi:''},'feed'),false)
      if(legacy==='moved'){
        await b.cleanupAllExpiredArticles()
        assert.equal(await b.insertArticleIfAbsent({...moved,doi:''},'feed'),false)
      }
    }
    assert.equal(await b.insertArticleIfAbsent({...moved,doi:conflict?'10.7777/foreign':a.doi},'feed'),conflict)
    const row=db.prepare('select isRead from rss_articles where guid=?').get(guid)??
      db.prepare('select isRead from rss_pending_reads where articleKey=?').get(guid)
    assert.equal(row.isRead,conflict?0:1)
    assert.equal(db.prepare('select isRead from rss_pending_reads where articleKey=?').get(neighbor.guid),undefined)
  }
})

test('RSS HTTPS upgrade recognizes an active correction and repairs only untouched v11 duplicates',async t=>{
  for(const mode of ['live','enriched','legacy','v11','edited','different DOI','different path','v11 conflict']){
    const {db,DBHelper:b,RssParser}=rssSyncPage(t)
    await b.migrateRssUniqueness()
    const a=rssRdfPaper(RssParser,1)
    await b.insertArticleIfAbsent({...a,link:a.guid},'feed')
    await b.updateArticleReadStatus(1,true)
    const correction={...a,title:'Correction',contentFingerprint:RssParser.generateFingerprint('Correction','',''),
      link:a.guid+'/revised'}
    assert.equal(await b.insertArticleIfAbsent(correction,'feed'),false)
    const guid=a.guid.replace('http:','https:'),author=mode==='enriched'?'Jones':''
    const next={...correction,guid,author,link:guid+(mode==='different path'?'/other':'/revised'),
      contentFingerprint:RssParser.generateFingerprint('Correction',author,''),
      doi:mode==='different DOI'||mode==='v11 conflict'?'10.7777/other':a.doi}
    const distinct=['different DOI','different path','edited','v11 conflict'].includes(mode)
    if(['v11','edited','legacy','v11 conflict'].includes(mode)){
      db.prepare('insert into rss_articles(feedId,title,guid,link,doi,contentFingerprint,readModifiedAt,dateAdded) '+
        'values(1,?,?,?,?,?,?,?)').run(next.title,guid,next.link,mode==='legacy'?'':next.doi,next.contentFingerprint,
          mode==='edited'?150:0,Date.now())
      await b.writeMetadataVersion('databaseMaintenanceVersion',11)
      await b.runVersionedMaintenance()
      assert.equal(db.prepare('select count(*) n from rss_articles').get().n,mode==='v11'?1:2,mode)
    }else for(let i=0;i<2;i++){
      assert.equal(await b.insertArticleIfAbsent({...next,doi:''},'feed'),i===0&&mode==='different path',mode)
    }
    assert.equal(await b.insertArticleIfAbsent(next,'feed'),mode==='different DOI',mode)
    assert.equal(await b.insertArticleIfAbsent(next,'feed'),false,mode)
    assert.equal(db.prepare('select count(*) n from rss_articles').get().n,distinct?2:1,mode)
    assert.equal(db.prepare('select isRead from rss_articles where id=1').get().isRead,1)
    assert.equal(db.prepare('select isRead from rss_articles where guid=?').get(guid).isRead,distinct?0:1,mode)
    if(mode==='edited')assert.equal(db.prepare('select readModifiedAt from rss_articles where id=2').get().readModifiedAt,150)
  }
})

test('RSS upgrade preserves author and date additions while refusing conflicting legacy HTTPS copies',async t=>{
  for(const version of [11,12,13])for(const mode of ['author','date','both','conflict','prior blank','edited']){
    const {db,DBHelper:b,RssParser}=rssSyncPage(t)
    await b.migrateRssUniqueness()
    const a=rssRdfPaper(RssParser,1)
    await b.insertArticleIfAbsent({...a,link:a.guid},'feed')
    await b.updateArticleReadStatus(1,true)
    const oldAuthor=mode==='conflict'?'Smith':''
    const correction={...a,title:'Correction',author:oldAuthor,link:a.guid+'/revised',
      contentFingerprint:RssParser.generateFingerprint('Correction',oldAuthor,'')}
    await b.insertArticleIfAbsent(correction,'feed')
    if(mode==='prior blank')await b.insertArticleIfAbsent({...correction,author:'Smith',
      contentFingerprint:RssParser.generateFingerprint('Correction','Smith','')},'feed')
    const guid=a.guid.replace('http:','https:'),author=mode==='date'?'':'Jones',date=['date','both'].includes(mode)?'2026':''
    const fp=RssParser.generateFingerprint('Correction',author,date)
    db.prepare('insert into rss_articles(feedId,title,author,publishDate,guid,link,doi,contentFingerprint,readModifiedAt,dateAdded) '+
      'values(1,?,?,?,?,?,?,?,?,?)').run('Correction',author,date,guid,guid+'/revised',a.doi,fp,mode==='edited'?150:0,Date.now())
    await b.writeMetadataVersion('databaseMaintenanceVersion',version)
    await b.runVersionedMaintenance()
    const separate=mode==='conflict'||mode==='prior blank'||mode==='edited'
    assert.equal(db.prepare('select count(*) n from rss_articles').get().n,separate?2:1,mode)
    if(!separate){
      assert.equal(db.prepare('select fingerprint from rss_rdf_keys where articleKey=?').get(guid).fingerprint,fp)
      assert.ok(await b.hasRssSeenArticle(1,'\x1frdfrev:1\x1fCorrection\x1f'+author+'\x1f'+date))
    }else{
      assert.equal(db.prepare('select author from rss_articles where guid=?').get(guid).author,author)
      assert.equal(db.prepare('select count(*) n from rss_guid_aliases where articleKey=?').get(guid).n,0)
    }
    await b.insertArticleIfAbsent({...correction,guid,link:guid+'/revised',author,publishDate:date,contentFingerprint:fp},'feed')
    assert.equal(db.prepare('select count(*) n from rss_articles').get().n,separate?2:1,mode)
    assert.equal(db.prepare('select isRead from rss_articles where id=1').get().isRead,1)
  }
})

test('RSS staged HTTPS refresh keeps the HTTP evidence past 180 days without claiming a different DOI',async t=>{
  for(const conflict of [false,true]){
    const {db,DBHelper:b,RssParser}=rssSyncPage(t)
    await b.migrateRssUniqueness()
    const a=rssRdfPaper(RssParser,1),guid=a.guid.replace('http:','https:')
    assert.ok(await b.insertArticleIfAbsent({...a,link:a.guid,doi:conflict?a.doi:''},'feed'))
    await b.updateArticleReadStatus(1,true)
    db.exec('update rss_articles set dateAdded=1')
    await b.cleanupAllExpiredArticles()
    const next={...a,guid,link:guid,doi:''}
    for(let i=0;i<2;i++){
      db.exec('update rss_seen_articles set lastSeenAt=1,retainedAt=1;update rss_pending_reads set readModifiedAt=150')
      assert.equal(await b.insertArticleIfAbsent(next,'feed'),false)
      assert.equal(await b.hasRssSeenArticle(1,guid),false)
      await b.cleanupAllExpiredArticles()
      assert.equal(await b.hasRssSeenArticle(1,a.guid),true)
    }
    assert.equal(await b.insertArticleIfAbsent({...next,doi:conflict?'10.7777/new':a.doi},'feed'),conflict)
    if(conflict)assert.equal(db.prepare('select isRead from rss_articles where guid=?').get(guid).isRead,0)
    else assert.equal(db.prepare('select isRead from rss_pending_reads where articleKey=?').get(guid).isRead,1)
  }
})

test('RSS first DOI after upgrade resolves an untouched legacy HTTPS duplicate only with matching evidence',async t=>{
  for(const expired of [false,true])for(const mode of ['same','path','edited']){
    const {db,DBHelper:b,RssParser}=rssSyncPage(t)
    await b.migrateRssUniqueness()
    const a=rssRdfPaper(RssParser,1),guid=a.guid.replace('http:','https:')
    assert.ok(await b.insertArticleIfAbsent({...a,link:a.guid,doi:''},'feed'))
    await b.updateArticleReadStatus(1,true)
    if(expired){db.exec('update rss_articles set dateAdded=1');await b.cleanupAllExpiredArticles()}
    const link=mode==='path'?guid+'/different':guid
    db.prepare("insert into rss_articles(feedId,title,guid,link,readModifiedAt,dateAdded) values(1,?,?,?,?,?)")
      .run(a.title,guid,link,mode==='edited'?150:0,Date.now())
    await b.writeMetadataVersion('databaseMaintenanceVersion',6)
    await b.runVersionedMaintenance()
    assert.equal(await b.insertArticleIfAbsent({...a,guid,link},'feed'),false)
    const row=db.prepare('select isRead from rss_articles where guid=?').get(guid)??
      db.prepare('select isRead from rss_pending_reads where articleKey=?').get(guid)
    assert.equal(row.isRead,mode==='same'?1:0)
    assert.equal(db.prepare('select count(*) n from rss_articles').get().n,(expired?0:1)+(mode==='same'?0:1))
  }
})

test('RSS first DOI fills missing author or date without handing a reused GUID to a different work',async t=>{
  for(const stage of [-1,0,1])for(const field of ['author','publishDate','both','conflict']){
    const {db,DBHelper:b,RssParser}=rssSyncPage(t)
    await b.migrateRssUniqueness()
    const base={...rssRdfPaper(RssParser,1),link:'https://journal.test/article/1'}
    const first={...base,doi:'',author:field==='conflict'?'Original':''}
    first.contentFingerprint=RssParser.generateFingerprint(first.title,first.author,'')
    const revised={...base,author:field==='publishDate'?'':'Smith',publishDate:field==='author'?'':'2026-01-02'}
    revised.contentFingerprint=RssParser.generateFingerprint(revised.title,revised.author,revised.publishDate)
    assert.ok(await b.insertArticleIfAbsent(first,'feed'))
    await b.updateArticleReadStatus(1,true)
    const moved={...revised,guid:revised.guid+'/new',link:revised.link+'/new'}
    for(const [i,paper] of [revised,moved].entries()){
      if(i===stage){
        db.exec('update rss_articles set dateAdded=1')
        await b.cleanupAllExpiredArticles()
      }
      assert.equal(await b.insertArticleIfAbsent(paper,'feed'),field==='conflict'&&i===1)
    }
    const result=db.prepare('select isRead from rss_articles where guid=?').get(moved.guid)
    if(field==='conflict')assert.equal(result.isRead,0)
    else if(stage===-1)assert.equal(result.isRead,1)
    else {
      assert.equal(result,undefined)
      assert.equal(db.prepare('select isRead from rss_pending_reads where articleKey=?').get(moved.guid).isRead,1)
    }
  }
})

test('RSS DOI-less entries cannot take a rotated GUID after 180-day seen pruning',async t=>{
  for(const stage of ['live','expired','initial']){
    const a=rssRoundTripReplica(t,210,true,50),peer=rssRoundTripReplica(t,210,true,50)
    const first=rssRdfPaper(a.RssParser,1),next={...first,guid:first.guid.replace('http:','https:')}
    const other={...first,title:'Other article',doi:'',link:'https://journal.test/other'}
    other.contentFingerprint=a.RssParser.generateFingerprint(other.title,'','')
    for(const x of [a,peer]){
      x.db.exec('delete from rss_articles')
      await x.DBHelper.migrateRssUniqueness()
      assert.ok(await x.DBHelper.insertArticleIfAbsent(first,'feed'))
    }
    assert.equal(await a.DBHelper.insertArticleIfAbsent(next,'feed'),false)
    a.db.prepare('update rss_seen_articles set lastSeenAt=1,retainedAt=1 where identityKey=?').run(first.guid)
    await a.DBHelper.cleanupAllExpiredArticles()
    assert.equal(await a.DBHelper.hasRssSeenArticle(1,first.guid),false)
    if(stage==='expired'){
      a.db.exec('update rss_articles set dateAdded=1')
      await a.DBHelper.cleanupAllExpiredArticles()
    }
    if(stage==='initial')assert.equal(await a.DBHelper.insertArticle(other),2)
    else assert.equal(await a.DBHelper.insertArticleIfAbsent(other,'feed'),false)
    await peer.DBHelper.updateArticleReadStatus(2,true)
    await relayRssArchive(peer,a)
    if(stage==='expired')assert.equal(a.db.prepare('select isRead from rss_pending_reads where articleKey=?').get(next.guid).isRead,1)
    else assert.deepEqual(a.db.prepare('select guid,isRead from rss_articles').all().map(row=>Object.values(row)),[[next.guid,1]])
  }
})

test('RSS replay of an intermediate correction preserves later revisions through rotation and eviction',async t=>{
  for(const stage of [-1,0,1,2,3])for(const mode of ['title','link']){
    const {db,DBHelper:b,RssParser}=rssSyncPage(t)
    await b.migrateRssUniqueness()
    const a=rssRdfPaper(RssParser,1)
    const change=s=>({...a,[mode]:a[mode]+s,contentFingerprint:
      RssParser.generateFingerprint(mode==='title'?a.title+s:a.title,'','')})
    const second=change('B'),third=change('C')
    const next={...third,guid:a.guid+'/new',...(mode==='title'?{link:a.link+'/new'}:
      {title:'New',contentFingerprint:RssParser.generateFingerprint('New','','')})}
    assert.ok(await b.insertArticleIfAbsent(a,'feed'))
    await b.updateArticleReadStatus(1,true)
    for(const [i,paper] of [second,third,second,next].entries()){
      if(i===stage){
        db.exec('update rss_articles set dateAdded=1')
        await b.cleanupAllExpiredArticles()
      }
      assert.equal(await b.insertArticleIfAbsent(paper,'feed'),false)
    }
    if(stage===-1)assert.deepEqual(db.prepare('select guid,isRead from rss_articles').all().map(row=>Object.values(row)),[[next.guid,1]])
    else assert.equal(db.prepare('select isRead from rss_pending_reads where articleKey=?').get(next.guid).isRead,1)
  }
})

test('RSS simultaneous HTTP upgrades on first DOI require the same article path and citation',async t=>{
  for(const expired of [false,true])for(const collision of [false,true])for(const variant of ['same','different link','different title']){
    const {db,DBHelper:b,RssParser}=rssSyncPage(t)
    await b.migrateRssUniqueness()
    const a=rssRdfPaper(RssParser,2)
    if(collision)assert.ok(await b.insertArticleIfAbsent(rssRdfPaper(RssParser,1),'feed'))
    assert.ok(await b.insertArticleIfAbsent({...a,doi:'',link:a.guid},'feed'))
    await b.updateArticleReadStatus(collision?2:1,true)
    if(expired){
      db.exec('update rss_articles set dateAdded=1')
      await b.cleanupAllExpiredArticles()
    }
    const guid=a.guid.replace('http:','https:'),title=variant==='different title'?'Other':a.title
    const next={...a,guid,title,link:variant==='different link'?guid+'/other':guid,
      contentFingerprint:RssParser.generateFingerprint(title,'','')}
    assert.equal(await b.insertArticleIfAbsent(next,'feed'),variant!=='same')
    if(expired&&variant==='same')assert.equal(db.prepare('select isRead from rss_pending_reads where articleKey=?').get(guid).isRead,1)
    else assert.equal(db.prepare('select isRead from rss_articles where guid=?').get(guid).isRead,variant==='same'?1:0)
  }
})

test('RSS carries identity through sequential corrections and a first DOI with HTTP upgrade',async t=>{
  for(const expired of [true,false])for(const correction of [true,false]){
    const {db,DBHelper:b,RssParser}=rssSyncPage(t)
    await b.migrateRssUniqueness()
    const first=rssRdfPaper(RssParser,1),next={...first,guid:first.guid.replace('http:','https:')}
    assert.ok(await b.insertArticleIfAbsent(correction?first:{...first,doi:''},'feed'))
    await b.updateArticleReadStatus(1,true)
    if(correction){
      next.title+=' revised'
      next.contentFingerprint=RssParser.generateFingerprint(next.title,'','')
      assert.equal(await b.insertArticleIfAbsent(next,'feed'),false)
      next.guid+='/revision'
      next.link+='/revision'
    }
    if(expired){
      db.exec('update rss_articles set dateAdded=1')
      await b.cleanupAllExpiredArticles()
    }
    assert.equal(await b.insertArticleIfAbsent(next,'feed'),false)
    assert.equal(await b.insertArticleIfAbsent(next,'feed'),false)
    assert.deepEqual(db.prepare('select doi,isRead from rss_articles').all().map(row=>Object.values(row)),
      expired?[]:[[first.doi,1]])
    assert.ok(await b.insertArticleIfAbsent(rssRdfPaper(RssParser,2),'feed'))
  }
})

test('RSS expiry before first upload preserves new explicit reads without a deferred predecessor',async t=>{
  for(const stamp of [0,230]){
    const a=rssRoundTripReplica(t,200,false,50),b=rssRoundTripReplica(t,210,true,50),c=rssRoundTripReplica(t,210,true,50)
    b.db.prepare('update rss_articles set readModifiedAt=?,dateAdded=?').run(stamp,Date.now()-10*86400000)
    c.db.exec('update rss_articles set readModifiedAt=120')
    await relayRssArchive(a,b)
    await b.DBHelper.updateArticleReadStatus(1,true)
    const edited=b.db.prepare('select isRead,readModifiedAt from rss_articles').get()
    await b.DBHelper.cleanupAllExpiredArticles()
    assert.equal(b.db.prepare('select count(*) n from rss_articles').get().n,0)
    assert.deepEqual(b.db.prepare('select isRead,readModifiedAt from rss_pending_reads').get(),edited)
    await a.DBHelper.repairSurvivingFeedsUnlocked()
    await relayRssArchive(a,b)
    await relayRssArchive(b,c)
    assert.deepEqual(c.db.prepare('select isRead,readModifiedAt from rss_articles').get(),edited)
  }
})

test('RSS deferred edits survive eviction and correction without leaking old choices to a third device',async t=>{
  for(const mode of ['correct','confirm','rollback','unread']){
    const a=rssRoundTripReplica(t,200,false,50),b=rssRoundTripReplica(t,210,true,50),c=rssRoundTripReplica(t,210,true,50)
    const read=mode!=='unread'
    if(!read)for(const replica of [a,b,c])replica.db.exec('update rss_feeds set unreadRetentionDays=3, readRetentionDays=30')
    b.db.prepare('update rss_articles set isRead=?,readModifiedAt=150,dateAdded=?').run(read?0:1,Date.now()-10*86400000)
    c.db.prepare('update rss_articles set isRead=?,readModifiedAt=120').run(read?1:0)
    await relayRssArchive(a,b)
    await b.DBHelper.updateArticleReadStatus(1,read)
    const edited=b.db.prepare('select isRead,readModifiedAt from rss_articles').get()
    assert.ok(edited.readModifiedAt>150)
    if(mode==='rollback'){
      b.db.exec("create trigger fail_expiry before delete on rss_articles begin select raise(abort,'expiry'); end")
      await assert.rejects(b.DBHelper.cleanupAllExpiredArticles())
      assert.equal(b.db.prepare('select readModifiedAt from rss_deferred_reads').get().readModifiedAt,150)
      assert.deepEqual(b.db.prepare('select isRead,readModifiedAt from rss_articles').get(),edited)
      b.db.exec('drop trigger fail_expiry')
    }
    await b.DBHelper.cleanupAllExpiredArticles()
    assert.equal(b.db.prepare('select count(*) n from rss_articles').get().n,0)
    assert.deepEqual(b.db.prepare('select isRead,readModifiedAt from rss_deferred_reads').get(),edited)
    if(mode==='confirm')await b.DBHelper.commitArchiveSubscriptions([],[],[],new Map(),[
      {url:'feed',active:true,changedAt:320,resetAt:200}])
    await a.DBHelper.repairSurvivingFeedsUnlocked()
    await relayRssArchive(a,b)
    assert.equal(b.db.prepare('select count(*) n from rss_deferred_reads').get().n,0)
    const pending=b.db.prepare('select isRead,readModifiedAt from rss_pending_reads').get()
    if(mode==='confirm')assert.equal(pending,undefined)
    else {
      assert.deepEqual(pending,edited)
      await relayRssArchive(b,c)
      assert.deepEqual(c.db.prepare('select isRead,readModifiedAt from rss_articles').get(),edited)
    }
  }
})

async function migrationAfterMissingSource(t){
  const f=legacyMigrationFixture(t)
  const {add,files,stats,db,run,D}=f
  D.recordCloudSyncEvent=noop
  D.notifyLibraryChangedForSync=noop
  add(71,'legacy/read.pdf')
  stats.failures=1
  assert.equal(await run(),0)
  const source='/private/legacy/read.pdf',bytes=files.get(source)
  files.delete(source)
  for(let i=0;i<2;i++)assert.equal(await run(),0)
  assert.equal(db.prepare('SELECT count(*) n FROM migration_recoveries').get().n,1)
  return {...f,source,bytes,copy:'/private/Storage/00000001/read.pdf'}
}

test('legacy migration rechecks an automatic recovery after the original is restored from trash',async t=>{
  const {run,db,files,D,M,source,bytes,stats}=await migrationAfterMissingSource(t)
  await D.moveLiteratureItemToTrash(71)
  assert.equal(await run(),0)
  assert.ok(stats.done)
  assert.equal(await M.needsMigration(),false)
  files.set(source,bytes)
  await D.restoreLiteratureItemFromTrash(71)
  assert.ok(await M.needsMigration())
  assert.equal(await run(),1)
  assert.equal((await D.queryPrimaryAttachment(71)).id,'00000001')
  assert.equal(stats.copies,1)
  assert.equal(db.prepare('SELECT count(*) n FROM local_articles').get().n,1)
  assert.equal(await M.needsMigration(),false)
})

test('legacy migration still retries the restored source when the separate recovery was edited',async t=>{
  const {run,db,files,D,M,source,bytes,copy}=await migrationAfterMissingSource(t)
  await D.moveLiteratureItemToTrash(71)
  db.exec("UPDATE local_articles SET title='Keep my edit' WHERE id<>71")
  await run()
  assert.equal(await M.needsMigration(),false)
  files.set(source,bytes)
  await D.restoreLiteratureItemFromTrash(71)
  assert.ok(await M.needsMigration())
  assert.equal(await run(),1)
  assert.equal((await D.queryPrimaryAttachment(71)).id,'00000002')
  assert.equal(db.prepare('SELECT title FROM local_articles WHERE id<>71').get().title,'Keep my edit')
  assert.deepEqual(files.get(copy),bytes)
  assert.equal(await M.needsMigration(),false)
})

for(const failure of ['resolve','hash']){
  test('legacy migration preserves an inaccessible recovery and copies the returned source on '+failure+' failure',async t=>{
    const {db,files,D,M,source,bytes,run,copy,StorageService}=await migrationAfterMissingSource(t)
    files.set(source,bytes)
    const method=failure==='resolve'?'resolveIncomingFilePath':'sha256File'
    const original=StorageService[method]
    StorageService[method]=(p,...args)=>{
      if(p.includes('/00000001/'))throw Error('EACCES')
      return original(p,...args)
    }
    assert.equal(await run(),1)
    assert.equal((await D.queryPrimaryAttachment(71)).id,'00000002')
    assert.deepEqual(files.get('/private/Storage/00000002/read.pdf'),bytes)
    assert.deepEqual(files.get(copy),bytes)
    const recovery=db.prepare('SELECT filePath,fileType FROM local_articles WHERE id<>71').get()
    assert.equal('/private/'+recovery.filePath,copy)
    assert.equal(recovery.fileType,'pdf-fragment-known')
    assert.ok(await D.migrationIdReserved('00000001'))
    assert.equal(await M.needsMigration(),false)
  })
}

test('legacy migration releases a shared source after a different owner finishes the last retry',async t=>{
  const {add,files,db,run,D,M}=legacyMigrationFixture(t)
  const path='/private/Storage/abcdefab/read.pdf'
  add(71,path)
  add(72,path)
  db.exec("CREATE TRIGGER reject BEFORE INSERT ON attachments WHEN NEW.itemId=72 BEGIN SELECT RAISE(ABORT,'busy');END")
  assert.equal(await run(),1)
  assert.ok(files.has(path))
  assert.equal(db.prepare('SELECT itemId FROM migration_retained_files WHERE path=?').get(path).itemId,71)
  db.exec('DROP TRIGGER reject')
  assert.ok(await M.needsMigration())
  assert.equal(await run(),1)
  assert.equal(files.has(path),false)
  assert.equal(await D.migrationIdReserved('abcdefab'),false)
  assert.equal(db.prepare('SELECT count(*) n FROM attachments').get().n,2)
})

test('legacy migration recognizes a nested retained folder even with a relative journal path',async t=>{
  const f=legacyMigrationFixture(t)
  const {files,db,D,context}=f
  const path='Storage/temp_abc/sub/Storage/1234abcd/data.pdf'
  files.set('/private/'+path,Buffer.alloc(500))
  for(const name of ['','/sub','/sub/Storage'])files.set('/private/Storage/temp_abc'+name+'/other.pdf',Buffer.alloc(100))
  db.exec("CREATE TABLE migration_retained_files(path TEXT PRIMARY KEY,id TEXT,itemId INTEGER)")
  db.prepare("INSERT INTO migration_retained_files(path,id,itemId) VALUES(?,'1234abcd',71)").run(path)
  await D.prepareMigrationCopies()
  assert.ok(await D.migrationIdReserved('temp_abc'))
  assert.equal(await sandboxCleanup(f).cleanupOrphanedPrivateStorage(context),0)
  assert.ok(files.has('/private/'+path))
})

for(const mode of ['own alias','different bytes','other owner','journal','changed primary','late owner']){
  test('legacy migration scopes private cleanup to a verified external primary after a round trip: '+mode,async t=>{
    const f=legacyMigrationFixture(t)
    const {add,files,D,context,db}=f
    const relative='Storage/abcdefab/read.pdf',path='/private/'+relative,external='/A/Group/abcdefab/read.pdf'
    add(71,relative)
    if(mode==='other owner')add(72,relative,601,1)
    await D.prepareMigrationCopies()
    files.set(external,Buffer.from(files.get(path)))
    if(mode==='different bytes')files.get(external)[32]=97
    db.exec("INSERT INTO attachments(id,itemId,fileName,relativePath,fileSize,isPrimary,createdTime) "+
      "VALUES('abcdefab',71,'read.pdf','Storage/abcdefab/read.pdf',601,1,1)")
    if(mode==='journal')db.prepare("INSERT INTO migration_retained_files(path,id,itemId) VALUES(?,'abcdefab',71)").run(path)
    const row=await D.queryPrimaryAttachment(71)
    if(mode==='changed primary')db.exec('UPDATE attachments SET isPrimary=0')
    const S=sandboxCleanup(f)
    Object.assign(S,{isExternalStorage:()=>true,resolveExternalAttachmentPath:()=>external,
      filesMatchBySha256:(a,b)=>{
        if(mode==='late owner')db.exec("INSERT OR IGNORE INTO local_articles(id,title,filePath,deletedAt) "+
          "VALUES(72,'late','Storage/abcdefab/read.pdf',1)")
        return files.get(a).equals(files.get(b))
      }})
    assert.equal(await S.removePrivateAttachmentCopy(row,context),mode!=='different bytes')
    await S.cleanupOrphanedPrivateStorage(context)
    assert.equal(files.has(path),mode!=='own alias')
    assert.equal(files.get(external).length,601)
  })
}

async function migrationWithPrivateAlias(t,root) {
  const f=storageMigration(t,root)
  const {b,ctx,row,dir,marker,docs,dest,index}=f
  await b.store.executeSql("INSERT INTO local_articles(id,filePath,fileType) VALUES(1,'Storage/abcdefab/main.pdf','pdf')")
  await b.store.executeSql("INSERT INTO attachments(id,itemId,fileName,relativePath,fileSize,isPrimary,createdTime) "+
    "VALUES('abcdefab',1,'main.pdf','Storage/abcdefab/main.pdf',320,1,1)")
  await b.prepareMigrationCopies()
  await index()
  const local=ctx.filesDir+'/'+row.relativePath
  docs.set(local,'T'.repeat(320))
  docs.set(dest,docs.get(local))
  docs.set(dir+'/metadata.json',marker)
  return {...f,local}
}

for(const change of ['new pin','new size','new owner time','last block','release','empty mirror','empty staging',
  'nested root','nested trash','new staging conflict','immediate edit','immediate conflict','copied edit','empty trash',
  'second interruption','empty both','immediate late edit','immediate owner change','late staging edit',
  'trashed empty staging','trashed empty trash','trashed empty both','trashed empty mirror',
  'immediate last block','immediate candidate block','stale trash','stale legacy','stale incoming',
  'stale legacy dot','stale trash repeated','stale legacy parent','stale trash inside wrapper',
  'isolated edit','isolated size','isolated denied','retirement digest','retirement final read',
  'retirement saved edit','retirement retry','retirement incoming sibling','retirement trash sibling']){
  test('retained PDF publication keeps the checked version: '+change,async t=>{
    const root=change.startsWith('nested')?'/mock/Storage/abcdef1a':'/mock'
    const {b,ctx,row,docs,fs,inc,dest,local,restart}=await migrationWithPrivateAlias(t,root)
    const size=row.fileSize=256*1024+5
    const bytes='T'.repeat(size),edit='U'+bytes.slice(1)
    const hash=value=>require('crypto').createHash('sha256').update(value).digest('hex')
    row.createdTime=1
    row.promotionDigest=hash(bytes)
    await b.safeExecuteSql('UPDATE attachments SET fileSize=?,promotionDigest=? WHERE id=?',[size,row.promotionDigest,row.id])
    docs.delete(local)
    docs.delete(dest)
    const isolated=(['nested trash','stale incoming'].includes(change)?
      inc.replace('.citeora-incoming','.citeora-trash'):inc)+'.citeora-recovery-123-0'
    docs.set(isolated,bytes)
    const journal=change==='stale legacy dot'?isolated.replace('/mock/','/mock/./'):
      change==='stale trash repeated'?isolated.replace('/mock/','/mock//'):
      change==='stale legacy parent'?isolated.replace('/mock/','/mock/tmp/../'):
      change==='stale trash inside wrapper'?isolated.replace('/abcdefab/','/./abcdefab//'):isolated
    await b.retainMigrationFallback(journal,row,row.promotionDigest)
    assert.ok((await b.migrationReservedPaths(row.id)).has(journal))
    const st=restart(),stat=fs.statSync,read=st.sha256File
    fs.statSync=p=>({...stat(p),ctime:9,mtime:9,ino:p===dest?1:2})
    const open=fs.openSync
    fs.openSync=(p,mode)=>p.includes('metadata.json')?open(p,mode):{fd:{path:p,offset:0}}
    let injected=false,reads=0
    fs.read=async(fd,buf)=>{
      const count=Buffer.from(docs.get(fd.path)).copy(Buffer.from(buf),0,fd.offset)
      fd.offset+=count
      if(['immediate last block','immediate candidate block'].includes(change)&&++reads===3){
        // The first 256 KiB have already been compared in both files.
        injected=true
        docs.set(change==='immediate last block'?inc:isolated,edit)
      }
      return count
    }
    if(change==='empty mirror'||change==='empty both')docs.set(dest,'')
    if(change==='empty staging'||change==='empty both')docs.set(inc,'')
    if(change==='empty trash')docs.set(inc.replace('.citeora-incoming','.citeora-trash'),'')
    const trash=inc.replace('.citeora-incoming','.citeora-trash')
    if(change.startsWith('stale ')){
      const empty=change==='stale incoming'?trash:inc
      const stale=change==='stale incoming'?inc:change.startsWith('stale trash')?trash:root+'/'+row.relativePath
      docs.set(empty,'')
      docs.set(stale,edit)
      for(let attempt=0;attempt<2;attempt++){
        await restart().syncLibraryStructure(ctx)
        assert.equal(restart().resolveAttachmentPath(row,ctx),dest)
        assert.ok(docs.get(dest)===bytes)
        assert.equal(hash(docs.get(dest)),row.promotionDigest)
        assert.equal(docs.get(empty),'')
        assert.ok(docs.get(stale)===edit)
      }
      assert.equal(docs.has(isolated),false)
      assert.equal(await b.retainedMigrationPath(journal),false)
      return
    }
    if(change.startsWith('isolated ')){
      docs.set(dest,bytes)
      const other=change==='isolated size'?edit.slice(1):edit
      docs.set(isolated,other)
      for(let attempt=0;attempt<2;attempt++){
        const next=restart()
        if(change==='isolated denied'){
          const hash=next.sha256File
          next.sha256File=p=>{if(p===isolated)throw Error('offline');return hash(p)}
        }
        assert.equal(await next.syncLibraryStructure(ctx),change!=='isolated denied')
        assert.ok(docs.get(dest)===bytes&&docs.get(isolated)===other)
        assert.ok(await b.retainedMigrationPath(isolated))
      }
      return
    }
    if(change.startsWith('retirement ')){
      if(change==='retirement retry')docs.set(dest,bytes)
      const sibling=change.endsWith(' sibling')?(change.includes('trash')?trash:inc):''
      if(sibling)docs.set(sibling,bytes)
      let saved='',lateReads=0
      const compare=st.filesMatchBySha256,readBlock=fs.read
      st.filesMatchBySha256=async(p,q)=>{
        const same=await compare(p,q)
        if(same&&q===dest&&p!==isolated&&p.includes('.citeora-recovery-')){
          if(sibling&&await b.retainedMigrationPath(isolated))return same
          saved=p
          if(sibling||change==='retirement digest'||change==='retirement retry'){
            docs.set(dest,edit)
            injected=true
          }
        }
        return same
      }
      fs.read=async(fd,buf)=>{
        const count=await readBlock(fd,buf)
        if(saved&&!injected&&++lateReads===3){
          docs.set(change==='retirement saved edit'?saved:dest,edit)
          injected=true
        }
        return count
      }
      assert.equal(await st.syncLibraryStructure(ctx),false)
      assert.ok(injected)
      if(sibling){
        assert.ok(!docs.has(isolated)&&!await b.retainedMigrationPath(isolated))
        assert.ok(docs.get(sibling)===bytes&&docs.get(dest)===edit)
        docs.set(dest,bytes)
        assert.ok(await restart().syncLibraryStructure(ctx))
        assert.ok(!docs.has(sibling)&&docs.get(dest)===bytes)
        return
      }
      const savedChanged=change==='retirement saved edit'
      assert.ok(docs.get(isolated)===(savedChanged?edit:bytes))
      assert.ok(docs.get(dest)===(savedChanged?bytes:edit))
      assert.ok(await b.retainedMigrationPath(isolated))
      docs.set(dest,bytes)
      assert.ok(await restart().syncLibraryStructure(ctx))
      assert.equal(docs.has(isolated),savedChanged)
      assert.equal(await b.retainedMigrationPath(isolated),savedChanged)
      return
    }
    if(change.startsWith('trashed ')){
      b.queryLiteratureItemsKeysetPage=()=>[]
      b.queryTrashedLiteratureItemsPage=offset=>offset?[]:[{id:row.itemId}]
      b.queryAttachmentsByItemId=()=>[row]
      b.queryLiteratureItemDeletionStates=()=>new Map([[row.itemId,1]])
      const placeholders=change==='trashed empty both'?[inc,trash]:change==='trashed empty staging'?[inc]:
        change==='trashed empty mirror'?[dest]:[trash]
      for(const path of placeholders)docs.set(path,'')
      for(let attempt=0;attempt<2;attempt++){
        assert.ok(await restart().syncLibraryStructure(ctx))
        assert.ok(docs.get(restart().resolveAttachmentPath(row,ctx))===bytes)
        for(const path of placeholders)assert.equal(docs.get(path),'')
      }
      assert.equal(docs.has(isolated),false)
      assert.equal(await b.retainedMigrationPath(isolated),false)
      return
    }
    if(change==='late staging edit')docs.set(inc,bytes)
    if(change.startsWith('new ')&&change!=='new staging conflict'){
      const get=b.queryCollectionIdsByArticleIds
      b.queryCollectionIdsByArticleIds=async(...args)=>{
        const [column,value]=change==='new pin'?['promotionDigest',hash(edit)]:
          change==='new size'?['fileSize',size+1]:['createdTime',2]
        await b.safeExecuteSql('UPDATE attachments SET '+column+'=? WHERE id=?',[value,row.id])
        injected=true
        return get(...args)
      }
    }
    if(change==='release'){
      const release=b.releaseMigrationFallback
      b.releaseMigrationFallback=async p=>{
        await release(p)
        if(p!==isolated)return
        injected=true
        docs.set(inc,edit)
      }
    }
    st.sha256File=async(p,...args)=>{
      const digest=await read(p,...args)
      if(!injected&&p===inc&&change==='immediate owner change'){
        injected=true
        await b.safeExecuteSql('UPDATE attachments SET promotionDigest=? WHERE id=?',[hash(edit),row.id])
      }
      if(!injected&&((p===isolated&&docs.has(inc)&&change==='immediate late edit')||
        (p===inc&&['late staging edit','immediate conflict'].includes(change)))){
        injected=true
        docs.set(inc,edit)
      }
      if(p===isolated&&!injected&&['last block','new staging conflict','immediate edit'].includes(change)){
        injected=true
        docs.set(change==='new staging conflict'?inc:isolated,edit)
      }
      return digest
    }
    if(change==='copied edit'){
      const copy=fs.copyFile
      fs.copyFile=async(p,q)=>{
        if(p===isolated){injected=true;docs.set(p,edit)}
        await copy(p,q)
      }
    }
    if(change==='second interruption'){
      const move=fs.moveFileSync
      fs.moveFileSync=(from,to,n)=>{
        move(from,to,n)
        if(from===isolated){injected=true;throw Error('offline after moving a retained copy')}
      }
      assert.equal(await st.syncLibraryStructure(ctx),false)
      assert.ok(injected)
      docs.delete(dest)
      fs.moveFileSync=move
      assert.ok(await restart().syncLibraryStructure(ctx))
      assert.equal(docs.get(restart().resolveAttachmentPath(row,ctx))===bytes,true)
      return
    }
    if(change.startsWith('immediate')){
      assert.equal(await st.restoreRetainedDuplicate(row),'')
      assert.ok(injected)
      const editedCandidate=change==='immediate candidate block'
      assert.equal(docs.get(inc),change==='immediate edit'?undefined:
        (change==='immediate owner change'||editedCandidate)?bytes:edit)
      assert.equal(docs.get(isolated),change==='immediate edit'||editedCandidate?edit:bytes)
      assert.ok(await b.retainedMigrationPath(isolated))
      await restart().syncLibraryStructure(ctx)
      if(editedCandidate){
        assert.ok(docs.get(dest)===bytes)
        assert.ok(docs.get(isolated)===edit)
      }else assert.equal(docs.has(dest),false)
      return
    }
    const synced=await st.syncLibraryStructure(ctx)
    if(change.startsWith('new ')||change==='last block'||change==='copied edit'||change==='late staging edit'){
      assert.ok(injected)
      assert.equal(docs.has(dest),false)
      assert.equal(docs.get(isolated),['last block','copied edit'].includes(change)?edit:bytes)
      assert.ok(await b.retainedMigrationPath(isolated))
      if(change==='new staging conflict'||change==='late staging edit')assert.equal(docs.get(inc),edit)
      return
    }
    if(change==='release'){
      assert.ok(injected)
      assert.equal(docs.get(inc),edit)
    }
    if(change==='empty mirror'||change==='empty both')assert.equal(docs.get(dest),'')
    if(change==='empty staging'||change==='empty both')assert.equal(docs.get(inc),'')
    if(change==='empty trash')assert.equal(docs.get(inc.replace('.citeora-incoming','.citeora-trash')),'')
    if(change.startsWith('empty')){
      assert.ok(synced)
      assert.ok(await restart().syncLibraryStructure(ctx))
    }
    assert.equal(docs.get(restart().resolveAttachmentPath(row,ctx))===bytes,true)
    assert.equal(docs.has(isolated),false)
    assert.equal(await b.retainedMigrationPath(isolated),false)
  })
}

for(const order of ['cleanup before commit','cleanup after commit','migration first']){
  test('sandbox migration protects the selected primary from concurrent private cleanup, '+order,async t=>{
    const {st,row,ctx,docs,dest,local}=await migrationWithPrivateAlias(t)
    const compare=st.filesMatchBySha256
    let release,started,running,paused=false,resumed=false
    const hold=new Promise(r=>release=r),ready=new Promise(r=>started=r)
    st.filesMatchBySha256=async(p,q)=>{
      const result=await compare(p,q)
      if(!paused && p===dest && q===local){
        paused=true
        started()
        await hold
      }else if(!resumed && (order==='cleanup before commit' ? p===dest && q===local :
        order==='cleanup after commit' && p===local && q===dest)){
        resumed=true
        release()
        await running
      }
      return result
    }
    const migrate=()=>st.migrateToSandbox(ctx),clean=()=>st.cleanupOrphanedPrivateStorage(ctx)
    if(order==='migration first'){
      running=migrate()
      await ready
      await clean()
      release()
    }else{
      running=clean()
      await ready
      const switching=migrate()
      await running
      running=switching
      assert.ok(resumed)
    }
    const result=await running
    assert.ok(result.success)
    assert.equal(docs.get(local),'T'.repeat(320))
    assert.equal(st.resolveAttachmentPath(row,ctx),local)
    assert.equal(docs.has(dest),false)
    assert.ok(result.oldDataRemoved)
  })
}

test('legacy migration finds an article restored after the first migration skipped trash',async t=>{
  const {add,D,M,run,stats}=legacyMigrationFixture(t)
  D.recordCloudSyncEvent=noop
  D.notifyLibraryChangedForSync=noop
  add(71,'legacy/read.pdf')
  await D.moveLiteratureItemToTrash(71)
  add(75,'legacy/other.pdf')
  assert.ok(await M.needsMigration())
  assert.equal(await run(),1)
  assert.ok(stats.done)
  assert.equal(await M.needsMigration(),false)
  await D.restoreLiteratureItemFromTrash(71)
  assert.ok(await M.needsMigration())
  assert.equal(await run(),1)
  assert.ok(await D.queryPrimaryAttachment(71))
  assert.equal(await M.needsMigration(),false)
})

test('final cleanup fails closed and closes both handles on provider read and close errors',async t=>{
  const {st,fs,docs,dest,local}=await migrationWithPrivateAlias(t)
  for(const failure of ['open','read','close']){
    const closed=[]
    fs.openSync=path=>{
      if(failure==='open' && path===local)throw Error('offline')
      return {fd:path}
    }
    fs.readSync=(path,buffer)=>{
      if(failure==='read' && path===local)throw Error('permission changed')
      return Buffer.from(docs.get(path)).copy(Buffer.from(buffer))
    }
    fs.closeSync=file=>{
      closed.push(file.fd)
      if(failure==='close' && file.fd===local)throw Error('close failed')
    }
    assert.equal(await st.sameCleanupBytes(dest,local,320),false)
    assert.deepEqual(closed,failure==='open'?[dest]:[local,dest])
  }
})

for(const change of ['permission revoked','same-size edit','edit during owner lookup','unchanged']){
  test('private cleanup checks the live external copy before deletion, '+change,async t=>{
    const {st,ctx,docs,dest,local,b}=await migrationWithPrivateAlias(t)
    const reserved=b.migrationReservedPaths
    b.migrationReservedPaths=async(...args)=>{
      const paths=await reserved(...args)
      if(change==='edit during owner lookup')docs.set(local,'U'.repeat(320))
      return paths
    }
    const compare=st.filesMatchBySha256
    let checked=false
    st.filesMatchBySha256=async(p,q)=>{
      const match=await compare(p,q)
      if(!checked && p===dest && q===local){
        checked=true
        if(change==='permission revoked')st.externalPermissionHealthy=false
        if(change==='same-size edit')docs.set(local,'U'.repeat(320))
      }
      return match
    }
    await st.cleanupOrphanedPrivateStorage(ctx)
    assert.ok(checked)
    assert.equal(docs.has(local),change!=='unchanged')
    assert.equal(docs.get(dest),'T'.repeat(320))
  })
}

for(const change of ['sandbox missing','external edited']){
test('sandbox migration keeps the external original during mirror verification, '+change,async t=>{
  const {st,ctx,docs,dest,local}=await migrationWithPrivateAlias(t)
  const compare=st.filesMatchBySha256
  st.filesMatchBySha256=async(p,q)=>{
    const match=await compare(p,q)
    if(p===local && q===dest){
      if(change==='sandbox missing')docs.delete(local)
      else docs.set(dest,'U'.repeat(320))
    }
    return match
  }
  const result=await st.migrateToSandbox(ctx)
  assert.equal(docs.has(local),change!=='sandbox missing')
  assert.equal(docs.get(dest),(change==='sandbox missing'?'T':'U').repeat(320))
  assert.equal(result.success,change!=='sandbox missing')
  assert.equal(result.oldDataRemoved,false)
})
}

test('sandbox migration releases the cleanup guard after a failed verification',async t=>{
  const {st,ctx,docs,dest,local}=await migrationWithPrivateAlias(t)
  docs.set(local,'U'.repeat(320))
  assert.equal((await st.migrateToSandbox(ctx)).success,false)
  assert.ok(st.isExternalStorage())
  assert.equal(docs.get(local),'U'.repeat(320))
  docs.set(local,docs.get(dest))
  await st.cleanupOrphanedPrivateStorage(ctx)
  assert.equal(docs.has(local),false)
  assert.equal(docs.get(dest),'T'.repeat(320))
})

for(const changed of [true,false]){
  test('private cleanup compares a partial final block after the owner lookup, changed: '+changed,async t=>{
    const {st,ctx,docs,dest,local,b,fs,row}=await migrationWithPrivateAlias(t)
    row.fileSize=256*1024+3
    docs.set(local,'T'.repeat(row.fileSize))
    docs.set(dest,docs.get(local))
    fs.openSync=p=>({fd:{path:p,offset:0}})
    fs.read=async(fd,buf)=>{
      const count=Buffer.from(docs.get(fd.path)).copy(Buffer.from(buf),0,fd.offset)
      fd.offset+=count
      return count
    }
    const reserved=b.migrationReservedPaths
    b.migrationReservedPaths=async(...args)=>{
      const paths=await reserved(...args)
      if(changed)docs.set(local,docs.get(local).slice(0,-1)+'U')
      return paths
    }
    assert.equal(await st.removePrivateAttachmentCopy(row,ctx),!changed)
    assert.equal(docs.has(local),changed)
    assert.equal(docs.get(dest).length,row.fileSize)
  })
}

for (const variant of ['sandbox','external','unreadable','failed transaction']) {
  test('legacy root switch preserves a trashed source and an unrelated same-name file: '+variant,async t=>{
    const {st,b,ctx,fs,docs,index}=storageMigration(t)
    const {add,D,M,files,stats,context,run,StorageService,db,fs:legacyFs}=legacyMigrationFixture(t)
    Object.assign(legacyFs,{WhenceType:{SEEK_SET:0},lseek:(fd,n)=>fd.offset=n})
    D.recordCloudSyncEvent=noop
    D.notifyLibraryChangedForSync=noop
    const trash=load(source('services/TrashService'),{hilog,DBHelper:D,StorageService},'TrashService')
    const external=variant==='external'
    const old='/mock/legacy/read.pdf',local='/private/legacy/read.pdf'
    const collision=external?'/next/legacy/read.pdf':local
    add(71,'legacy/read.pdf')
    const bytes=files.get(local)
    files.delete(local)
    if(variant!=='unreadable'){
      files.set(old,bytes)
      docs.set(old,bytes)
    }
    const different=Buffer.from(bytes)
    different[25]=98
    files.set(collision,different)
    docs.set(collision,different)
    await D.moveLiteratureItemToTrash(71)
    stats.done=true
    D.store.batchInsert=(table,rows)=>rows.forEach(row=>D.store.insert(table,row))
    D.store.querySqlSync=D.store.querySql
    b.store=D.store
    b.queryAllAttachments=()=>db.prepare('SELECT * FROM attachments').all()
    b.queryAllAttachmentsAfterId=()=>[]
    b.queryLiteratureItemsKeysetPage=()=>[]
    await index([])
    StorageService.resolveLegacyFilePath=(...a)=>st.resolveLegacyFilePath(...a)
    fs.copyFile=(p,q)=>{
      docs.set(q,docs.get(p))
      files.set(q,Buffer.from(docs.get(p)))
    }
    const move=fs.moveFileSync
    fs.moveFileSync=(p,q,mode)=>{
      move(p,q,mode)
      files.set(q,files.get(p))
      files.delete(p)
    }
    if(variant==='failed transaction')db.exec("CREATE TRIGGER reject_switch BEFORE UPDATE OF filePath "+
      "ON local_articles BEGIN SELECT RAISE(ABORT,'busy');END")
    const result=external?await st.migrateStorageLocation('/next',ctx):await st.migrateToSandbox(ctx)
    const path=db.prepare('SELECT filePath FROM local_articles WHERE id=71').get().filePath
    assert.deepEqual(docs.get(collision),different)
    if(variant==='unreadable'||variant==='failed transaction'){
      assert.equal(result.success,false)
      assert.ok(st.isExternalStorage())
      assert.equal(path,'legacy/read.pdf')
      assert.equal([...docs.keys()].filter(p=>p.startsWith('/private/Storage/')).length,0)
      return
    }
    assert.ok(result.success)
    assert.equal(result.migrated,1)
    assert.equal(result.oldDataRemoved,false)
    assert.match(path,/^Storage\/[0-9a-f]{8}\/read\.pdf$/)
    assert.ok(await trash.restore(71,context))
    assert.ok(await M.needsMigration())
    const resolved=st.resolveLegacyFilePath(path,context,'',false,71)
    assert.deepEqual(docs.get(resolved),bytes)
    if(!external){
      assert.equal(await run(),1)
      const attachment=await D.queryPrimaryAttachment(71)
      assert.deepEqual(files.get('/private/'+attachment.relativePath),bytes)
      assert.equal(await M.needsMigration(),false)
      assert.deepEqual(files.get(collision),different)
    }
    assert.deepEqual(docs.get(old),bytes)
  })
}

for(const variant of ['insert','delete','replace','missing target','missing source']){
  test('migration commit rechecks attachment membership and both files: '+variant,async t=>{
    const {st,row,b,ctx,docs,dest,local}=await migrationWithPrivateAlias(t)
    const D=load(source('model/DBHelper'),{hilog,ReadStatus,Attachment:class {},
      relationalStore:{RdbPredicates,SecurityLevel:{},ConflictResolution:{}}},'DBHelper')
    D.store=b.store
    D.store.query=(p,columns)=>D.store.querySql('SELECT '+columns.join(',')+' FROM '+p.table,[])
    b.queryAllAttachments=()=>D.queryAllAttachments()
    const compare=st.filesMatchBySha256
    const newFile='/mock/.citeora-incoming/aaaa1111/second.pdf'
    const Attachment=load(source('model/Attachment'),{},'Attachment')
    const second=Object.assign(new Attachment(),row,{id:'aaaa1111',itemId:2,fileName:'second.pdf',
      relativePath:'Storage/aaaa1111/second.pdf'})
    await b.store.executeSql("INSERT INTO local_articles(id,filePath,fileType) VALUES(2,'','pdf')")
    b.recordCloudSyncEvent=noop
    b.notifyLibraryChangedForSync=noop
    let resume,ready
    const hold=new Promise(r=>resume=r),pause=new Promise(r=>ready=r)
    st.filesMatchBySha256=async(p,q)=>{
      const same=await compare(p,q)
      if(p===dest && q===local){ready();await hold}
      return same
    }
    const pending=st.migrateToSandbox(ctx)
    await pause
    if(variant==='insert'){
      docs.set(newFile,'X'.repeat(320))
      await b.insertAttachment(second)
    }
    if(variant==='delete')await b.store.executeSql("DELETE FROM attachments WHERE id='abcdefab'")
    if(variant==='replace')await b.store.executeSql("UPDATE attachments SET fileName='new.pdf' WHERE id='abcdefab'")
    if(variant==='missing target')docs.delete(local)
    if(variant==='missing source')docs.delete(dest)
    resume()
    const result=await pending
    assert.equal(result.success,false)
    assert.ok(st.isExternalStorage())
    if(variant==='insert')assert.equal(st.resolveAttachmentPath(second,ctx),newFile)
    if(variant!=='missing source')assert.equal(docs.get(dest),'T'.repeat(320))
    if(variant!=='missing target')assert.equal(docs.get(local),'T'.repeat(320))
  })
}

for(const change of ['none','new owner','sandbox','permission','read failure']){
  test('large private cleanup yields during reads and rechecks '+change,async t=>{
    const {st,ctx,docs,dest,local,b,fs,row}=await migrationWithPrivateAlias(t)
    row.fileSize=1024*1024+3
    docs.set(local,'T'.repeat(row.fileSize))
    docs.set(dest,docs.get(local))
    let reads=0,blocking=0,release,signal
    const wait=new Promise(r=>release=r),entered=new Promise(r=>signal=r)
    const locks=[]
    fs.openSync=p=>({fd:{path:p,offset:0},tryLock:exclusive=>locks.push([p,exclusive])})
    fs.readSync=()=>{blocking++;throw Error('synchronous read on large PDF')}
    fs.read=async(fd,buf)=>{
      if(++reads===1){signal();await wait}
      if(change==='read failure')throw Error('unavailable')
      const count=Buffer.from(docs.get(fd.path)).copy(Buffer.from(buf),0,fd.offset)
      fd.offset+=count
      return count
    }
    const running=st.removePrivateAttachmentCopy(row,ctx)
    await entered
    if(change==='new owner')await b.store.executeSql("INSERT INTO local_articles(id,filePath,deletedAt) "+
      "VALUES(72,'Storage/abcdefab/main.pdf',1)")
    if(change==='permission')st.externalPermissionHealthy=false
    let switching
    if(change==='sandbox')switching=st.migrateToSandbox(ctx)
    release()
    await running
    if(switching)assert.ok((await switching).success)
    assert.equal(blocking,0)
    assert.equal(docs.has(local),change!=='none')
    if(change!=='sandbox')assert.equal(docs.has(dest),true)
    // Five blocks per file, compared before and after the final digest.
    if(change==='none')assert.equal(reads,20)
    if(change==='none')assert.deepEqual(locks.map(x=>x[1]),[false,false])
  })
}

test('migration commit cannot replace the path of a newly imported primary',async t=>{
  const {D,db,add}=legacyMigrationFixture(t)
  D.recordCloudSyncEvent=noop
  add(71,'legacy/read.pdf')
  db.exec("INSERT INTO attachments(id,itemId,fileName,relativePath,fileSize,isPrimary,createdTime) "+
    "VALUES('11111111',71,'read.pdf','Storage/11111111/read.pdf',601,1,1)")
  await D.updateLocalArticleFilePath(71,'Storage/11111111/read.pdf','11111111')
  db.exec("UPDATE attachments SET isPrimary=0; "+
    "INSERT INTO attachments(id,itemId,fileName,relativePath,fileSize,isPrimary,createdTime) "+
    "VALUES('22222222',71,'new.pdf','Storage/22222222/new.pdf',601,1,1); "+
    "UPDATE local_articles SET filePath='Storage/22222222/new.pdf' WHERE id=71")
  await assert.rejects(D.updateLocalArticleFilePath(71,'Storage/11111111/read.pdf','11111111'))
  assert.equal(db.prepare('SELECT filePath FROM local_articles WHERE id=71').get().filePath,'Storage/22222222/new.pdf')
})

test('migration commit compensates a database failure after the preference flush',async t=>{
  const {st,row,b,ctx,docs,dest,local}=await migrationWithPrivateAlias(t)
  docs.delete(local)
  const commit=b.store.commit
  let failed=false
  b.store.commit=()=>{
    if(!st.isExternalStorage()&&!failed){
      failed=true
      throw Error('commit failure')
    }
    return commit()
  }
  const result=await st.migrateToSandbox(ctx)
  assert.ok(failed)
  assert.equal(result.success,false)
  assert.ok(st.isExternalStorage())
  assert.equal(st.resolveAttachmentPath(row,ctx),dest)
  assert.equal(docs.has(local),false)
  assert.equal(docs.get(dest),'T'.repeat(320))
})

for(const mode of ['sandbox','external','existing target']){
  test('storage rollback keeps the sole verified copy when the source vanishes, '+mode,async t=>{
    const {st,row,b,ctx,docs,dest,local}=await migrationWithPrivateAlias(t)
    docs.delete(local)
    const target=mode==='sandbox'?local:'/next/.citeora-incoming/abcdefab/main.pdf'
    if(mode==='existing target')docs.set(target,'B'.repeat(320))
    const compare=st.filesMatchBySha256
    st.filesMatchBySha256=async(p,q)=>{
      const result=await compare(p,q)
      if(result && p===dest && q===target)docs.delete(dest)
      return result
    }
    const result=mode==='sandbox'?await st.migrateToSandbox(ctx):await st.migrateStorageLocation('/next',ctx)
    assert.equal(result.success,false)
    assert.equal(docs.has(dest),false)
    assert.equal(docs.get(target),'T'.repeat(320))
    if(mode==='existing target')assert.ok([...docs.values()].includes('B'.repeat(320)))
    if(mode==='sandbox')assert.ok((await b.migrationReservedPaths(row.id)).has(local))
    await st.cleanupOrphanedPrivateStorage(ctx)
    assert.ok(docs.has(target))
  })
}

test('storage rollback cleans a failed short sandbox write so a second switch can succeed',async t=>{
  const {st,ctx,fs,docs,dest,local}=await migrationWithPrivateAlias(t)
  docs.delete(local)
  const copy=fs.copyFile
  fs.copyFile=async(p,q)=>{docs.set(q,docs.get(p).slice(0,120));throw Error('interrupted')}
  assert.equal((await st.migrateToSandbox(ctx)).success,false)
  assert.equal(docs.has(local),false)
  assert.equal(docs.get(dest),'T'.repeat(320))
  fs.copyFile=copy
  assert.ok((await st.migrateToSandbox(ctx)).success)
  assert.equal(docs.get(local),'T'.repeat(320))
})

test('legacy root switch retains the old sandbox source through a foreground orphan sweep',async t=>{
  const {st,b,ctx,docs,index}=storageMigration(t)
  b.queryAllAttachments=()=>[]
  b.queryAllAttachmentsAfterId=()=>[]
  b.queryLiteratureItemsKeysetPage=()=>[]
  b.queryAllLiteratureItemIds=()=>[71]
  b.store.query=(p,columns)=>b.store.querySql('SELECT '+columns.join(',')+' FROM '+p.table+' WHERE id=?',[p.filters.id])
  await index([])
  assert.ok((await st.migrateToSandbox(ctx)).success)
  await b.store.executeSql("INSERT INTO local_articles(id,filePath,fileType,deletedAt) "+
    "VALUES(71,'Storage/1234abcd/read.pdf','pdf',1)")
  const old='/private/Storage/1234abcd/read.pdf'
  docs.set(old,'T'.repeat(320))
  const result=await st.migrateStorageLocation('/next',ctx)
  assert.ok(result.success)
  assert.equal(result.oldDataRemoved,false)
  const target=[...docs.keys()].find(p=>p.startsWith('/next/')&&p.endsWith('/read.pdf'))
  assert.equal(docs.get(target),'T'.repeat(320))
  docs.delete(target)
  docs.set(old,'U'.repeat(320))
  st.removeDirectoryTree=(p,paths)=>st.removeDirectoryTreeAtDepth(p,0,paths)
  assert.ok((await b.migrationReservedPaths('1234abcd')).has(old))
  assert.equal(await st.cleanupOrphanedPrivateStorage(ctx),0)
  assert.equal(docs.get(old),'U'.repeat(320))
})

for(const change of ['external','private']){
  test('large private cleanup notices an edit to an already-read block with unchanged stat: '+change,async t=>{
    const {st,row,ctx,fs,docs,dest,local}=await migrationWithPrivateAlias(t)
    row.fileSize=256*1024+3
    docs.set(local,'T'.repeat(row.fileSize))
    docs.set(dest,docs.get(local))
    const stat=fs.statSync
    fs.statSync=p=>({...stat(p),ctime:9,mtime:9,ino:p===local?1:2})
    fs.openSync=p=>({fd:{path:p,offset:0}})
    let reads=0
    const edited=change==='private'?local:dest
    fs.read=async(fd,buf)=>{
      if(++reads===3){
        await Promise.resolve()
        docs.set(edited,'U'+docs.get(edited).slice(1))
      }
      const count=Buffer.from(docs.get(fd.path)).copy(Buffer.from(buf),0,fd.offset)
      fd.offset+=count
      return count
    }
    assert.equal(await st.removePrivateAttachmentCopy(row,ctx),false)
    assert.equal(docs.get(edited)[0],'U')
    assert.ok(docs.has(local)&&docs.has(dest))
  })
}

for(const stop of ['first preference','both preferences','database commit']){
  test('storage recovery uses SQLite commit as the durable boundary after '+stop,async t=>{
    const {st,restart,b,ctx,docs,prefs}=storageMigration(t)
    const relative='legacy/read.pdf',target='Storage/1234abcd/read.pdf'
    await b.store.executeSql("INSERT INTO local_articles(id,filePath,fileType,deletedAt) "+
      "VALUES(71,'legacy/read.pdf','pdf',1)")
    docs.set('/mock/'+relative,'original')
    docs.set('/private/'+relative,'unrelated')
    docs.set('/private/'+target,'copy')
    const committed=stop==='database commit'
    const switching=b.commitStorageSwitch(new Map([[71,relative]]),new Map([[71,target]]),
      new Map(),'external','/mock',async()=>{
        await prefs.setStorageModeAndWait('sandbox')
        if(stop==='first preference')throw Error('interruption')
        await prefs.setStorageUriAndWait('')
        if(!committed)throw Error('interruption')
      })
    if(committed)await switching
    else await assert.rejects(switching,/interruption/)
    assert.equal(st.isExternalStorage(),false)
    const active=restart()
    const oldUri=prefs.setStorageUriAndWait
    if(!committed){
      assert.deepEqual(await b.interruptedStorageSwitch(),['external','/mock'])
      prefs.setStorageUriAndWait=async()=>{throw Error('offline')}
      await assert.rejects(active.recoverInterruptedSwitch(),/offline/)
      assert.deepEqual(await b.interruptedStorageSwitch(),['external','/mock'])
      prefs.setStorageUriAndWait=oldUri
    }
    await active.recoverInterruptedSwitch()
    await active.recoverInterruptedSwitch()
    assert.deepEqual(await b.interruptedStorageSwitch(),[])
    assert.equal(active.isExternalStorage(),!committed)
    const path=(await b.legacyStoragePaths()).get(71)
    const selected=active.resolveLegacyFilePath(path,ctx,'',false,71)
    assert.equal(docs.get(selected),committed?'copy':'original')
    assert.equal(docs.get('/private/'+relative),'unrelated')
  })
}

for(const unavailable of [true,false]){
  test('storage recovery gates workspace readiness and foreground cleanup, unavailable: '+unavailable,async()=>{
    const app=new Map(),sequence=[]
    let resume,started
    const pending=new Promise(r=>resume=r),ready=new Promise(r=>started=r)
    const init=async()=>{}
    const Entry=load(source('entryability/EntryAbility').replace('export default class','class'),{
      hilog,UIAbility:class {},SecretStore:{init},TranslateManager:{init},DBHelper:{init},PreferencesUtil:{init},
      JournalAbbrevService:{init},AppStorage:{get:k=>app.get(k),setOrCreate:(k,v)=>app.set(k,v)},
      StorageService:{recoverInterruptedSwitch:async()=>{
        started()
        await pending
        if(unavailable)throw Error('recovery unavailable')
        sequence.push('restored')
      },activatePersistedPermission:async()=>sequence.push('permission')}
    },'EntryAbility')
    const entry=new Entry()
    entry.applySavedColorMode=noop
    entry.startWorkspaceSessionWhenReady=()=>sequence.push('workspace')
    entry.startTrashCleanupSchedule=noop
    entry.cleanupExpiredTrash=()=>sequence.push('cleanup')
    entry.onWindowStageCreate({loadContent:noop})
    await ready
    entry.onForeground()
    assert.equal(app.get('dbReady'),0)
    assert.equal(app.get('prefsReady'),0)
    assert.deepEqual(sequence,[])
    resume()
    await new Promise(resolve=>setImmediate(resolve))
    assert.equal(app.get('dbReady'),unavailable?0:1)
    assert.equal(app.get('prefsReady'),unavailable?0:1)
    assert.deepEqual(sequence,unavailable?[]:['restored','permission','workspace','cleanup'])
    if(unavailable)assert.match(app.get('dbInitError'),/recovery unavailable/)
  })
}

for(const same of [true,false]){
  test('storage rollback protects a retained external copy on a later switch, identical: '+same,async t=>{
    const {st,row,b,ctx,docs,dest,local}=await migrationWithPrivateAlias(t)
    docs.delete(local)
    const target='/next/.citeora-incoming/abcdefab/main.pdf'
    const compare=st.filesMatchBySha256
    st.filesMatchBySha256=async(p,q)=>{
      const result=await compare(p,q)
      if(result&&p===dest&&q===target)docs.delete(dest)
      return result
    }
    assert.equal((await st.migrateStorageLocation('/next',ctx)).success,false)
    assert.equal(docs.get(target),'T'.repeat(320))
    assert.ok(await b.retainedMigrationPath(target))
    docs.set(dest,(same?'T':'U').repeat(320))
    st.filesMatchBySha256=compare
    const result=await st.migrateStorageLocation('/next',ctx)
    assert.equal(result.success,same)
    assert.equal(docs.get(st.resolveAttachmentPath(row,ctx)),(same?'T':'U').repeat(320))
    if(!same)assert.equal(docs.get(target),'T'.repeat(320))
  })
}

for(const change of ['missing publication','new staging file','same size staging edit','same size publication edit']){
  test('external migration rechecks both copies after staging digest: '+change,async t=>{
    const {st,b,ctx,docs,dest,local}=await migrationWithPrivateAlias(t)
    docs.delete(local)
    const path='/next/.citeora-incoming/abcdefab/main.pdf',compare=st.filesMatchBySha256
    st.filesMatchBySha256=async(p,q)=>{
      const same=await compare(p,q)
      if(same&&p===dest&&q===path)docs.delete(dest)
      return same
    }
    assert.equal((await st.migrateStorageLocation('/next',ctx)).success,false)
    assert.ok(await b.retainedMigrationPath(path))
    docs.set(dest,'T'.repeat(320))
    let triggered=false
    st.filesMatchBySha256=async(p,q)=>{
      const same=await compare(p,q)
      if(same&&p!==dest&&q===path){
        triggered=true
        if(change==='missing publication')docs.delete(p)
        else if(change==='same size publication edit')docs.set(p,'U'.repeat(320))
        else docs.set(q,'U'.repeat(change==='new staging file'?370:320))
      }
      return same
    }
    const result=await st.migrateStorageLocation('/next',ctx)
    assert.ok(triggered)
    assert.equal(result.success,false)
    assert.equal(result.oldDataRemoved,false)
    assert.equal(docs.get(path),change.includes('staging')?'U'.repeat(change==='new staging file'?370:320):'T'.repeat(320))
    assert.equal(docs.get(dest),'T'.repeat(320))
  })
}

for(const area of ['staging','private','trash'])for(const edit of ['copy','publication','unchanged']){
  test('large '+area+' cleanup reopens files after the final digest with coarse timestamps: '+edit,async t=>{
    const {st,row,ctx,fs,docs,dest,inc,local,root}=await migrationWithPrivateAlias(t)
    const path=area==='staging'?inc:area==='private'?local:root+'/.citeora-trash/'+row.id+'/'+row.fileName
    const cleanup=area==='staging'?()=>st.removeExternalStagingAttachmentCopy(row):
      area==='private'?()=>st.removePrivateAttachmentCopy(row,ctx):()=>st.removeExternalTrashAttachmentCopy(row)
    const size=row.fileSize=256*1024+5
    docs.set(path,'T'.repeat(size))
    docs.set(dest,docs.get(path))
    const stat=fs.statSync,compare=st.filesMatchBySha256
    fs.statSync=p=>({...stat(p),ctime:9,mtime:9,ino:p===path?1:2})
    const locks=[]
    fs.openSync=p=>({fd:{path:p,offset:0},tryLock:exclusive=>locks.push([p,exclusive])})
    let blocking=0,digests=0
    fs.readSync=()=>{blocking++;throw Error('synchronous read on large PDF')}
    fs.read=async(fd,buf)=>{
      const count=Buffer.from(docs.get(fd.path)).copy(Buffer.from(buf),0,fd.offset)
      fd.offset+=count
      return count
    }
    st.filesMatchBySha256=async(p,q)=>{
      const equal=await compare(p,q)
      if(p===dest&&q===path&&++digests===2&&edit!=='unchanged'){
        const target=edit==='copy'?path:dest
        docs.set(target,'U'+docs.get(target).slice(1))
      }
      return equal
    }
    assert.equal(await cleanup(),edit==='unchanged')
    assert.equal(digests,2)
    assert.equal(blocking,0)
    if(edit==='unchanged')assert.deepEqual(locks.map(x=>x[1]),[false,false])
    assert.equal(docs.get(path)?.[0],edit==='unchanged'?undefined:edit==='copy'?'U':'T')
    assert.equal(docs.get(dest)[0],edit==='publication'?'U':'T')
  })
}

for(const size of [256*1024+5,1024*1024+3,2*1024*1024+1]){
  test('large PDF lockless retirement never blocks on a path-only provider: '+size,async t=>{
    const {st,row,b,fs,docs,inc,dest}=await migrationWithPrivateAlias(t)
    row.fileSize=size
    const bytes='T'.repeat(size),remove=size<=2*1024*1024
    docs.set(inc,bytes)
    docs.set(dest,bytes)
    const stat=fs.statSync,move=fs.moveFileSync
    fs.statSync=p=>({...stat(p),ctime:9,mtime:9,ino:p===dest?1:2})
    fs.openSync=p=>({fd:{path:p,offset:0}})
    let reads=0,blocking=0,isolated=''
    fs.readSync=()=>{blocking++;throw Error('synchronous read on large PDF')}
    fs.read=async(fd,buf)=>{
      reads++
      const count=Buffer.from(docs.get(fd.path)).copy(Buffer.from(buf),0,fd.offset)
      fd.offset+=count
      return count
    }
    fs.moveFileSync=(p,q,n)=>{
      if(p===inc)isolated=q
      move(p,q,n)
    }
    assert.equal(await st.removeExternalStagingAttachmentCopy(row),remove)
    assert.equal(blocking,0)
    assert.equal(reads,Math.ceil(size/(256*1024))*(remove?6:4))
    assert.ok(isolated)
    assert.equal(docs.get(dest),bytes)
    assert.equal(docs.get(inc),remove?undefined:bytes)
    assert.ok(!docs.has(isolated))
    assert.equal(await b.retainedMigrationPath(isolated),false)
  })
}

for(const field of ['mtimeNs','ctimeNs']){
  test('large staging cleanup checks '+field+' again after the last block',async t=>{
    const {st,row,fs,docs,dest,inc}=await migrationWithPrivateAlias(t)
    const size=row.fileSize=256*1024+5
    docs.set(inc,'T'.repeat(size))
    docs.set(dest,docs.get(inc))
    const stat=fs.statSync
    let reads=0,stamp=9000000000n
    fs.statSync=p=>({...stat(p),ctime:9,mtime:9,ino:p===inc?1:2,[field]:stamp})
    fs.openSync=p=>({fd:{path:p,offset:0}})
    fs.read=async(fd,buf)=>{
      const count=Buffer.from(docs.get(fd.path)).copy(Buffer.from(buf),0,fd.offset)
      fd.offset+=count
      if(++reads===8){
        docs.set(inc,'U'+docs.get(inc).slice(1))
        stamp++
      }
      return count
    }
    assert.equal(await st.removeExternalStagingAttachmentCopy(row),false)
    assert.equal(docs.get(inc)[0],'U')
    assert.equal(docs.get(dest)[0],'T')
  })
}

test('storage recovery protects an unbound target across failed rollback and startup cleanup',async t=>{
  const {st,restart,b,ctx,docs,index,prefs}=storageMigration(t)
  b.queryAllAttachments=()=>[]
  b.queryAllAttachmentsAfterId=()=>[]
  b.queryAllLiteratureItemIds=()=>[71]
  b.store.query=(p,columns)=>b.store.querySql('SELECT '+columns.join(',')+' FROM '+p.table+' WHERE id=?',[p.filters.id])
  await index([])
  await b.store.executeSql("INSERT INTO local_articles(id,filePath,fileType,deletedAt) VALUES(71,'legacy/read.pdf','pdf',1)")
  const old='/mock/legacy/read.pdf'
  docs.set(old,'T'.repeat(320))
  const mode=prefs.setStorageModeAndWait,commit=b.store.commit
  let interrupted=false
  b.store.commit=()=>{
    if(!st.isExternalStorage()&&!interrupted){
      interrupted=true
      docs.delete(old)
      prefs.setStorageModeAndWait=async()=>{throw Error('offline')}
      throw Error('commit failure')
    }
    return commit()
  }
  assert.equal((await st.migrateToSandbox(ctx)).success,false)
  assert.ok(interrupted)
  const staged=[...docs.keys()].find(p=>p.startsWith('/private/'))
  assert.ok(staged)
  assert.ok((await b.migrationReservedPaths(staged.split('/')[3])).has(staged))
  assert.deepEqual(await b.interruptedStorageSwitch(),['external','/mock'])
  prefs.setStorageModeAndWait=mode
  const active=restart()
  await active.recoverInterruptedSwitch()
  active.removeDirectoryTree=(p,paths)=>active.removeDirectoryTreeAtDepth(p,0,paths)
  assert.equal(await active.cleanupOrphanedPrivateStorage(ctx),0)
  assert.equal(docs.get(staged),'T'.repeat(320))
  assert.ok(active.isExternalStorage())
  assert.deepEqual(await b.interruptedStorageSwitch(),[])
})

for(const change of ['during copy','during install','offline short write','short temporary conflict']){
  test('sandbox migration never mistakes a competing write for a partial copy: '+change,async t=>{
    const {st,ctx,fs,docs,dest,local}=await migrationWithPrivateAlias(t)
    docs.delete(local)
    const copy=fs.copyFile,move=fs.moveFileSync
    let scratch=''
    fs.copyFile=async(p,q)=>{
      scratch=q
      if(change==='during copy'){
        docs.set(local,'U'.repeat(120))
        throw Object.assign(Error('target exists'),{code:13900015})
      }
      if(change==='short temporary conflict'){
        docs.set(q,'U'.repeat(120))
        throw Error('conflicting writer')
      }
      if(change==='offline short write'){
        docs.set(q,docs.get(p).slice(0,120))
        docs.delete(p)
        throw Error('device disconnected')
      }
      copy(p,q)
    }
    fs.moveFileSync=(p,q,mode)=>{
      if(change==='during install'&&q===local)docs.set(local,'U'.repeat(120))
      move(p,q,mode)
    }
    assert.equal((await st.migrateToSandbox(ctx)).success,false)
    assert.ok(scratch&&scratch!==local)
    if(change==='during copy'||change==='during install'){
      assert.equal(docs.get(local),'U'.repeat(120))
      assert.equal(docs.get(dest),'T'.repeat(320))
      return
    }
    assert.equal(docs.has(local),false)
    assert.equal(docs.get(scratch),(change==='short temporary conflict'?'U':'T').repeat(120))
    docs.set(dest,'T'.repeat(320))
    fs.copyFile=copy
    fs.moveFileSync=move
    assert.ok((await st.migrateToSandbox(ctx)).success)
    assert.equal(docs.get(local),'T'.repeat(320))
    assert.ok(docs.has(scratch))
  })
}

for(const variant of ['source changed','move failed','moved before failure']){
  test('partial copy recovery keeps reservations only for actual backups: '+variant,async t=>{
    const {st,b,ctx,fs,docs,dest,local}=await migrationWithPrivateAlias(t)
    docs.set(local,'T'.repeat(123))
    await b.retainMigrationFallback(local)
    let recovery=''
    const retain=b.retainMigrationFallback,move=fs.moveFileSync
    b.retainMigrationFallback=async path=>{
      await retain(path)
      if(path.startsWith(local+'.citeora-recovery-')){
        recovery=path
        if(variant==='source changed')docs.set(dest,'U'.repeat(321))
      }
    }
    fs.moveFileSync=(p,q,mode)=>{
      if(!recovery||q!==recovery)return move(p,q,mode)
      if(variant==='moved before failure')move(p,q,mode)
      throw Error('interrupted move')
    }
    assert.equal((await st.migrateToSandbox(ctx)).success,false)
    assert.ok(recovery)
    const moved=variant==='moved before failure'
    assert.equal(await b.retainedMigrationPath(recovery),moved)
    assert.equal(docs.get(moved?recovery:local),'T'.repeat(123))
    assert.equal(docs.get(dest),variant==='source changed'?'U'.repeat(321):'T'.repeat(320))
  })
}

for(const variant of ['old partial','not ours','different prefix']){
  test('sandbox migration retries only previously registered matching short copies: '+variant,async t=>{
    const {st,b,ctx,docs,dest,local}=await migrationWithPrivateAlias(t)
    const previous=(variant==='different prefix'?'U':'T').repeat(123)
    docs.set(local,previous)
    if(variant!=='not ours')await b.retainMigrationFallback(local)
    const result=await st.migrateToSandbox(ctx)
    assert.equal(result.success,variant==='old partial')
    if(result.success){
      assert.equal(docs.get(local),'T'.repeat(320))
      const recovery=[...docs.keys()].find(p=>p.startsWith(local+'.citeora-recovery-'))
      assert.equal(docs.get(recovery),previous)
      assert.ok(await b.retainedMigrationPath(recovery))
    }else{
      assert.equal(docs.get(dest),'T'.repeat(320))
      assert.equal(docs.get(local),previous)
    }
  })
}

for(const edited of ['local','external','new owner','queued owner']){
  test('large private cleanup checks the content after the last owner query: '+edited,async t=>{
    const {st,row,b,ctx,fs,docs,dest,local}=await migrationWithPrivateAlias(t)
    row.fileSize=256*1024+3
    docs.set(local,'T'.repeat(row.fileSize))
    docs.set(dest,docs.get(local))
    const stat=fs.statSync,query=b.migrationReservedPaths,compare=st.filesMatchBySha256
    let lookups=0,blocking=0,resume,writing
    fs.statSync=p=>({...stat(p),ctime:9,mtime:9,ino:p===local?1:2})
    fs.openSync=p=>({fd:{path:p,offset:0}})
    fs.readSync=()=>{blocking++;throw Error('blocking read')}
    fs.read=async(fd,buf)=>{
      const count=Buffer.from(docs.get(fd.path)).copy(Buffer.from(buf),0,fd.offset)
      fd.offset+=count
      return count
    }
    b.migrationReservedPaths=async(...args)=>{
      const result=await query(...args)
      lookups++
      if(lookups===1&&edited==='queued owner'){
        const hold=new Promise(r=>resume=r)
        writing=b.runSerializedWrite(async()=>{
          await hold
          await b.store.executeSql("INSERT INTO local_articles(id,filePath,deletedAt) "+
            "VALUES(72,'Storage/abcdefab/main.pdf',1)")
        })
      }
      if(lookups===2&&(edited==='local'||edited==='external')){
        const path=edited==='local'?local:dest
        docs.set(path,'U'+docs.get(path).slice(1))
      }
      return result
    }
    st.filesMatchBySha256=async(p,q)=>{
      const same=await compare(p,q)
      if(lookups===2&&writing){resume();await writing}
      if(lookups===2&&edited==='new owner')await b.safeExecuteSql("INSERT INTO local_articles(id,filePath,deletedAt) "+
        "VALUES(72,'Storage/abcdefab/main.pdf',1)")
      return same
    }
    assert.equal(await st.removePrivateAttachmentCopy(row,ctx),false)
    if(writing){resume();await writing}
    assert.equal(lookups,edited==='queued owner'?1:2)
    assert.equal(blocking,0)
    assert.equal(docs.get(local)[0],edited==='local'?'U':'T')
    assert.equal(docs.get(dest)[0],edited==='external'?'U':'T')
  })
}

async function retainedCleanupFixture(t,size=256*1024+5,pdf='') {
  const fixture=await migrationWithPrivateAlias(t)
  const {b,row,fs,dest,local,inc,docs}=fixture
  row.fileSize=size
  const bytes=pdf||'T'.repeat(size),edit='U'+bytes.slice(1)
  assert.equal(bytes.length,size)
  const hash=value=>require('crypto').createHash('sha256').update(value).digest('hex')
  row.promotionDigest=hash(bytes)
  await b.safeExecuteSql('UPDATE attachments SET fileSize=?,promotionDigest=? WHERE id=?',[size,row.promotionDigest,row.id])
  docs.delete(local)
  docs.delete(dest)
  const trash=inc.replace('.citeora-incoming','.citeora-trash')
  const stat=fs.statSync,open=fs.openSync,read=fs.readSync
  fs.statSync=p=>({...stat(p),ctime:9,mtime:9,ino:p===dest?1:2})
  fs.openSync=(p,mode)=>p.includes('metadata.json')?open(p,mode):{fd:{path:p,offset:0}}
  fs.lseek=(fd,n)=>fd.offset=n
  const readBlock=(fd,buf,options)=>{
    if(typeof fd==='string')return read(fd,buf)
    const count=Buffer.from(docs.get(fd.path)).copy(Buffer.from(buf),0,options?.offset??fd.offset)
    if(options?.offset===undefined)fd.offset+=count
    return count
  }
  fs.readSync=readBlock
  fs.read=async(fd,buf)=>readBlock(fd,buf)
  // Use the real object, page-tree and revision parser for PDF fixtures.
  if(pdf){
    const restart=fixture.restart
    fixture.restart=()=>{
      const st=restart()
      useRevisionScanner(t,st,docs)
      return st
    }
    fixture.st=fixture.restart()
  }
  return {...fixture,trash,bytes,edit,hash}
}

for(const variant of ['missing','published','staging','only aliases','edited','stale trash','stale staging',
  'conflicting digest','foreign owner','unowned','late owner','rollback']){
  test('retained PDF aliases share one physical recovery: '+variant,async t=>{
    const {b,row,ctx,docs,dest,inc,trash,bytes,edit,hash,restart}=await retainedCleanupFixture(t)
    const saved=(variant==='stale staging'?trash:inc)+'.citeora-recovery-123-0'
    const first=variant==='only aliases'?saved.replace('/mock/','/mock//'):saved
    const second=saved.replace('/mock/','/mock/./')
    docs.set(saved,variant==='edited'?edit:bytes)
    await b.retainMigrationFallback(first,row,row.promotionDigest)
    const other=variant==='unowned'?undefined:variant==='foreign owner'?{...row,itemId:2}:row
    await b.retainMigrationFallback(second,other,variant==='conflicting digest'?hash(edit):row.promotionDigest)
    if(variant==='published'||variant==='edited')docs.set(dest,bytes)
    if(variant==='staging'||variant==='edited')docs.set(inc,bytes)
    if(variant==='stale staging'||variant==='stale trash'){
      docs.set(variant==='stale staging'?inc:trash,edit)
      docs.set(variant==='stale staging'?trash:inc,'')
    }
    if(variant==='rollback'||variant==='late owner'){
      const exec=b.store.executeSql
      let deletes=0
      if(variant==='rollback'){
        b.store.executeSql=(sql,...args)=>{
          if(sql.startsWith('DELETE FROM migration_retained_files')&&++deletes===2)throw Error('interrupted')
          return exec(sql,...args)
        }
      }else await b.safeExecuteSql('UPDATE migration_retained_files SET duplicateOwner=2 WHERE path=?',[second])
      await assert.rejects(b.releaseMigrationFallback(first,row,row.promotionDigest,[second]))
      b.store.executeSql=exec
      assert.equal(deletes,variant==='rollback'?2:0)
      for(const path of [first,second])assert.ok(await b.retainedMigrationPath(path))
      return
    }
    const blocked=['conflicting digest','foreign owner','unowned'].includes(variant)
    for(let i=0;i<2;i++){
      const st=restart()
      assert.equal(await st.syncLibraryStructure(ctx),true)
      if(blocked)assert.equal(docs.has(dest),false)
      else assert.ok(docs.get(dest)===bytes&&st.resolveAttachmentPath(row,ctx)===dest)
      assert.equal(docs.has(saved),blocked||variant==='edited')
      if(docs.has(saved))assert.ok(docs.get(saved)===(variant==='edited'?edit:bytes))
      for(const path of [first,second])assert.equal(await b.retainedMigrationPath(path),docs.has(saved))
      if(variant==='stale staging'||variant==='stale trash'){
        assert.ok(docs.get(variant==='stale staging'?inc:trash)===edit)
        assert.equal(docs.get(variant==='stale staging'?trash:inc),'')
      }else assert.equal(docs.has(inc),false)
    }
  })
}

for(const area of ['retained','private','staging','trash'])for(const change of [
  'none','published','isolated','final block','middle block','watched edit','watched unchanged','partial watch',
  'second pass','second isolated','watched late','native unavailable','native late','native isolated',
  'watched native','last comparison','late live','late saved','watched late saved',
  'last hash live','last hash saved','watched last hash saved','terminal live','terminal saved','watched terminal saved',
  'terminal hash live','terminal hash saved','fallback live','fallback saved','fallback read live','fallback read saved',
  'fallback final live','fallback final saved']){
  test('large PDF cleanup rechecks the real digest loop: '+area+' '+change,async t=>{
    const multi=!['none','published','isolated','final block'].includes(change)
    const {st,row,b,ctx,docs,fs,dest,inc,local,trash,bytes,edit,hash,restart}=await retainedCleanupFixture(t,
      (multi?1024:256)*1024+5)
    const path=area==='retained'?inc+'.citeora-recovery-123-0':area==='private'?local:area==='staging'?inc:trash
    if(area==='retained')await b.retainMigrationFallback(path,row,row.promotionDigest)
    docs.set(path,bytes)
    docs.set(dest,bytes)
    const Sha256Compat=load(source('utils/Sha256Compat'),{canIUse:()=>false},'Sha256Compat')
    const hashed=[]
    const lastHash=change.includes('last hash')
    const terminal=change.includes('terminal')
    const fallback=change.startsWith('fallback')
    const fallbackFinal=change.startsWith('fallback final')
    const fallbackRead=change.startsWith('fallback read')||fallbackFinal
    const late=lastHash||terminal||['late live','late saved','watched late saved'].includes(change)
    const afterNative=late||fallback||['native late','native isolated','watched native','last comparison'].includes(change)
    const fileHash={async hash(p,algorithm){
      hashed.push([p,algorithm])
      if(change==='native unavailable')throw Error('provider cannot hash this file')
      const digest=hash(docs.get(p)).toUpperCase()
      if(change.startsWith('terminal hash')&&hashed.length===6){
        docs.set(savedEdit?isolated:dest,middle)
        injected=true
      }
      if(lastHash&&hashed.length===4){
        docs.set(savedEdit?isolated:dest,middle)
        injected=true
      }
      if(afterNative&&!fallback&&!late&&change!=='last comparison'&&hashed.length===2){
        docs.set(change==='native isolated'?isolated:dest,middle)
        injected=true
      }
      return digest
    }}
    const real=load(source('services/StorageService'),{fs,fileHash,hilog,Sha256Compat,ServiceMsg:{format:k=>k}},'StorageService')
    real.fileHashCache=st.fileHashCache
    st.sha256File=async(p,...args)=>{
      const digest=await real.sha256File(p,...args)
      if(fallbackFinal&&afterHash>=10&&p===dest&&!injected){
        docs.set(savedEdit?isolated:dest,middle)
        injected=true
      }
      return digest
    }
    st.filesMatchBySha256=real.filesMatchBySha256
    const move=fs.moveFileSync,read=fs.readSync,asyncRead=fs.read
    let isolated='',reading='',liveHashes=0,afterHash=0,injected=false
    const listeners=new Map()
    let stopped=0
    if(change.startsWith('watched')||change==='partial watch'){
      fs.createWatcher=(p,mask,fn)=>({
        start(){
          if(change==='partial watch'&&listeners.size)throw Error('provider does not support watching this path')
          listeners.set(p,fn)
        },
        stop(){stopped++;listeners.delete(p)}
      })
    }
    fs.moveFileSync=(from,to,n)=>{
      move(from,to,n)
      if(from===path)isolated=to
    }
    fs.readSync=(fd,buf,options)=>{
      reading=fd.path
      return read(fd,buf,options)
    }
    real.yieldToUi=async()=>{
      if(fallback&&isolated&&reading===dest&&(!fallbackRead||liveHashes<6)&&++liveHashes===6&&!fallbackRead){
        docs.set(savedEdit?isolated:dest,middle)
        injected=true
      }
      if(fallback)return
      if(!isolated||reading!==dest||liveHashes===(multi?4:2)||++liveHashes!==(multi?4:2))return
      if(change==='published'||change==='isolated'){
        docs.set(change==='published'?dest:isolated,edit)
        injected=true
      }
    }
    const position=terminal||fallback?375313:late?262151:524291
    const middle=bytes.slice(0,position)+'V'+bytes.slice(position+1)
    const savedEdit=['partial watch','second isolated','native isolated'].includes(change)||change.endsWith(' saved')
    const second=change.startsWith('second')||change==='native unavailable'
    fs.read=async(fd,buf)=>{
      const count=await asyncRead(fd,buf)
      if(fallbackRead&&liveHashes===6&&++afterHash===10&&!fallbackFinal){
        docs.set(savedEdit?isolated:dest,middle)
        injected=true
      }
      if(change==='final block'&&liveHashes===2&&++afterHash===3){
        docs.set(dest,edit)
        injected=true
      }
      if(!lastHash&&!change.startsWith('terminal hash')&&(change==='last comparison'||late)&&
        hashed.length===(terminal?4:2)&&++afterHash===9){
        docs.set(savedEdit?isolated:dest,middle)
        injected=true
      }
      if(!afterNative&&multi&&change!=='watched unchanged'&&liveHashes===4&&++afterHash===(second?19:9)){
        docs.set(savedEdit?isolated:dest,middle)
        const notify=listeners.get(dest)
        if(change==='watched edit')notify()
        injected=true
      }
      return count
    }
    const clean=change==='none'||change==='watched unchanged'
    assert.equal(await st.syncLibraryStructure(ctx),clean)
    assert.equal(liveHashes,fallback?6:multi?4:2)
    assert.equal(injected,!clean)
    if(afterNative||second||change==='watched late'||clean){
      const pair=[[dest,'sha256'],[isolated,'sha256']]
      assert.deepEqual(hashed,clean||terminal||fallback?pair.concat(pair,pair):late||change==='last comparison'?pair.concat(pair):pair)
    }
    assert.equal(listeners.size,0)
    assert.equal(stopped,change.startsWith('watched')?2:change==='partial watch'?1:0)
    assert.ok(docs.get(dest)===(change==='published'||change==='final block'?edit:
      multi&&!clean&&!savedEdit?middle:bytes))
    if(clean)assert.equal(docs.has(path),false)
    else assert.ok(docs.get(path)===(change==='isolated'?edit:savedEdit?middle:bytes))
    assert.equal(await b.retainedMigrationPath(path),area==='retained'&&!clean)
    if(!clean){
      docs.set(dest,bytes)
      docs.set(path,bytes)
      assert.ok(await restart().syncLibraryStructure(ctx))
      assert.equal(docs.has(path),false)
      assert.equal(await b.retainedMigrationPath(path),false)
    }
  })
}

for(const variant of ['owned','staging','alias','encoded id','encoded wrapper','literal percent']){
  for(const other of ['foreign','unowned']){
    test('retained PDF conflict is scoped to its physical file: '+variant+' '+other,async t=>{
      const {b,row,ctx,docs,dest,inc,bytes,edit,hash,restart}=await retainedCleanupFixture(t)
      const saved=inc+'.citeora-recovery-123-0'
      const unrelated=saved.replace('123-0','456-0')
      const blocked=variant==='alias'||variant.startsWith('encoded')
      const alternate=variant==='alias'?saved.replace('/mock/','/mock/./'):
        variant==='encoded id'?'file://'+saved.replace('/abcdefab/','/%61bcdefab/'):
        variant==='encoded wrapper'?'file://'+saved.replace('.citeora-incoming','%2Eciteora-incoming'):
        variant==='literal percent'?saved.replace('/abcdefab/','/%61bcdefab/'):unrelated
      if(variant==='staging')docs.set(inc,bytes)
      else{
        docs.set(saved,bytes)
        await b.retainMigrationFallback(saved,row,row.promotionDigest)
      }
      if(!blocked)docs.set(alternate,edit)
      await b.retainMigrationFallback(alternate,other==='foreign'?{...row,itemId:2}:undefined,hash(edit))
      for(let attempt=0;attempt<2;attempt++){
        const st=restart()
        st.uriToPath=p=>p.startsWith('file://')?decodeURIComponent(p.slice(7)):p
        assert.ok(await st.syncLibraryStructure(ctx))
        assert.ok(await b.retainedMigrationPath(alternate))
        assert.equal(await b.retainedMigrationPath(saved),blocked)
        assert.equal(docs.has(saved),blocked)
        if(blocked){
          assert.ok(!docs.has(dest)&&docs.get(saved)===bytes)
        }else{
          assert.ok(docs.get(dest)===bytes&&docs.get(alternate)===edit&&!docs.has(inc))
        }
      }
    })
  }
}

for(const primary of [true,false])for(const edited of [true,false])for(const stale of ['staging','trash']){
  test('retained PDF conflict without a promotion digest: '+[primary,edited,stale],async t=>{
    // On the second sync the receipt is gone. Supply an actual PDF so the
    // managed copy can be checked independently of the conflicting sibling.
    const pdf=revisionHistory(t).initial
    const {b,row,ctx,docs,dest,inc,trash,bytes,edit,hash,restart}=await retainedCleanupFixture(t,pdf.length,pdf)
    row.promotionDigest=''
    row.isPrimary=primary
    await b.safeExecuteSql("UPDATE attachments SET promotionDigest='',isPrimary=? WHERE id=?",[primary?1:0,row.id])
    const conflict=stale==='trash'?trash:inc
    const placeholder=stale==='trash'?inc:trash
    const saved=placeholder+'.citeora-recovery-123-0'
    const alias=saved.replace('/mock/','/mock/./')
    docs.set(placeholder,'')
    docs.set(conflict,edit)
    docs.set(saved,edited?edit:bytes)
    if(edited)docs.set(dest,bytes)
    for(const key of [saved,alias])await b.retainMigrationFallback(key,row,hash(bytes))
    for(let i=0;i<2;i++){
      assert.ok(await restart().syncLibraryStructure(ctx))
      assert.ok(docs.get(dest)===bytes&&docs.get(conflict)===edit)
      assert.equal(docs.get(placeholder),'')
      assert.equal(docs.has(saved),edited)
      if(edited)assert.ok(docs.get(saved)===edit)
      for(const key of [saved,alias])assert.equal(await b.retainedMigrationPath(key),edited)
    }
  })
}

for(const variant of ['single','aliases','changed publication','reappeared','late reappearance','unreadable']){
  test('retained PDF release retries after the file was removed: '+variant,async t=>{
    const {b,row,ctx,docs,dest,inc,bytes,edit,restart}=await retainedCleanupFixture(t)
    const saved=inc+'.citeora-recovery-123-0'
    const keys=variant==='single'?[saved]:[saved,saved.replace('/mock/','/mock/./')]
    docs.set(saved,bytes)
    for(const key of keys)await b.retainMigrationFallback(key,row,row.promotionDigest)
    const exec=b.store.executeSql
    let deletes=0
    b.store.executeSql=(sql,...args)=>{
      if(sql.startsWith('DELETE FROM migration_retained_files')&&++deletes===keys.length)throw Error('interrupted')
      return exec(sql,...args)
    }
    assert.equal(await restart().syncLibraryStructure(ctx),false)
    assert.equal(deletes,keys.length)
    assert.ok(!docs.has(saved)&&docs.get(dest)===bytes)
    for(const key of keys)assert.ok(await b.retainedMigrationPath(key))
    b.store.executeSql=exec
    if(variant==='changed publication')docs.set(dest,edit)
    if(variant==='reappeared')docs.set(saved,edit)
    if(variant==='late reappearance')b.store.executeSql=(sql,...args)=>{
      if(sql.startsWith('DELETE FROM migration_retained_files'))docs.set(saved,edit)
      return exec(sql,...args)
    }
    const next=restart()
    if(variant==='unreadable'){
      const sha=next.sha256File
      next.sha256File=(p,...args)=>{if(p===dest)throw Error('offline');return sha(p,...args)}
    }
    const success=await next.syncLibraryStructure(ctx)
    assert.equal(success,!['late reappearance','unreadable'].includes(variant))
    b.store.executeSql=exec
    const kept=!['single','aliases'].includes(variant)
    for(const key of keys)assert.equal(await b.retainedMigrationPath(key),kept)
    assert.ok(docs.get(dest)===(variant==='changed publication'?edit:bytes))
    if(variant==='reappeared'||variant==='late reappearance'){
      assert.ok(docs.get(saved)===edit)
    }else if(kept){
      docs.set(dest,bytes)
      assert.ok(await restart().syncLibraryStructure(ctx))
      for(const key of keys)assert.equal(await b.retainedMigrationPath(key),false)
    }
  })
}

for(const variant of ['incoming','trash','legacy','foreign','unowned','valid']) {
  test('retained PDF pin checks equal-length wrapper bytes: '+variant,async t=>{
    const pdf=revisionHistory(t).initial
    const {b,row,ctx,docs,dest,inc,trash,bytes,edit,restart}=await retainedCleanupFixture(t,pdf.length,pdf)
    const sourcePath=variant==='legacy'?'/mock/'+row.relativePath:variant==='trash'?trash:inc
    const other=inc+'.citeora-recovery-123-0'
    const competing=['foreign','unowned','valid'].includes(variant)
    docs.set(sourcePath,variant==='valid'?bytes:edit)
    if(competing){
      docs.set(other,bytes)
      await b.retainMigrationFallback(other,variant==='unowned'?undefined:{...row,itemId:2},row.promotionDigest)
    }
    assert.equal(restart().hasPdfEnvelope(sourcePath),variant==='valid')
    for(let i=0;i<2;i++){
      await restart().syncLibraryStructure(ctx)
      if(variant==='valid')assert.ok(docs.get(dest)===bytes&&!docs.has(inc))
      else assert.ok(!docs.has(dest)&&docs.get(sourcePath)===edit)
      if(competing)assert.ok(docs.get(other)===bytes&&await b.retainedMigrationPath(other))
    }
    if(variant!=='valid'){
      docs.set(sourcePath,bytes)
      assert.ok(await restart().syncLibraryStructure(ctx))
      assert.ok(docs.get(dest)===bytes)
    }
  })
}

for(const phase of ['initial digest','copy start']){
  test('retained PDF pin remains binding through installation: '+phase,async t=>{
    const pdf=revisionHistory(t).initial
    const {st,ctx,fs,docs,dest,inc,bytes,edit,restart}=await retainedCleanupFixture(t,pdf.length,pdf)
    docs.set(inc,bytes)
    const read=st.sha256File,copy=fs.copyFile
    let injected=false
    st.sha256File=async(p,...args)=>{
      const digest=await read(p,...args)
      if(!injected&&phase==='initial digest'&&p===inc){docs.set(inc,edit);injected=true}
      return digest
    }
    fs.copyFile=(p,q)=>{
      if(!injected&&phase==='copy start'&&p===inc){docs.set(inc,edit);injected=true}
      return copy(p,q)
    }
    assert.equal(await st.syncLibraryStructure(ctx),false)
    assert.ok(injected&&docs.get(inc)===edit&&!docs.has(dest))
    docs.set(inc,bytes)
    assert.ok(await restart().syncLibraryStructure(ctx))
    assert.ok(!docs.has(inc)&&docs.get(dest)===bytes)
  })
}

for(const primary of [true,false])for(const extra of ['none','edited recovery']){
  test('retained PDF conflict rejects an unreadable managed copy: '+primary+' '+extra,async t=>{
    const pdf=revisionHistory(t).initial
    const {b,row,ctx,docs,dest,inc,bytes,edit,hash,restart}=await retainedCleanupFixture(t,pdf.length,pdf)
    row.promotionDigest=''
    row.isPrimary=primary
    await b.safeExecuteSql("UPDATE attachments SET promotionDigest='',isPrimary=? WHERE id=?",[primary?1:0,row.id])
    const parked=inc+'.citeora-recovery-123-0'
    docs.set(dest,edit)
    docs.set(inc,bytes)
    if(extra!=='none'){
      docs.set(parked,edit)
      await b.retainMigrationFallback(parked,row,hash(bytes))
    }
    assert.equal(restart().hasPdfEnvelope(dest),false)
    assert.equal(restart().hasPdfEnvelope(inc),true)
    for(let i=0;i<2;i++){
      assert.equal(await restart().syncLibraryStructure(ctx),false)
      assert.ok(docs.get(dest)===edit&&docs.get(inc)===bytes)
      if(extra!=='none')assert.ok(docs.get(parked)===edit&&await b.retainedMigrationPath(parked))
    }
    docs.set(dest,bytes)
    assert.ok(await restart().syncLibraryStructure(ctx))
    assert.ok(docs.get(dest)===bytes&&!docs.has(inc))
  })
}

for(const variant of ['temporary rename','provider missing','edited while hidden']){
  test('retained PDF release needs evidence of a completed unlink: '+variant,async t=>{
    const {b,row,ctx,docs,dest,inc,bytes,edit,fs,restart}=await retainedCleanupFixture(t)
    const saved=inc+'.citeora-recovery-123-0',keys=[saved,saved.replace('/mock/','/mock/./')]
    docs.set(saved,bytes)
    docs.set(dest,bytes)
    for(const key of keys)await b.retainMigrationFallback(key,row,row.promotionDigest)
    const access=fs.accessSync,stat=fs.statSync
    if(variant==='provider missing'){
      fs.accessSync=p=>p===saved?false:access(p)
      fs.statSync=p=>{if(p===saved)throw Object.assign(Error('missing'),{code:13900002});return stat(p)}
    }else fs.moveFileSync(saved,saved+'.bak',1)
    for(let attempt=0;attempt<2;attempt++){
      assert.ok(await restart().syncLibraryStructure(ctx))
      for(const key of keys)assert.ok(await b.retainedMigrationPath(key))
    }
    fs.accessSync=access
    fs.statSync=stat
    if(variant!=='provider missing')fs.moveFileSync(saved+'.bak',saved,1)
    if(variant==='edited while hidden')docs.set(saved,edit)
    docs.delete(dest)
    await restart().syncLibraryStructure(ctx)
    if(variant==='edited while hidden')assert.ok(!docs.has(dest)&&docs.get(saved)===edit)
    else assert.ok(docs.get(dest)===bytes&&!docs.has(saved))
    for(const key of keys)assert.equal(await b.retainedMigrationPath(key),variant==='edited while hidden')
  })
}

for(const variant of ['same bytes','replacement','registered again']){
  test('retained PDF release does not reclaim a reused path: '+variant,async t=>{
    const {b,row,ctx,docs,dest,inc,bytes,edit,restart}=await retainedCleanupFixture(t)
    const saved=inc+'.citeora-recovery-123-0'
    docs.set(saved,bytes)
    await b.retainMigrationFallback(saved,row,row.promotionDigest)
    const exec=b.store.executeSql
    b.store.executeSql=(sql,...args)=>{
      if(sql.startsWith('DELETE FROM migration_retained_files'))throw Error('interrupted')
      return exec(sql,...args)
    }
    assert.equal(await restart().syncLibraryStructure(ctx),false)
    b.store.executeSql=exec
    assert.ok(docs.get(dest)===bytes&&!docs.has(saved))
    const pending=async()=>{
      const removed=new Set()
      await b.retainedDuplicates(row,undefined,removed)
      return removed.has(saved)
    }
    assert.equal(await pending(),true)
    docs.set(saved,variant==='replacement'?edit:bytes)
    if(variant==='registered again'){
      await b.retainMigrationFallback(saved,row,row.promotionDigest)
      assert.equal(await pending(),false)
      docs.delete(dest)
      assert.ok(await restart().syncLibraryStructure(ctx))
      assert.ok(!docs.has(saved)&&docs.get(dest)===bytes)
    }else{
      assert.ok(await restart().syncLibraryStructure(ctx))
      assert.ok(docs.get(saved)===(variant==='replacement'?edit:bytes))
      assert.ok(await b.retainedMigrationPath(saved))
    }
  })
}

// Keep offsets exact so an incorrect stream length cannot hide behind
// another error in the xref. The page paints a solid black rectangle.
function publicationPdf(indirect='',length='16',eol='\n',payload='0 0 300 300 re f'){
  const kind=name=>name===indirect?'5 0 R':'/'+name
  const values=['<< /Type '+kind('Catalog')+' /Pages 2 0 R >>',
    '<< /Type '+kind('Pages')+' /Kids [3 0 R] /Count 1 >>',
    '<< /Type '+kind('Page')+' /Parent 2 0 R /MediaBox [0 0 300 300] /Resources << >> /Contents 4 0 R >>',
    '<< /Length '+(indirect==='Length'?'5 0 R':length)+' >>\nstream\n'+payload+eol+'endstream']
  if(indirect)values.push(indirect==='Length'?length:'/'+indirect)
  let doc='%PDF-1.6\n'
  const offsets=[]
  for(const value of values){
    offsets.push(doc.length)
    doc+=offsets.length+' 0 obj\n'+value+'\nendobj\n'
  }
  const count=values.length+1
  return doc+'xref\n0 '+count+'\n0000000000 65535 f \n'+
    offsets.map(n=>String(n).padStart(10,'0')+' 00000 n \n').join('')+
    'trailer\n<< /Size '+count+' /Root 1 0 R >>\nstartxref\n'+doc.length+'\n%%EOF\n'
}

for(const variant of ['Catalog','Pages','Page','LF','CRLF','adjacent','signed']){
  test('retained PDF accepts valid publication syntax: '+variant,async t=>{
    const pdf=publicationPdf(['Catalog','Pages','Page'].includes(variant)?variant:'',
      variant==='signed'?'+16':'16',variant==='CRLF'?'\r\n':variant==='adjacent'?'':'\n')
    const {st,row,ctx,docs,dest,inc,restart}=await retainedCleanupFixture(t,pdf.length,pdf)
    docs.set(inc,pdf)
    assert.ok(await st.syncLibraryStructure(ctx))
    assert.equal(docs.get(dest),pdf)
    assert.ok(!docs.has(inc))
    const next=restart()
    assert.ok(await next.syncLibraryStructure(ctx))
    assert.ok(next.getBrowsableAttachmentFolderUri(row))
  })
}

for(const length of ['-8','00','01','18','AA','  '])for(const area of ['staging','published']){
  test('retained PDF rejects damaged direct stream length: '+area+' '+length,async t=>{
    const pdf=publicationPdf(),broken=publicationPdf('',length)
    const {b,row,ctx,docs,dest,inc,restart}=await retainedCleanupFixture(t,pdf.length,pdf)
    assert.equal(pdf.length,broken.length)
    if(area==='published'){
      row.promotionDigest=''
      await b.safeExecuteSql("UPDATE attachments SET promotionDigest='' WHERE id=?",[row.id])
      docs.set(dest,broken)
      docs.set(inc,pdf)
    }else docs.set(inc,broken)
    for(let i=0;i<2;i++){
      const ok=await restart().syncLibraryStructure(ctx)
      if(area==='published')assert.equal(ok,false)
      assert.equal(docs.get(dest),area==='published'?broken:undefined)
      assert.equal(docs.get(inc),area==='published'?pdf:broken)
    }
  })
}

for(const variant of ['none','live','isolated','new writer','blocked','streamed','reported failure',
  'short read','short write','short both','partial copy','unsupported stat','purge unchanged','purge edited',
  'purge late edit','purge offline','purge interrupted','purge stale copy','purge partial reserve','purge no space',
  'purge watched edit','purge timed edit','purge full after unlink','purge asynchronous',
  'purge small edit','purge planned busy','purge planned offline','purge planned path copy',
  'purge planned small full','purge planned small edit full','purge planned invalid fd',
  'purge planned small directory full','purge planned small short','purge planned small silent',
  'purge planned small edit stream full','purge planned small edit delayed','purge planned small edit collision',
  'purge planned small edit only file','purge planned small edit reserve',
  'purge planned small read interrupted','purge planned small read late','purge planned small read full',
  'purge planned small read async','purge planned small read empty','purge large late reserve',
  ...['stat','statNoEdit','access','accessPublic','regularStat','regularStatNoEdit','regularRead',
    'seq','seek','grow','verify','verify unopened','stat2NoEdit',...[2,3,4,5].map(n=>'regularStat'+n+'NoEdit')
  ].map(mode=>'purge planned small fault '+mode),
  'purge planned partial','purge planned empty','purge planned foreign prefix','purge planned retry edit',
  'purge coarse edit','purge space exhausted','purge busy','purge second copy','purge no seek','purge rotated',
  'purge undo error','purge undo short','purge undo complete','purge undo final edit']){
  test('large PDF cleanup verifies open descriptors through unlink: '+variant,async t=>{
    const disk=require('node:fs')
    const root=disk.mkdtempSync(join(require('node:os').tmpdir(),'Citeora-held-')).replaceAll('\\','/')
    const live=root+'/published.pdf',saved=root+'/staged.pdf'
    const purge=variant.startsWith('purge ')
    const bytes=Buffer.alloc((purge&&!variant.includes('small')?2:1)*1024*1024+5,84),edited=Buffer.from(bytes)
    edited[375313]=85
    const undo=variant.startsWith('purge undo ')
    if(undo)edited[375314]=86
    const paths=new Set([live,saved]),dirs=new Set([root]),positions=new Map()
    t.after(()=>{
      for(const path of paths)if(disk.existsSync(path))disk.unlinkSync(path)
      for(const dir of [...dirs].reverse())if(disk.existsSync(dir))disk.rmdirSync(dir)
    })
    disk.writeFileSync(live,bytes)
    disk.writeFileSync(saved,bytes)
    let injected=false
    const fs={
      OpenMode:{READ_ONLY:0,WRITE_ONLY:1,CREATE:64,NOFOLLOW:0},WhenceType:{SEEK_SET:0},
      accessSync:p=>disk.existsSync(p),
      statSync:p=>{
        if(variant==='unsupported stat'&&typeof p==='number')throw Object.assign(Error('no fstat'),{code:13900031})
        if(typeof p==='string'&&!disk.existsSync(p))throw Object.assign(Error('missing'),{code:13900002})
        const stat=typeof p==='number'?disk.fstatSync(p):disk.statSync(p)
        return {size:stat.size,ino:stat.ino,mtime:variant==='purge timed edit'&&injected&&typeof p==='number'?2:1,ctime:1}
      },
      openSync:(p,mode)=>{
        if(mode)paths.add(p)
        return {fd:disk.openSync(p,mode===1?'r+':mode?'wx':'r')}
      },
      closeSync:file=>disk.closeSync(typeof file==='number'?file:file.fd),
      lseek:(fd,n)=>positions.set(fd,n),
      readSync:(fd,buf,opt)=>disk.readSync(fd,Buffer.from(buf),0,buf.byteLength,opt?.offset??null),
      writeSync:(fd,buf,opt)=>disk.writeSync(fd,Buffer.from(buf),0,buf.byteLength,opt?.offset??null),
      read:(fd,buf,opt)=>new Promise((resolve,reject)=>{
        const n=injected&&opt&&['short read','short both'].includes(variant)?Math.min(65536,buf.byteLength):buf.byteLength
        disk.read(fd,Buffer.from(buf),0,n,opt?.offset??null,(e,n)=>e?reject(e):resolve(n))
      }),
      write:(fd,buf)=>new Promise((resolve,reject)=>{
        const n=['short write','short both'].includes(variant)?Math.min(32767,buf.byteLength):buf.byteLength
        disk.write(fd,Buffer.from(buf),0,n,null,(e,n)=>e?reject(e):resolve(n))
      }),
      moveFileSync:(p,q,mode)=>{
        if(variant==='purge rotated'&&p===saved&&!injected){
          paths.add(saved+'.old')
          disk.renameSync(saved,saved+'.old')
          disk.writeFileSync(saved,edited)
          injected=true
        }
        if(mode===1&&disk.existsSync(q))throw Object.assign(Error('occupied'),{code:13900015})
        paths.add(q)
        disk.renameSync(p,q)
      },
      unlinkSync:p=>{
        const retiring=p===saved||p.endsWith('/detached.pdf')
        if(variant==='purge busy'&&retiring)throw Error('busy')
        if(!injected&&variant!=='none'&&(!purge||(retiring&&
          !['purge unchanged','purge late edit','purge watched edit','purge timed edit','purge asynchronous',
            'purge coarse edit','purge second copy','purge no seek','purge rotated'].includes(variant)))){
          injected=true
          const fd=disk.openSync(variant==='live'?live:p,'r+')
          try{disk.writeSync(fd,edited,375313,undo?2:1,375313)}finally{disk.closeSync(fd)}
          if(variant==='new writer')disk.writeFileSync(saved,'replacement')
        }
        disk.unlinkSync(p)
        if(variant==='reported failure')throw Error('operation succeeded before provider failed')
      },
      mkdtempSync:prefix=>{
        if(variant==='blocked')throw Error('provider is read-only')
        const dir=disk.mkdtempSync(prefix);dirs.add(dir);return dir
      },
      listFileSync:dir=>disk.readdirSync(dir),
      rmdirSync:dir=>disk.rmdirSync(dir),
      copyFile:async(fd,q)=>{
        if(variant==='streamed'||variant.startsWith('short '))throw Error('unsupported FD copy')
        // Read from the actual still-open descriptor after the name is gone.
        const data=Buffer.alloc(disk.fstatSync(fd).size)
        assert.equal(disk.readSync(fd,data,0,data.length,positions.get(fd)),data.length)
        paths.add(q)
        if(variant==='partial copy'){
          disk.writeFileSync(q,data.subarray(0,64),{flag:'wx'})
          throw Error('interrupted descriptor copy')
        }
        disk.writeFileSync(q,data,{flag:'wx'})
      }
    }
    const digest=p=>require('node:crypto').createHash('sha256').update(disk.readFileSync(p)).digest('hex')
    const Sha256Compat=load(source('utils/Sha256Compat'),{canIUse:()=>false},'Sha256Compat')
    const registrations=[]
    let retry
    const st=load(source('services/StorageService'),{fs,hilog,Sha256Compat,ServiceMsg:{format:k=>k},
      setTimeout:fn=>{retry=fn;return 1},
      fileHash:{hash:async p=>digest(p)},DBHelper:{retainMigrationFallback:p=>registrations.push(p)}},'StorageService')
    st.yieldToUi=async()=>{}
    if(purge){
      fs.lstatSync=p=>disk.lstatSync(p)
      const reader=fs.openSync(saved)
      const writer=disk.openSync(saved,'r+')
      const read=fs.read,copy=fs.copyFile
      let writes=0
      if(undo){
        fs.write=async()=>{throw Error('ENOSPC')}
        const writeSync=fs.writeSync
        fs.writeSync=(fd,data,options)=>{
          if(++writes===1){
            if(variant==='purge undo final edit'){
              writeSync(fd,data,options)
              throw Error('provider failed after write')
            }
            return writeSync(fd,data.slice(0,1),options)
          }
          if(variant==='purge undo complete')return writeSync(fd,data,options)
          if(variant==='purge undo short')return 0
          throw Error('provider failed during undo')
        }
      }
      if(variant==='purge large late reserve')fs.unlinkSync=p=>{
        if(p.endsWith('/reserve.pdf')){
          disk.writeSync(writer,edited,375313,1,375313)
          injected=true
        }
        disk.unlinkSync(p)
      }
      if(variant==='purge no seek')fs.lseek=()=>{throw Error('ESPIPE')}
      if(variant==='purge space exhausted')fs.write=async()=>{throw Error('ENOSPC')}
      let blocks=0,syncBytes=0,notify,stopped=false
      if(variant==='purge watched edit')fs.createWatcher=(p,mask,fn)=>({
        start(){notify=fn},stop(){stopped=true}
      })
      if(variant==='purge full after unlink'){
        const write=fs.write
        let spare=''
        const remove=fs.unlinkSync
        fs.unlinkSync=p=>{remove(p);if(p===spare)spare='released'}
        fs.write=async(fd,data,options)=>{
          if(!disk.existsSync(saved)&&spare!=='released')throw Error('no space')
          return write(fd,data,options)
        }
        fs.copyFile=async(fd,p)=>{
          if(!disk.existsSync(saved)&&spare!=='released')throw Error('no space')
          if(!p.endsWith('/reserve.pdf')&&disk.existsSync(saved))spare=p
          return copy(fd,p)
        }
      }
      const copyAfterReservation=fs.copyFile
      fs.read=async(fd,...args)=>{
        if(!disk.existsSync(saved)&&fd===reader.fd){
          if(variant==='purge offline'||variant==='purge interrupted')throw Error('offline')
          const count=await read(fd,...args)
          if(['purge watched edit','purge timed edit','purge coarse edit'].includes(variant)&&++blocks===12){
            disk.writeSync(writer,edited,375313,1,375313)
            injected=true
            notify?.()
          }
          if(variant==='purge late edit'&&++blocks===2){
            disk.writeSync(writer,edited,375313,1,375313)
            injected=true
          }
          return count
        }
        return read(fd,...args)
      }
      const readSync=fs.readSync
      fs.readSync=(fd,...args)=>{
        if(fd===reader.fd&&variant==='purge interrupted'&&!disk.existsSync(saved))throw Error('offline')
        const count=readSync(fd,...args)
        syncBytes+=count
        return count
      }
      fs.copyFile=async(fd,q)=>{
        if(q.endsWith('/capacity.pdf')&&variant==='purge second copy')throw Error('ENOSPC')
        if(!disk.existsSync(saved)&&undo)throw Error('ENOSPC')
        if(!disk.existsSync(saved)&&variant==='purge space exhausted'){
          paths.add(q)
          disk.writeFileSync(q,edited.subarray(0,395000),{flag:'wx'})
          throw Error('ENOSPC')
        }
        if(disk.existsSync(saved)&&(variant==='purge partial reserve'||variant==='purge no space')){
          paths.add(q)
          disk.writeFileSync(q,bytes.subarray(0,128),{flag:'wx'})
          if(variant==='purge no space')throw Error('full')
          return
        }
        if(!disk.existsSync(saved)){
          if(variant==='purge offline'||variant==='purge interrupted')throw Error('offline')
          if(variant==='purge stale copy'){
            paths.add(q)
            disk.writeFileSync(q,bytes,{flag:'wx'})
            return
          }
        }
        return copyAfterReservation(fd,q)
      }
      try{
        if(variant==='purge small edit'||variant.startsWith('purge planned')){
          fs.mkdirSync=p=>{disk.mkdirSync(p);dirs.add(p)}
          const isolated=st.uniqueMigrationPath(saved,'.citeora-recovery-')
          const initial=fs.statSync(saved),sum=digest(saved)
          if(variant.startsWith('purge planned small fault ')){
            const mode=variant.slice('purge planned small fault '.length)
            const noEdit=mode.endsWith('NoEdit')
            const direct=mode==='grow'
            const stat=fs.statSync,read=fs.readSync,access=fs.accessSync,open=fs.openSync
            const full=()=>{throw Object.assign(Error('full'),{code:13900020})}
            const tail=Buffer.alloc(1100000,92)
            let removed=false,failed=false,blocked=mode.startsWith('verify'),statCalls=0
            const failAt=Number(mode.match(/stat(\d)/i)?.[1]??1)
            if(direct)fs.mkdirSync=full
            if(!mode.startsWith('regular')&&!['seek','seq'].includes(mode))fs.copyFile=async()=>full()
            fs.unlinkSync=p=>{
              if(p===isolated||p.endsWith('/detached.pdf')){
                if(!noEdit){
                  disk.writeSync(writer,edited,375313,1,375313)
                  injected=true
                }
                if(direct)disk.writeSync(writer,tail,0,tail.length,bytes.length)
                removed=true
              }
              disk.unlinkSync(p)
            }
            fs.statSync=p=>{
              if(blocked&&mode==='verify unopened'&&typeof p==='number'&&stat(p).size===0)throw Error('busy')
              if(removed&&typeof p==='number'&&mode.toLowerCase().includes('stat')&&++statCalls===failAt){
                failed=true
                throw Error('one stat interruption')
              }
              return stat(p)
            }
            if(mode==='seq'||mode==='seek'){
              const pos=new Map()
              fs.lseek=(fd,n)=>{
                if(mode==='seq')throw Error('ESPIPE')
                pos.set(fd,n)
                positions.set(fd,n)
              }
              fs.readSync=(fd,data,opt)=>{
                if(opt?.offset!==undefined)throw Error('ESPIPE')
                if(!pos.has(fd))return read(fd,data,opt)
                const n=read(fd,data,{offset:pos.get(fd)})
                pos.set(fd,pos.get(fd)+n)
                return n
              }
            }
            if(mode==='regularRead')fs.readSync=(fd,data,opt)=>{
              if(removed&&opt?.offset!==undefined&&!failed){failed=true;throw Error('read interrupted')}
              return read(fd,data,opt)
            }
            if(mode.startsWith('access'))fs.accessSync=p=>{
              if(removed&&p===(mode==='access'?isolated+'/detached.pdf':saved)&&!failed){
                failed=true
                throw Error('one status interruption')
              }
              return access(p)
            }
            if(blocked)fs.openSync=(p,flags)=>{
              if(removed&&p.includes('.citeora-recovery-')&&!flags&&blocked)throw Error('cannot reopen')
              return open(p,flags)
            }
            assert.equal(await st.purgeBoundedCopy(saved,initial,sum,()=>true,isolated),noEdit)
            assert.ok(removed)
            if(blocked){
              for(let i=0;i<3;i++)assert.equal(await st.flushPurgeEdit(),false)
              assert.equal([...paths].filter(p=>p!==live&&disk.existsSync(p)).length,1)
              blocked=false
              assert.equal(await st.flushPurgeEdit(),true)
            }
            if(mode.toLowerCase().includes('stat')||mode.startsWith('access'))assert.ok(failed)
            if(noEdit)assert.ok(!disk.existsSync(saved))
            else assert.ok(injected&&disk.readFileSync(saved).equals(direct?Buffer.concat([edited,tail]):edited))
            assert.ok(!st.pendingPurgeEdit&&!disk.existsSync(isolated))
            return
          }
          if(variant.startsWith('purge planned small')){
            const full=()=>{throw Object.assign(Error('ENOSPC'),{code:13900020})}
            const edit=variant.includes('edit'),interrupt=variant.includes(' read ')
            const late=variant.endsWith('late'),collision=variant.endsWith('collision')
            let blocked=variant.endsWith('delayed'),failed=false,detached=false
            if(variant.endsWith('directory full'))fs.mkdirSync=full
            if(variant.endsWith('only file'))disk.unlinkSync(live)
            if(variant.endsWith('reserve')){
              const copyReserve=fs.copyFile
              fs.copyFile=async(fd,p)=>p.endsWith('/reserve.pdf')?copyReserve(fd,p):full()
              fs.unlinkSync=p=>{
                if(p.endsWith('/reserve.pdf')){
                  disk.writeSync(writer,edited,375313,1,375313)
                  injected=true
                }
                disk.unlinkSync(p)
              }
            }else if(!interrupt||variant.endsWith('full'))fs.copyFile=async(_,q)=>{
              if(variant.endsWith('silent'))return
              if(variant.endsWith('short')){
                paths.add(q)
                disk.writeFileSync(q,bytes.subarray(0,128),{flag:'wx'})
                return
              }
              full()
            }
            if(edit&&variant!=='purge planned small edit full'){
              fs.write=async()=>full()
              const write=fs.writeSync,remove=fs.unlinkSync
              fs.writeSync=(fd,data,opt)=>blocked?full():write(fd,data.slice(0,65537),opt)
              fs.unlinkSync=p=>{
                remove(p)
                if(collision&&p.endsWith('/detached.pdf'))disk.writeFileSync(saved,'new arrival')
              }
            }
            if(!edit)fs.unlinkSync=p=>{
              disk.unlinkSync(p)
              if(p.endsWith(late?'/reserve.pdf':'/detached.pdf'))detached=true
            }
            if(interrupt){
              fs.lseek=()=>{throw Error('no seek')}
              const method=variant.endsWith('async')||variant.endsWith('empty')?'read':'readSync'
              const read=fs[method]
              fs[method]=(fd,...args)=>{
                if(detached&&!failed){
                  failed=true
                  if(variant.endsWith('empty'))return 0
                  throw Error('read interrupted')
                }
                return read(fd,...args)
              }
            }
            assert.equal(await st.purgeBoundedCopy(saved,initial,sum,()=>true,isolated),!edit)
            if(blocked){
              assert.ok(!disk.existsSync(saved))
              blocked=false
              assert.equal(typeof retry,'function')
              retry()
              assert.ok(!st.pendingPurgeEdit)
            }
            if(interrupt)assert.ok(failed)
            if(collision){
              assert.equal(disk.readFileSync(saved,'utf8'),'new arrival')
              assert.equal(registrations.length,1)
              assert.ok(disk.readFileSync(registrations[0]).equals(edited))
            }else if(edit)assert.ok(injected&&disk.readFileSync(saved).equals(edited))
            else assert.ok(!disk.existsSync(saved))
            assert.ok(!disk.existsSync(isolated))
            return
          }
          if(['purge planned partial','purge planned empty','purge planned foreign prefix'].includes(variant)){
            const reserve=isolated+'/reserve.pdf'
            const access=fs.accessSync
            fs.copyFile=async()=>{
              paths.add(reserve)
              disk.writeFileSync(reserve,variant.endsWith('empty')?'':variant.endsWith('partial')?bytes.subarray(0,128):'other')
              throw Error('interrupted')
            }
            fs.accessSync=p=>{if(p===reserve&&disk.existsSync(p))throw Error('offline');return access(p)}
            assert.equal(await st.purgeHeldCopy(saved,reader,sum,()=>true,isolated),false)
            fs.accessSync=access
            assert.ok(disk.existsSync(reserve))
            const foreign=variant.endsWith('prefix')
            assert.equal(await st.retirePurgeIsolation(saved,isolated,st.purgeFileStamp(initial),sum,new Set(),()=>true),!foreign)
            assert.equal(disk.existsSync(reserve),foreign)
            assert.ok(disk.readFileSync(saved).equals(bytes))
            return
          }
          if(variant==='purge planned path copy'||variant==='purge planned invalid fd'){
            fs.copyFile=async(from,to)=>{
              if(typeof from==='number')throw Object.assign(Error('path only'),{code:variant.endsWith('fd')?13900020:13900031})
              paths.add(to);disk.copyFileSync(from,to)
            }
            fs.unlinkSync=p=>disk.unlinkSync(p)
            assert.ok(await st.purgeHeldCopy(saved,reader,sum,()=>true,isolated))
            assert.ok(!disk.existsSync(saved)&&!disk.existsSync(isolated))
            return
          }
          if(variant==='purge small edit'){
            assert.equal(await st.purgeBoundedCopy(saved,initial,sum,()=>true,isolated),false)
            assert.ok(injected&&disk.readFileSync(saved).equals(edited))
          }else{
            const access=fs.accessSync,unlink=fs.unlinkSync
            fs.accessSync=p=>{
              if(variant.endsWith('offline')&&p===isolated+'/detached.pdf'&&disk.existsSync(p))throw Error('offline')
              return access(p)
            }
            fs.unlinkSync=p=>{if(p.endsWith('/detached.pdf'))throw Error('busy');return unlink(p)}
            assert.equal(await st.purgeHeldCopy(saved,reader,sum,()=>true,isolated),false)
            assert.ok(disk.existsSync(isolated+'/detached.pdf'))
            fs.accessSync=access
            if(variant==='purge planned retry edit'){
              fs.unlinkSync=unlink
              assert.equal(await st.retirePurgeIsolation(saved,isolated,st.purgeFileStamp(initial),sum,new Set(),()=>true),false)
              assert.ok(injected&&disk.readFileSync(saved).equals(edited))
              return
            }
            fs.unlinkSync=p=>disk.unlinkSync(p)
            assert.ok(await st.retirePurgeIsolation(saved,isolated,st.purgeFileStamp(initial),sum,new Set(),()=>true))
            assert.ok(!disk.existsSync(saved))
          }
          assert.ok(!disk.existsSync(isolated))
          return
        }
        const unchanged=['purge unchanged','purge asynchronous','purge second copy','purge no seek'].includes(variant)
        assert.equal(await st.purgeHeldCopy(saved,reader,digest(saved)),unchanged)
        if(undo)assert.ok(writes>=2)
        if(unchanged)assert.ok(!disk.existsSync(saved))
        else if(variant==='purge undo error'||variant==='purge undo short'){
          assert.ok(!disk.existsSync(saved))
          assert.equal(registrations.length,1)
          const mixed=disk.readFileSync(registrations[0])
          assert.ok(!mixed.equals(bytes)&&!mixed.equals(edited))
        }
        else if(['purge interrupted','purge partial reserve','purge no space','purge busy','purge undo complete'].includes(variant))
          assert.ok(disk.readFileSync(saved).equals(bytes))
        else assert.ok(disk.readFileSync(saved).equals(edited))
        if(variant==='purge late edit')assert.equal(injected,true)
        if(variant==='purge watched edit')assert.ok(injected&&stopped)
        if(variant==='purge rotated'||variant==='purge coarse edit')assert.ok(injected)
        if(variant==='purge asynchronous')assert.equal(syncBytes,0)
        assert.ok([...dirs].every(dir=>dir===root||!disk.existsSync(dir)))
      }finally{fs.closeSync(reader);disk.closeSync(writer)}
      return
    }
    assert.equal(await st.retireLargeDuplicate(saved,live,fs.statSync(live),()=>true),variant==='none')
    assert.equal(injected,!['none','blocked','unsupported stat'].includes(variant))
    assert.ok(disk.readFileSync(live).equals(variant==='live'?edited:bytes))
    if(variant==='none')assert.equal(disk.existsSync(saved),false)
    else if(variant==='new writer'){
      assert.equal(disk.readFileSync(saved,'utf8'),'replacement')
      assert.equal(registrations.length,1)
      assert.ok(disk.readFileSync(registrations[0]).equals(edited))
    }else assert.ok(disk.readFileSync(saved).equals(injected&&variant!=='live'?edited:bytes))
    assert.ok([...dirs].every(dir=>dir===root||!disk.existsSync(dir)))
  })
}

for(const variant of ['0','+0','-0','-00'])for(const indirect of ['','Length']){
  test('retained PDF accepts an empty signed content stream: '+variant+' '+indirect,async t=>{
    const pdf=publicationPdf(indirect,variant,'','')
    const {st,row,ctx,docs,dest,inc,restart}=await retainedCleanupFixture(t,pdf.length,pdf)
    docs.set(inc,pdf)
    assert.ok(await st.syncLibraryStructure(ctx))
    assert.equal(docs.get(dest),pdf)
    assert.equal(restart().resolveAttachmentPath(row,ctx),dest)
  })
}

for(const variant of ['header','page tree','truncated','stale','receipt','receipt unpinned','receipt supplement']){
  test('retained PDF uses the verified staging copy despite stale trash: '+variant,async t=>{
    const pdf=revisionHistory(t).initial
    const {st,row,b,ctx,docs,dest,inc,trash,hash,restart}=await retainedCleanupFixture(t,pdf.length,pdf)
    const stale=variant==='header'?'!'+pdf.slice(1):variant==='page tree'?pdf.replace('/Kids [3','/Kids [9'):
      variant==='truncated'?'Z'.repeat(101):pdf.replace('300 300','300 305')
    const saved=inc+'.citeora-recovery-123-0'
    if(variant==='receipt unpinned'||variant==='receipt supplement'){
      row.promotionDigest=''
      row.isPrimary=variant!=='receipt supplement'
      await b.safeExecuteSql("UPDATE attachments SET promotionDigest='',isPrimary=? WHERE id=?",
        [row.isPrimary?1:0,row.id])
    }
    if(variant.startsWith('receipt')){
      docs.set(saved,pdf)
      await b.retainMigrationFallback(saved,row,hash(pdf))
    }
    docs.set(inc,pdf)
    docs.set(trash,stale)
    if(['header','truncated','page tree'].includes(variant))assert.equal(st.resolveAttachmentPath(row,ctx),inc)
    assert.equal(await st.syncLibraryStructure(ctx),false)
    for(let i=0;i<2;i++){
      assert.equal(docs.get(dest),pdf)
      assert.equal(docs.get(trash),stale)
      assert.ok(!docs.has(saved)&&!docs.has(inc))
      assert.equal(await b.retainedMigrationPath(saved),false)
      const next=restart()
      assert.equal(next.resolveAttachmentPath(row,ctx),dest)
      assert.ok(await next.syncLibraryStructure(ctx))
    }
  })
}

for(const variant of ['managed','legacy standard','article path','both invalid','removed','replaced','primary replaced']){
  test('reader ignores corrupt and vanishing PDF candidates: '+variant,async t=>{
    const pdf=revisionHistory(t).document(270000),bad=pdf.replace('/Kids [3','/Kids [9')
    const {st,row,ctx,docs,dest,inc,trash}=await retainedCleanupFixture(t,pdf.length,pdf)
    useRevisionScanner(t,st,docs,64*1024)
    const legacy='/mock/'+row.relativePath,custom='/mock/custom/main.pdf'
    if(variant==='primary replaced'){
      docs.set(dest,pdf)
      docs.set(inc,pdf)
      const digest=st.wrapperDigest
      st.wrapperDigest=async(p,...args)=>{
        const result=await digest(p,...args)
        if(p===dest)docs.set(p,bad)
        return result
      }
    }else if(variant==='managed'){
      docs.set(dest,bad)
      docs.set(inc,pdf)
    }else if(variant==='article path'){
      docs.set(dest,bad)
      docs.set(custom,pdf)
    }else if(variant==='legacy standard'){
      row.relativePath='custom/main.pdf'
      docs.set(legacy,bad)
      docs.set(custom,pdf)
    }else if(variant==='both invalid'){
      docs.set(inc,bad)
      docs.set(trash,bad)
    }else{
      docs.set(inc,bad)
      docs.set(legacy,pdf)
      const digest=st.sha256File
      st.sha256File=async(p,...args)=>{
        const result=await digest(p,...args)
        if(p===legacy)variant==='removed'?docs.delete(p):docs.set(p,bad)
        return result
      }
    }
    const rejected=new Set()
    assert.equal(await st.resolveReaderAttachmentPath(row,ctx,rejected,variant==='article path'?custom:''),
      ['managed','primary replaced'].includes(variant)?inc:['legacy standard','article path'].includes(variant)?custom:'')
    if(variant==='both invalid')assert.ok(rejected.has(inc)&&rejected.has(trash))
  })
}

for(const where of ['incoming','trash'])for(const failAt of [1,2]){
  test('reader retries the preferred PDF after one transient read error in '+where+' pass '+failAt,async t=>{
    const pdf=revisionHistory(t).initial
    const {st,row,ctx,docs,inc,trash}=await retainedCleanupFixture(t,pdf.length,pdf)
    const preferred=where==='incoming'?inc:trash
    docs.set('/mock/'+row.relativePath,pdf)
    docs.set(preferred,pdf.replace('300 300','300 305'))
    const digest=st.sha256File
    let busy=true,reads=0
    st.sha256File=async(p,...args)=>{
      if(busy&&p===preferred&&++reads===failAt){busy=false;throw Error('busy')}
      return digest(p,...args)
    }
    assert.equal(await st.resolveReaderAttachmentPath(row,ctx),preferred)
    assert.equal(busy,false)
  })
}

for(const variant of ['staging','trash','valid edit','permission lost']){
  test('reader checks competing large PDF page trees before publication: '+variant,async t=>{
    const pdf=revisionHistory(t).document(270000)
    const {st,row,ctx,docs,inc,trash}=await retainedCleanupFixture(t,pdf.length,pdf)
    useRevisionScanner(t,st,docs,64*1024)
    const legacy='/mock/'+row.relativePath
    const path=variant==='trash'?trash:inc
    docs.set(legacy,pdf)
    docs.set(path,variant==='valid edit'?pdf.replace('300 300','300 305'):pdf.replace('/Kids [3','/Kids [9'))
    const opening=st.resolveReaderAttachmentPath(row,ctx)
    if(variant==='permission lost')st.externalPermissionHealthy=false
    assert.equal(await opening,variant==='permission lost'?'':variant==='valid edit'?path:legacy)
  })
}

for(const variant of ['broken staging','broken trash','broken tree staging','broken tree trash',
  'stale staging','stale trash','both stale','relative']){
  test('retained PDF publication selects the verified legacy copy: '+variant,async t=>{
    const pdf=revisionHistory(t).initial
    const {st,row,b,ctx,docs,dest,inc,trash,restart}=await retainedCleanupFixture(t,pdf.length,pdf)
    if(variant==='relative'){
      row.relativePath='legacy/other/main.pdf'
      await b.safeExecuteSql('UPDATE attachments SET relativePath=? WHERE id=?',[row.relativePath,row.id])
    }
    const legacy='/mock/'+row.relativePath
    const other=variant.includes('tree')?pdf.replace('/Kids [3','/Kids [9'):
      variant.startsWith('broken')?'!'+pdf.slice(1):pdf.replace('300 300','300 305')
    const paths=variant==='both stale'?[trash,inc]:[variant.endsWith('trash')?trash:inc]
    docs.set(legacy,pdf)
    for(const path of paths)docs.set(path,other)
    if(variant.startsWith('broken'))assert.equal(st.resolveAttachmentPath(row,ctx),legacy)
    assert.equal(await st.syncLibraryStructure(ctx),false)
    for(let i=0;i<2;i++){
      assert.equal(docs.get(dest),pdf)
      assert.equal(docs.get(legacy),pdf)
      for(const path of paths)assert.equal(docs.get(path),other)
      const next=restart()
      assert.equal(next.resolveAttachmentPath(row,ctx),dest)
      assert.ok(await next.syncLibraryStructure(ctx))
    }
  })
}

for(const variant of ['none','same','staging','original name','legacy','during commit','changed trash',
  'private','private other','private same','private during commit','late edit','late sibling','root switch']){
  test('retained PDF expiration protects later wrapper writes: '+variant,async t=>{
    const pdf=revisionHistory(t).initial
    const {st,row,b,ctx,docs,dest,inc,trash,local,prefs}=await retainedCleanupFixture(t,pdf.length,pdf)
    const other=pdf.replace('300 300','300 305')
    const path=variant==='root switch'?trash.replace('/mock','/other'):
      variant==='private other'?local.replace('main.pdf','other.pdf'):variant.startsWith('private')?local:
      variant==='legacy'?'/mock/'+row.relativePath:
      variant==='original name'?inc.replace('main.pdf','original.pdf'):inc
    let gone=false
    let injected=false
    const sha=st.sha256File
    st.sha256File=async(p,...args)=>{
      const digest=await sha(p,...args)
      if(variant==='late edit'&&gone&&p===inc&&!injected){
        // The first lookup of incoming prepares the managed cleanup.
        // Target the subsequent verification after trash was hashed.
        if(trashHashed){docs.set(trash,other);injected=true}
      }
      if(gone&&p===trash){
        if(variant==='late sibling'&&trashHashed&&!injected){docs.set(inc,other);injected=true}
        trashHashed=true
      }
      return digest
    }
    let trashHashed=false
    const deleted={id:1,deletedAt:1}
    Object.assign(b,{
      queryTrashedLiteratureItemsKeysetPage:()=>gone?[]:[deleted],
      queryLiteratureItemById:()=>gone?null:deleted,
      queryAttachmentsByItemId:()=>gone?[]:[row],
      queryLiteratureItemsKeysetPage:()=>[],queryTrashedLiteratureItemsPage:()=>[],
      queryAllAttachmentsAfterId:()=>[],
      permanentlyDeleteLiteratureItem:()=>{
        if(variant.endsWith('during commit'))docs.set(path,other)
        if(variant==='root switch')prefs.setStorageUriAndWait('/other')
        if(variant==='changed trash')docs.set(trash,other)
        return gone=true
      }
    })
    const svc=load(source('services/TrashService'),{DBHelper:b,StorageService:st,hilog,
      PdfTextCache:{remove:noop,pruneOrphans:()=>0}},'TrashService')
    docs.set(trash,pdf)
    const conflict=['staging','original name','legacy','private','private other'].includes(variant)
    if(conflict||['same','private same','late edit','late sibling','root switch'].includes(variant))docs.set(path,conflict?other:pdf)
    const result=await svc.cleanupExpired(ctx)
    assert.equal(result.deleted,conflict?0:1)
    assert.equal(result.failed,conflict?1:0)
    assert.equal(gone,!conflict)
    assert.equal(docs.has(dest),false)
    if(variant==='late sibling'){
      assert.equal(injected,true)
      assert.equal(docs.get(trash),pdf)
      assert.equal(docs.get(path),other)
    }else if(variant==='late edit'||variant==='root switch'){
      assert.equal(injected,variant==='late edit')
      assert.equal(docs.get(trash),injected?other:pdf)
      assert.equal(docs.get(path),pdf)
    }else if(conflict||variant.endsWith('during commit')){
      assert.equal(docs.get(path),other)
      assert.equal(docs.get(trash),pdf)
      if(variant==='private during commit')assert.ok(await b.retainedMigrationPath(path))
      if(conflict){
        docs.delete(path)
        assert.equal((await svc.cleanupExpired(ctx)).deleted,1)
        assert.equal(docs.has(trash),false)
      }
    }else if(variant==='changed trash')assert.equal(docs.get(trash),other)
    else assert.ok(!docs.has(trash)&&!docs.has(path))
  })
}

for(const change of ['none','replace','other','after commit','same bytes new name','during release']){
  test('sandbox permanent deletion protects concurrent private files: '+change,async t=>{
    const {st,row,b,ctx,fs,docs,local,bytes,edit}=await retainedCleanupFixture(t,500)
    st.isExternalStorage=()=>false
    st.resolveAttachmentPath=()=>local
    docs.set(local,bytes)
    const incoming=change==='other'?local.replace('main','new'):
      change==='same bytes new name'?local.replace('main','original'):local
    let gone=false
    Object.assign(b,{
      queryAttachmentsByItemId:()=>gone?[]:[row],
      queryLiteratureItemById:()=>({id:1,deletedAt:1}),
      queryAllAttachmentsAfterId:()=>[],queryAllLiteratureItemIds:()=>[],
      permanentlyDeleteLiteratureItem:async()=>{
        await b.safeExecuteSql('DELETE FROM attachments WHERE id=?',[row.id])
        await b.safeExecuteSql('DELETE FROM local_articles WHERE id=1')
        if(change==='replace'||change==='other')docs.set(incoming,edit)
        if(change==='same bytes new name')docs.set(incoming,bytes)
        return gone=true
      }
    })
    const svc=load(source('services/TrashService'),{DBHelper:b,StorageService:st,hilog,
      PdfTextCache:{remove(){if(change==='after commit')docs.set(incoming,edit)}}},'TrashService')
    if(change==='during release'){
      const release=b.finishPdfIntent
      b.finishPdfIntent=async(key,owner)=>{
        await release(key,owner)
        if(key.startsWith('pdfPurge:')&&!docs.has(local)){
          docs.set(local,edit)
          const sweep=load(source('services/StorageService'),{DBHelper:b,fs,hilog},'StorageService')
          sweep.isExternalStorage=()=>false
          await sweep.cleanupOrphanedPrivateStorage(ctx)
        }
      }
    }
    assert.ok(await svc.permanentlyDelete(1,ctx,false))
    const next=load(source('services/StorageService'),{DBHelper:b,fs,hilog},'StorageService')
    next.isExternalStorage=()=>false
    await next.cleanupOrphanedPrivateStorage(ctx)
    if(change==='none')assert.ok(!docs.has(local))
    else assert.ok(docs.get(incoming)===(change==='same bytes new name'?bytes:edit),'arrival lost')
    assert.equal(await b.hasPrivatePurge(row.id),change!=='none')
  })
}

for(const mode of ['after commit','after commit new file','after commit read interrupted','after commit reads interrupted',
  'before commit','before commit reads interrupted']){
  test('private purge reconciles an ambiguous database acknowledgement: '+mode,async t=>{
    const {st,row,b,ctx,fs,docs,local,bytes,edit}=await retainedCleanupFixture(t,500)
    st.isExternalStorage=()=>false
    st.resolveAttachmentPath=()=>local
    docs.set(local,bytes)
    await b.safeExecuteSql('UPDATE local_articles SET deletedAt=1 WHERE id=1')
    b.queryAttachmentsByItemId=async()=>await b.queryLiteratureItemById(1)?[row]:[]
    const commit=b.store.commit
    b.store.commit=()=>{
      b.store.commit=commit
      if(mode.startsWith('after commit')){
        commit()
        if(mode.endsWith('new file'))docs.set(local,edit)
      }
      if(mode.endsWith('interrupted')){
        const query=b.queryLiteratureItemById
        let failures=mode.includes('reads')?2:1
        b.queryLiteratureItemById=async()=>{
          if(!--failures)b.queryLiteratureItemById=query
          throw Error('read interrupted')
        }
      }
      throw Error('acknowledgement lost')
    }
    const svc=load(source('services/TrashService'),{DBHelper:b,StorageService:st,hilog,
      PdfTextCache:{remove:noop}},'TrashService')
    b.queryTrashedLiteratureItemsKeysetPage=()=>[{id:1,deletedAt:1}]
    const report=await svc.emptyTrash(ctx)
    const deleted=mode.startsWith('after commit')
    assert.equal(report.deleted,Number(deleted))
    assert.equal(report.failed,Number(!deleted))
    assert.equal(report.pendingFiles,Number(mode.endsWith('new file')))
    assert.equal(await b.queryLiteratureItemById(1)===null,deleted)
    assert.equal(await b.hasPrivatePurge(row.id),mode.endsWith('new file'))
    b.queryAllAttachmentsAfterId=()=>[]
    const fresh=load(source('services/StorageService'),{DBHelper:b,fs,hilog},'StorageService')
    fresh.isExternalStorage=()=>false
    assert.equal(await fresh.cleanupOrphanedPrivateStorage(ctx),0)
    assert.equal(docs.get(local),deleted?(mode.endsWith('new file')?edit:undefined):bytes)
  })
}

for(const mode of ['marker only','same item new file','other owner','unknown file','pending own','pending foreign']){
  test('permanent deletion limits item-only folder cleanup to its own marker: '+mode,async t=>{
    const {DBHelper:b,db}=fixture(t)
    db.exec("INSERT INTO local_articles(id,deletedAt,title) VALUES(1,1,'trash')")
    const ctx={filesDir:'/private'},dir=ctx.filesDir+'/Storage/item-00000001'
    const {fs,docs}=memoryMetadataFiles('ok')
    const marker=dir+'/metadata.json',pdf=dir+'/new.pdf'
    const exists=p=>docs.has(p)||[...docs.keys()].some(q=>q.startsWith(p+'/'))
    Object.assign(fs,{accessSync:exists,
      statSync:p=>{if(!exists(p))throw Object.assign(Error('missing'),{code:13900002});return {size:docs.get(p)?.length}},
      lstatSync:p=>({isFile:()=>docs.has(p),isDirectory:()=>!docs.has(p),isSymbolicLink:()=>false}),
      listFileSync:p=>[...new Set([...docs.keys()].filter(q=>q.startsWith(p+'/')).map(q=>q.slice(p.length+1).split('/')[0]))]})
    if(mode!=='unknown file')docs.set(marker,JSON.stringify({item:{id:mode==='other owner'?2:1}}))
    const pending=marker+'.citeora-pending-abc123-1797900000000-0'
    if(mode.startsWith('pending'))docs.set(pending,JSON.stringify({schemaVersion:1,itemKey:'item-00000001',
      item:{id:mode==='pending own'?1:2},attachment:null,attachments:[],notes:[{content:'some notes'}]}))
    b.queryAttachmentsByItemId=()=>[]
    b.queryAllAttachmentsAfterId=()=>[]
    const make=()=>Object.assign(load(source('services/StorageService'),{DBHelper:b,fs,hilog},'StorageService'),
      {isExternalStorage:()=>false})
    const svc=load(source('services/TrashService'),{DBHelper:b,StorageService:make(),hilog,
      PdfTextCache:{remove(){if(mode.includes('file'))docs.set(pdf,'arrival')}}},'TrashService')
    assert.ok(await svc.permanentlyDelete(1,ctx,false))
    for(let i=0;i<2;i++){
      await make().cleanupOrphanedPrivateStorage(ctx)
      assert.equal(docs.has(marker),['other owner','same item new file','pending foreign'].includes(mode))
      assert.equal(docs.has(pending),mode==='pending foreign')
      if(mode.includes('file'))assert.equal(docs.get(pdf),'arrival')
    }
  })
}

test('retained PDF purge rollback cannot release a concurrent guard',async t=>{
  const pdf=revisionHistory(t).initial,edited=pdf.replace('300 300','300 305')
  const {st,row,b,ctx,fs,docs,trash,local}=await retainedCleanupFixture(t,pdf.length,pdf)
  docs.set(trash,pdf)
  await b.safeExecuteSql('UPDATE local_articles SET deletedAt=1 WHERE id=1')
  const svc=load(source('services/TrashService'),{DBHelper:b,StorageService:st,hilog,
    PdfTextCache:{remove:noop}},'TrashService')
  const guard=b.guardPrivatePurge,exec=b.store.executeSql,remove=b.permanentlyDeleteLiteratureItem
  let release,seen,first=true,fails=true,gone=false
  const before=new Promise(r=>seen=r),waiting=new Promise(r=>release=r)
  b.queryAttachmentsByItemId=()=>gone?[]:[row]
  b.guardPrivatePurge=async(...args)=>{
    const key=await guard(...args)
    if(first){first=false;seen();await waiting}
    return key
  }
  b.store.executeSql=(sql,...args)=>{
    if(fails&&sql.includes('DELETE FROM item_sync_keys')){fails=false;throw Error('transaction cancelled')}
    return exec(sql,...args)
  }
  b.permanentlyDeleteLiteratureItem=async(...args)=>{
    const ok=await remove(...args)
    if(ok){gone=true;docs.set(local,edited);st.externalPermissionHealthy=false}
    return ok
  }
  const pending=svc.permanentlyDelete(1,ctx,false)
  await before
  await assert.rejects(svc.permanentlyDelete(1,ctx,false),/transaction cancelled/)
  assert.ok(await b.hasPrivatePurge(row.id))
  release()
  assert.ok(await pending)
  b.queryAllLiteratureItemIds=()=>[]
  b.queryAllAttachmentsAfterId=()=>[]
  const next=load(source('services/StorageService'),{DBHelper:b,fs,hilog},'StorageService')
  next.getSandboxStorageDir=()=>ctx.filesDir+'/Storage'
  next.isExternalStorage=()=>false
  assert.equal(await next.cleanupOrphanedPrivateStorage(ctx),0)
  assert.equal(docs.get(local),edited)
})

for(const variant of ['switch','offline','query fault','cache fault','rollback','registered','registered other',
  'registered nested','registered external','registered relative','registered recovery',
  'single','private','incoming','large locked','large unavailable','large late trash','large late private','large late incoming',
  'large final trash','large final private','large final incoming','large interrupted','large new private',
  'large releasing','large committed','large smaller','large smaller bounded','large same bounded',
  'large metadata','large after cache','large reservation failure','large reservation offline',
  'large metadata transient','large metadata restart','large metadata restart new PDF',
  'large metadata restart new owner','large metadata restart invalid',
  'large metadata restart other attachment','large metadata restart other item',
  'large metadata restart reused directory',
  'large metadata restart no journal','large metadata restart journal offline',
  'large metadata restart release fault','large metadata restart checkpoint fault',
  'large metadata restart arrival offline','large metadata restart arrival guard busy',
  'large metadata restart arrival process loss','large metadata unlink ignored',
  'large guard retry with arrival','large finish retry with arrival','large finish retry empty']){
  test('retained PDF purge protects private content after commit: '+variant,async t=>{
    const large=variant.startsWith('large')
    const huge=['large new private','large releasing','large committed','large smaller'].includes(variant)
    const payload='%'+('X'.repeat(huge?2200000:large?300000:100000))+'\n0 0 300 300 re f'
    const pdf=variant==='single'?revisionHistory(t).initial:publicationPdf('',String(payload.length),'\n',payload)
    const other=variant==='single'?pdf.replace('300 300','300 305'):pdf.slice(0,12523)+'Y'+pdf.slice(12524)
    const {st,row,b,ctx,fs,docs,inc,trash,local,prefs}=await retainedCleanupFixture(t,pdf.length)
    const registered=variant.startsWith('registered')
    const path=variant==='registered external'?'/mock/'+row.relativePath:
      variant==='registered relative'?local.replace('main','nested/other'):
      variant==='registered recovery'?local.replace('main.pdf','.citeora-incoming/aaaa1111/other.pdf.citeora-recovery-11-2'):
      variant.endsWith(' trash')?trash:variant.endsWith(' incoming')?inc:
      variant==='registered other'?local.replace('main','other'):
      variant==='registered nested'?local.replace('main','nested/other'):
      variant==='single'?trash:variant==='incoming'?inc:local
    const changed=['single','private','incoming'].includes(variant)||variant.startsWith('large late')||variant.startsWith('large final')
    docs.set(trash,pdf)
    if(registered){
      docs.set(path,other)
      await b.retainMigrationFallback(variant==='registered relative'?path.slice(ctx.filesDir.length+1):path)
    }
    if(changed)docs.set(path,pdf)
    const sha=st.sha256File
    let gone=false,reads=0,locks=0
    st.sha256File=async(p,...args)=>{
      const digest=await sha(p,...args)
      if(changed&&gone&&p===trash&&args[0]===true&&++reads===(variant.startsWith('large final')?3:2))docs.set(path,other)
      return digest
    }
    if(large&&variant!=='large unavailable'){
      const open=fs.openSync,close=fs.closeSync
      fs.openSync=(...args)=>Object.assign(open(...args),{tryLock(){this.locked=true;locks++}})
      fs.closeSync=(file,...args)=>{if(file.locked)locks--;return close(file,...args)}
    }
    const deleted={id:1,deletedAt:1}
    Object.assign(b,{
      queryTrashedLiteratureItemsKeysetPage:()=>gone?[]:[deleted],
      queryLiteratureItemById:()=>gone?null:deleted,
      queryAttachmentsByItemId:()=>{
        if(gone&&variant==='query fault')throw Error('offline')
        return gone?[]:[row]
      },
      queryLiteratureItemsKeysetPage:()=>[],queryTrashedLiteratureItemsPage:()=>[],
      queryAllAttachmentsAfterId:()=>[],queryAllLiteratureItemIds:()=>gone?[]:[1],
      permanentlyDeleteLiteratureItem:async()=>{
        if(variant==='rollback')return false
        if(!changed&&!registered&&!large)docs.set(local,other)
        if(variant==='switch')prefs.setStorageUriAndWait('/other')
        if(variant==='offline')st.externalPermissionHealthy=false
        await b.safeExecuteSql('DELETE FROM attachments WHERE id=?',[row.id])
        await b.safeExecuteSql('DELETE FROM local_articles WHERE id=1')
        return gone=true
      }
    })
    const svc=load(source('services/TrashService'),{DBHelper:b,StorageService:st,hilog,
      PdfTextCache:{remove(){if(variant==='cache fault')throw Error('offline')},pruneOrphans:()=>0}},'TrashService')
    if(variant==='large interrupted')await b.guardPrivatePurge(row.id,'1:1')
    const metadata=local.replace('main.pdf','metadata.json')
    if(variant==='large metadata')docs.set(metadata,JSON.stringify({item:{id:row.itemId}}))
    const metadataFault=variant.startsWith('large metadata ')
    const purgeFault=variant.startsWith('large guard ')||variant.startsWith('large finish ')
    const marker=JSON.stringify({item:{id:row.itemId,title:'Private mirror'}})
    let offline=true,failures=0,arrived=false
    if(metadataFault){
      docs.set(metadata,marker)
      if(variant.endsWith('journal offline')||variant.endsWith('no journal')){
        const defer=b.deferPrivateMetadata
        let once=true
        b.deferPrivateMetadata=async(...args)=>{
          if(once||variant.endsWith('no journal')){once=false;throw Error('journal unavailable')}
          return defer(...args)
        }
      }
      if(variant.endsWith('unlink ignored')){
        offline=false
        const unlink=fs.unlinkSync
        fs.unlinkSync=p=>{if(p===metadata&&!failures){failures++;return}return unlink(p)}
      }
      const read=fs.readTextSync
      fs.readTextSync=(p,...args)=>{
        if(p===metadata&&gone&&offline){
          failures++
          if(variant==='large metadata transient')offline=false
          throw Error('private metadata unavailable')
        }
        return read(p,...args)
      }
    }
    if(purgeFault){
      const finish=b.finishPrivatePurge,guard=b.guardPrivatePurge
      let committed=false
      b.finishPrivatePurge=async(...args)=>{
        // The SQLite commit has succeeded before the provider reports failure.
        const cleared=await finish(...args)
        if(cleared&&!committed){
          committed=true
          if(variant.endsWith('with arrival')){
            docs.set(local,other)
            arrived=true
          }
          if(variant.startsWith('large finish ')){
            failures++
            throw Error('lost acknowledgement after guard release')
          }
        }
        return cleared
      }
      b.guardPrivatePurge=async(...args)=>{
        if(variant.startsWith('large guard ')&&arrived&&!failures){
          failures++
          throw Error('first attempt to restore the guard failed')
        }
        return guard(...args)
      }
    }
    let reservations=0
    if(variant.startsWith('large reservation')){
      const lookup=b.migrationReservedPaths
      b.migrationReservedPaths=async(...args)=>{
        if(!docs.has(trash)&&(++reservations===1||variant==='large reservation offline'))throw Error('offline')
        return lookup(...args)
      }
    }
    if(variant==='large after cache'){
      const clean=st.deleteItemFiles
      st.deleteItemFiles=async(...args)=>{
        docs.set(local,other)
        return clean(...args)
      }
    }
    if(huge){
      const stat=fs.statSync
      fs.statSync=p=>stat(p?.path??p)
      st.purgeHeldCopy=async p=>{
        assert.equal(p,trash)
        docs.delete(p)
        await Promise.resolve()
        if(variant==='large new private')docs.set(local,other)
        return true
      }
    }
    if(variant==='large releasing'||variant==='large committed'){
      const finish=b.finishPrivatePurge
      b.finishPrivatePurge=async(...args)=>{
        if(variant==='large releasing')docs.set(local,other)
        const cleared=await finish(...args)
        if(variant==='large committed')docs.set(local,other)
        return cleared
      }
    }
    const swap=variant.startsWith('large smaller')||variant==='large same bounded'
    const replacement=variant==='large same bounded'?other:revisionHistory(t).initial
    if(swap){
      const verify=st.verifiedPurgeCopies
      st.verifiedPurgeCopies=async(...args)=>{
        const digest=await verify(...args)
        if(digest&&args[2])docs.set(trash,replacement)
        return digest
      }
    }
    const result=await svc.cleanupExpired(ctx)
    if(variant==='large unavailable'){
      assert.equal(gone,false)
      assert.equal(result.failed,1)
      assert.equal(result.deleted,0)
      assert.ok(docs.get(trash)===pdf)
      return
    }
    assert.equal(gone,variant!=='rollback')
    assert.equal(locks,0)
    if(swap){
      assert.equal(docs.get(trash),replacement)
      assert.ok(await b.hasPrivatePurge(row.id))
      return
    }
    if(metadataFault||purgeFault){
      assert.equal(result.deleted,1)
      assert.equal(result.failed,0)
      assert.equal(docs.has(trash),false)
      assert.ok(failures>0)
      if(purgeFault){
        assert.equal(failures,1)
        assert.equal(arrived,variant.endsWith('with arrival'))
      }
      if(variant==='large metadata transient'){
        assert.equal(failures,1)
        assert.equal(docs.has(metadata),false)
        assert.equal(await b.hasPrivatePurge(row.id),false)
      }
      if(variant.startsWith('large metadata restart')){
        assert.equal(docs.get(metadata),marker)
        if(variant.endsWith('new PDF'))docs.set(local,other)
        if(variant.endsWith('new owner'))docs.set(metadata,JSON.stringify({item:{id:99}}))
        if(variant.endsWith('other attachment'))docs.set(metadata,JSON.stringify({
          item:{id:row.itemId},attachments:[{...row,id:'beef1234'}]}))
        if(variant.endsWith('other item'))docs.set(metadata,JSON.stringify({
          item:{id:row.itemId},attachment:{...row,itemId:99}}))
        if(variant.endsWith('reused directory'))await b.safeExecuteSql(
          'INSERT OR REPLACE INTO citeora_app_metadata(metadataKey,metadataValue) VALUES (?,?)',
          ['pdfVacated:'+row.id,'42:2'])
        if(variant.endsWith('invalid'))docs.set(metadata,'{')
      }
      if(variant.endsWith('release fault')||variant.endsWith('checkpoint fault')){
        const method=variant.endsWith('release fault')?'finishPrivatePurge':'finishPdfIntent'
        const orig=b[method]
        let once=true
        b[method]=async(...args)=>{
          if(once){once=false;throw Error('database busy')}
          return orig(...args)
        }
      }
      const late=variant.includes('restart arrival')
      if(late){
        const release=b.finishPdfIntent,register=b.guardPrivatePurge
        let blocked=2
        b.guardPrivatePurge=async(...args)=>{
          if(variant.endsWith('guard busy')&&blocked-->0)throw Error('busy')
          return register(...args)
        }
        b.finishPdfIntent=async(...args)=>{
          await release(...args)
          if(args[0].includes(':check:')){
            docs.set(local,other)
            if(variant.endsWith('offline')){
              const access=fs.accessSync
              fs.accessSync=p=>{
                if(p===local.slice(0,local.lastIndexOf('/'))){fs.accessSync=access;throw Error('offline')}
                return access(p)
              }
            }
            if(variant.endsWith('process loss')){
              const replacement=fixture(t).DBHelper
              replacement.store=b.store
              replacement.migrationStore=b.store
              replacement.queryAllAttachmentsAfterId=()=>[]
              replacement.queryAllLiteratureItemIds=()=>[]
              const fresh=load(source('services/StorageService'),{DBHelper:replacement,fs,hilog},'StorageService')
              fresh.isExternalStorage=()=>false
              await fresh.cleanupOrphanedPrivateStorage(ctx)
              arrived=true
            }
          }
        }
      }
      const keepPdf=arrived||late||variant.endsWith('new PDF')
      const keepMarker=variant.endsWith('new owner')||variant.endsWith('invalid')||
        variant.endsWith('other attachment')||variant.endsWith('other item')
      const before=docs.get(metadata)
      offline=false
      // Recreate the service to exclude protection held only in process memory.
      for(let pass=0;pass<2;pass++){
        const next=load(source('services/StorageService'),{DBHelper:b,fs,hilog},'StorageService')
        next.getSandboxStorageDir=()=>ctx.filesDir+'/Storage'
        next.isExternalStorage=()=>false
        const removed=await next.cleanupOrphanedPrivateStorage(ctx)
        if(variant.endsWith('process loss'))assert.ok(arrived)
        if(pass||keepPdf||keepMarker)assert.equal(removed,0)
        if(keepPdf)assert.ok(docs.get(local)===other,'new PDF must survive a restarted orphan sweep')
        if(keepMarker)assert.equal(docs.get(metadata),before)
        if(!keepPdf&&!keepMarker&&(pass||!variant.endsWith('fault'))){
          assert.equal(docs.has(metadata),false)
          assert.equal(await b.hasPrivatePurge(row.id),false)
        }
      }
      return
    }
    if(variant==='large metadata'||variant.startsWith('large reservation')){
      assert.equal(result.deleted,1)
      assert.equal(result.failed,0)
      assert.equal(docs.has(trash),false)
      assert.equal(docs.has(metadata),false)
      assert.equal(await b.hasPrivatePurge(row.id),variant==='large reservation offline')
      if(variant.startsWith('large reservation'))assert.ok(reservations>=2)
      return
    }
    if(['large new private','large releasing','large committed','large after cache'].includes(variant)){
      assert.equal(docs.get(local),other)
      assert.equal(await b.hasPrivatePurge(row.id),true)
      const next=load(source('services/StorageService'),{DBHelper:b,fs,hilog},'StorageService')
      next.getSandboxStorageDir=()=>ctx.filesDir+'/Storage'
      next.isExternalStorage=()=>false
      assert.equal(await next.cleanupOrphanedPrivateStorage(ctx),0)
      assert.equal(docs.get(local),other)
      return
    }
    if(variant==='rollback'||registered||variant==='large locked'||variant==='large interrupted'){
      assert.equal(await b.archiveHint('pdfPurge:'+row.id),'')
      assert.equal(await b.hasPrivatePurge(row.id),false)
      assert.equal(result.deleted,variant==='rollback'?0:1)
      assert.equal(docs.has(trash),variant==='rollback')
    }else assert.ok(docs.has(trash))
    if(variant==='rollback'||(large&&!changed))return
    if(changed)assert.ok(reads>=2)
    const next=load(source('services/StorageService'),{DBHelper:b,fs,hilog},'StorageService')
    next.getSandboxStorageDir=()=>ctx.filesDir+'/Storage'
    next.isExternalStorage=()=>false
    assert.equal(await next.cleanupOrphanedPrivateStorage(ctx),0)
    assert.equal(docs.get(path),other)
  })
}

for(const variant of ['busy','rollback','receipt','receipt only','receipt busy','concurrent',
  'busy read','busy receipt read','busy missing','root changed','mid projection switch','empty trash','only recovery',
  'busy managed','busy empty','empty trash replaced','finish interrupted','empty trash legacy',
  'empty trash stale','empty trash stale retry','empty trash active retry','empty trash lost placeholder',
  'empty trash legacy unscoped','empty trash legacy unscoped zero','empty trash refreshed',
  'empty trash legacy edited','empty trash legacy duplicate',
  'empty trash legacy pending','empty trash legacy offline','empty trash legacy stat','empty trash legacy conflict']){
  test('retained PDF restore intent survives publication interruption: '+variant,async t=>{
    const pdf=revisionHistory(t).initial,edited=pdf.replace('300 300','300 305')
    const {st,row,b,ctx,docs,fs,dest,inc,trash,restart,prefs,index}=await retainedCleanupFixture(t,pdf.length,pdf)
    const active=b.queryLiteratureItemsKeysetPage
    let trashed=false
    b.queryLiteratureItemsKeysetPage=(...args)=>trashed?[]:active(...args)
    b.queryTrashedLiteratureItemsPage=offset=>trashed&&!offset?[{id:1}]:[]
    b.queryAttachmentsByItemId=()=>[row]
    b.queryLiteratureItemDeletionStates=()=>new Map([[1,trashed?1:0]])
    b.moveLiteratureItemToTrash=async()=>{
      await b.safeExecuteSql('UPDATE local_articles SET deletedAt=1 WHERE id=1')
      trashed=true
    }
    const restore=b.restoreLiteratureItemFromTrash
    let release,seen,first=true,running
    b.restoreLiteratureItemFromTrash=async(...args)=>{
      await restore(...args)
      trashed=false
      if(variant==='root changed'){
        prefs.setStorageUriAndWait('/other')
        docs.set(inc.replace('/mock','/other'),pdf)
        docs.set(trash.replace('/mock','/other'),pdf.replace('300 300','300 309'))
      }
      release?.()
    }
    const svc=load(source('services/TrashService'),{DBHelper:b,StorageService:st},'TrashService')
    if(variant.startsWith('empty trash')||variant==='only recovery'){
      await b.moveLiteratureItemToTrash()
      if(variant.startsWith('empty trash')){
        docs.set(inc,pdf)
        docs.set(trash,'')
        if(!variant.startsWith('empty trash legacy'))assert.ok(await st.syncLibraryStructure(ctx))
      }else{
        const isolated=inc+'.citeora-recovery-111-0'
        docs.set(isolated,pdf)
        await b.retainMigrationFallback(isolated,row,row.promotionDigest)
      }
      if(variant==='empty trash replaced')docs.set(inc,edited)
      if(variant.startsWith('empty trash legacy unscoped')){
        // A pre-upgrade fallback was written before the real trash file reappeared.
        await b.safeExecuteSql('INSERT INTO citeora_app_metadata(metadataKey,metadataValue) VALUES (?,?)',
          ['pdfFallback:1:'+row.id,'\n'+row.promotionDigest+'\n'+inc])
        const zero=variant.endsWith(' zero')
        if(!zero)docs.delete(trash)
        await assert.rejects(svc.restore(1,ctx),/unscoped/)
        assert.ok((await b.queryLiteratureItemById(1)).deletedAt>0)
        assert.equal(await b.archiveHint('pdfRestore:1:'+row.id),'')
        assert.equal(await b.archiveHint('pdfFallback:1:'+row.id),'\n'+row.promotionDigest+'\n'+inc)
        assert.ok(!docs.has(dest))
        assert.equal(docs.get(inc),pdf)
        if(zero)assert.ok(await restart().syncLibraryStructure(ctx))
        else docs.set(trash,edited)
        await svc.restore(1,ctx)
        await restart().syncLibraryStructure(ctx)
        assert.equal(docs.get(dest),zero?pdf:edited)
        return
      }
      if(variant==='empty trash legacy conflict'){
        docs.set('/mock/'+row.relativePath,edited)
        assert.equal(await svc.restore(1,ctx),false)
        assert.equal(await restart().syncLibraryStructure(ctx),false)
        assert.ok(!docs.has(dest))
        return
      }
      if(variant==='empty trash legacy duplicate')docs.set('/mock/'+row.relativePath,pdf)
      if(variant==='empty trash legacy stat'){
        const stat=fs.lstatSync
        let once=true
        fs.lstatSync=(p,...args)=>{
          if(p===inc&&once){once=false;throw Error('offline')}
          return stat(p,...args)
        }
      }
      if(variant==='empty trash legacy offline'){
        const digest=st.sha256File
        let once=true
        st.sha256File=async(p,...args)=>{
          if(p===inc&&once){once=false;throw Error('offline')}
          return digest(p,...args)
        }
      }
      if(variant==='empty trash refreshed'||variant==='empty trash legacy edited'){
        docs.set(inc,edited)
        if(variant==='empty trash refreshed')assert.ok(await restart().syncLibraryStructure(ctx))
      }
      if(variant==='empty trash lost placeholder')docs.delete(trash)
      if(variant.includes('stale')||variant==='empty trash active retry'){
        docs.set(trash,edited)
        if(variant.includes('stale'))assert.equal(await restart().syncLibraryStructure(ctx),false)
        else{
          const copy=fs.copyFile
          fs.copyFile=()=>{throw Error('busy')}
          assert.equal(await svc.restore(1,ctx),false)
          fs.copyFile=copy
        }
        docs.set(trash,'')
        if(variant==='empty trash stale retry')await restart().syncLibraryStructure(ctx)
        if(trashed)assert.equal(await svc.restore(1,ctx),false)
        assert.equal(await restart().syncLibraryStructure(ctx),false)
        assert.ok(!docs.has(dest))
        assert.ok(await b.archiveHint('pdfRestore:1:'+row.id))
        docs.set(trash,edited)
        await restart().syncLibraryStructure(ctx)
        assert.equal(docs.get(dest),edited)
        return
      }
      if(variant==='empty trash legacy pending')await b.restoreLiteratureItemFromTrash(1,'/mock')
      else await svc.restore(1,ctx)
      if(variant==='empty trash replaced'){
        assert.ok(!docs.has(dest))
        assert.ok(await b.archiveHint('pdfRestore:1:'+row.id))
        docs.set(inc,pdf)
      }
      await restart().syncLibraryStructure(ctx)
      assert.equal(docs.get(dest),variant==='empty trash refreshed'||variant==='empty trash legacy edited'?edited:pdf)
      assert.equal(await b.archiveHint('pdfRestore:1:'+row.id),'')
      return
    }
    docs.set(dest,variant==='busy managed'?pdf:edited)
    assert.ok(await st.syncLibraryStructure(ctx))
    const previous=new Map(docs)
    docs.set(dest,edited)
    assert.ok(await svc.moveToTrash(1,ctx))
    if(variant!=='receipt only')docs.set(inc,pdf)
    const saved=inc+'.citeora-recovery-111-0'
    if(variant.includes('receipt')){
      docs.set(saved,pdf)
      await b.retainMigrationFallback(saved,row,row.promotionDigest)
    }
    const marker='pdfRestore:1:'+row.id
    if(variant==='rollback'){
      const execute=b.store.executeSql
      b.store.executeSql=(sql,...args)=>{
        if(sql.includes('pdfRestore:'))throw Error('busy')
        return execute(sql,...args)
      }
      await assert.rejects(svc.restore(1,ctx))
      assert.equal((await b.queryLiteratureItemById(1)).deletedAt,1)
      assert.equal(await b.archiveHint(marker),'')
      assert.equal(docs.get(trash),edited)
      return
    }
    if(variant==='concurrent'){
      const ready=new Promise(r=>seen=r),wait=new Promise(r=>release=r)
      b.queryLiteratureItemsKeysetPage=async(...args)=>{
        if(first){first=false;seen();await wait}
        return trashed?[]:active(...args)
      }
      running=st.syncLibraryStructure(ctx)
      await ready
    }
    const copy=fs.copyFile
    if(variant.includes('busy'))fs.copyFile=(p,q)=>{
      if(q.includes('main.pdf.citeora-publish-'))throw Error('busy')
      return copy(p,q)
    }
    if(variant==='mid projection switch'){
      const query=b.queryAllCollections
      b.queryAllCollections=()=>{
        prefs.setStorageUriAndWait('/other')
        docs.set(inc.replace('/mock','/other'),pdf)
        docs.set(trash.replace('/mock','/other'),pdf.replace('300 300','300 309'))
        return query()
      }
      assert.equal(await svc.restore(1,ctx),false)
      assert.ok(!docs.has(dest))
      assert.ok(await b.archiveHint(marker))
      b.queryAllCollections=query
      prefs.setStorageUriAndWait('/mock')
    }else if(variant==='finish interrupted'){
      const finish=b.finishPdfIntent
      b.finishPdfIntent=()=>{throw Error('interrupted')}
      assert.equal(await svc.restore(1,ctx),false)
      assert.equal(docs.get(dest),edited)
      assert.ok(await b.archiveHint(marker))
      b.finishPdfIntent=finish
    }else await svc.restore(1,ctx)
    await running
    fs.copyFile=copy
    if(variant==='root changed'){
      assert.equal(docs.has(dest.replace('/mock','/other')),false)
      assert.ok(await b.archiveHint(marker))
      prefs.setStorageUriAndWait('/mock')
    }
    if(variant.includes('busy')){
      assert.ok(await b.archiveHint(marker))
      assert.equal(docs.get(trash),edited)
      assert.equal(docs.has(dest),false)
    }
    if(variant==='busy managed'){
      for(const [k,v]of previous)docs.set(k,v)
      await index()
      assert.equal(restart().resolveAttachmentPath(row,ctx),dest)
      for(let i=0;i<2;i++){
        const next=restart()
        await next.syncLibraryStructure(ctx)
        assert.equal(docs.get(next.resolveAttachmentPath(row,ctx)),edited)
        assert.equal(docs.get(inc),pdf)
        assert.equal(await b.archiveHint(marker),'')
      }
      return
    }
    if(variant.endsWith('read')||variant==='busy missing'||variant==='busy empty'){
      const next=restart(),sha=next.sha256File
      let once=true
      if(variant==='busy missing')docs.delete(trash)
      else if(variant==='busy empty')docs.set(trash,'')
      else next.sha256File=(p,...args)=>{
        if(p===trash&&once){once=false;throw Error('offline')}
        return sha(p,...args)
      }
      assert.equal(await next.syncLibraryStructure(ctx),false)
      assert.equal(docs.has(dest),false)
      assert.ok(await b.archiveHint(marker))
      if(variant==='busy missing'||variant==='busy empty')docs.set(trash,edited)
    }
    for(let i=0;i<2;i++){
      const next=restart()
      await next.syncLibraryStructure(ctx)
      assert.equal(next.resolveAttachmentPath(row,ctx),dest)
      assert.equal(docs.get(dest),edited)
      if(variant!=='receipt only')assert.equal(docs.get(inc),pdf)
      if(variant.startsWith('receipt'))assert.equal(docs.get(saved),pdf)
      assert.equal(await b.archiveHint(marker),'')
    }
  })
}

for(const variant of ['original','edited','unpinned','supplement','restore','coarse','late competitor','identical',
  'historical staging','historical legacy']){
  test('retained PDF protects a conflicting trash original: '+variant,async t=>{
    const pdf=revisionHistory(t).initial
    const {st,row,b,ctx,docs,fs,dest,inc,trash,restart}=await retainedCleanupFixture(t,pdf.length,pdf)
    const historical=variant.startsWith('historical')
    const original=variant==='edited'||historical?pdf.replace('300 300','300 301'):pdf
    const other=historical?pdf:pdf.replace('300 300','300 305')
    const competingPath=variant==='historical legacy'?'/mock/'+row.relativePath:inc
    if(variant==='unpinned'||variant==='supplement'){
      row.promotionDigest=''
      row.isPrimary=variant!=='supplement'
      await b.safeExecuteSql("UPDATE attachments SET promotionDigest='',isPrimary=? WHERE id=?",
        [row.isPrimary?1:0,row.id])
    }
    const active=b.queryLiteratureItemsKeysetPage
    let trashed=false
    b.queryLiteratureItemsKeysetPage=(...args)=>trashed?[]:active(...args)
    b.queryTrashedLiteratureItemsPage=offset=>trashed&&!offset?[{id:row.itemId}]:[]
    b.queryAttachmentsByItemId=()=>[row]
    b.queryLiteratureItemDeletionStates=()=>new Map([[row.itemId,trashed?1:0]])
    b.moveLiteratureItemToTrash=()=>trashed=true
    b.restoreLiteratureItemFromTrash=()=>trashed=false
    const svc=load(source('services/TrashService'),{DBHelper:b,StorageService:st},'TrashService')
    docs.set(dest,original)
    assert.ok(await st.syncLibraryStructure(ctx))
    let tick=10
    const stamps=new Map(),stat=fs.statSync,move=fs.moveFileSync
    fs.statSync=p=>({...stat(p),ctime:stamps.get(p)??9})
    fs.moveFileSync=(p,q,n)=>{
      if(variant==='late competitor'&&q===trash)docs.set(q,other)
      if(variant!=='coarse')stamps.set(q,++tick)
      return move(p,q,n)
    }
    if(variant==='late competitor'){
      await assert.rejects(svc.moveToTrash(1,ctx),/已取消移入回收站/)
      assert.equal(trashed,false)
      assert.equal(docs.get(dest),original)
      assert.equal(docs.get(trash),other)
      return
    }
    assert.ok(await svc.moveToTrash(1,ctx))
    assert.ok(!docs.has(dest)&&docs.get(trash)===original)
    if(variant==='identical'){
      docs.set(inc,original)
      assert.ok(await restart().syncLibraryStructure(ctx))
      assert.ok(!docs.has(inc)&&docs.get(trash)===original)
      assert.ok(await svc.restore(1,ctx))
      assert.equal(docs.get(dest),original)
      return
    }
    docs.set(competingPath,other)
    assert.equal(restart().resolveAttachmentPath(row,ctx),trash)
    if(variant!=='restore')for(let i=0;i<2;i++){
      assert.equal(await restart().syncLibraryStructure(ctx),false)
      assert.equal(docs.get(trash),original)
      assert.equal(docs.get(competingPath),other)
    }
    assert.equal(await svc.restore(1,ctx),false)
    assert.equal(docs.get(dest),original)
    assert.equal(docs.get(competingPath),other)
    await restart().syncLibraryStructure(ctx)
    assert.equal(docs.get(dest),original)
    assert.equal(docs.get(competingPath),other)
    docs.delete(competingPath)
    assert.ok(await restart().syncLibraryStructure(ctx))
    assert.equal(docs.get(dest),original)
  })
}

for(const variant of ['unchanged','same size','unpinned','supplement']){
  test('retained PDF restores an edited category file through the trash: '+variant,async t=>{
    const pdf=revisionHistory(t).initial
    const {st,row,b,ctx,docs,dest,trash,restart}=await retainedCleanupFixture(t,pdf.length,pdf)
    const edited=variant==='unchanged'?pdf:pdf.replace('300 300','300 301')
    assert.equal(pdf.length,edited.length)
    if(variant==='unpinned'||variant==='supplement'){
      row.promotionDigest=''
      row.isPrimary=variant!=='supplement'
      await b.safeExecuteSql("UPDATE attachments SET promotionDigest='',isPrimary=? WHERE id=?",
        [row.isPrimary?1:0,row.id])
    }
    const active=b.queryLiteratureItemsKeysetPage
    let trashed=false
    b.queryLiteratureItemsKeysetPage=(...args)=>trashed?[]:active(...args)
    b.queryTrashedLiteratureItemsPage=offset=>trashed&&!offset?[{id:row.itemId}]:[]
    b.queryAttachmentsByItemId=()=>[row]
    b.queryLiteratureItemDeletionStates=()=>new Map([[row.itemId,trashed?1:0]])
    b.moveLiteratureItemToTrash=()=>trashed=true
    b.restoreLiteratureItemFromTrash=()=>trashed=false
    const svc=load(source('services/TrashService'),{DBHelper:b,StorageService:st},'TrashService')
    docs.set(dest,edited)
    assert.ok(st.hasPdfEnvelope(dest))
    assert.ok(await st.syncLibraryStructure(ctx))
    assert.ok(await svc.moveToTrash(row.itemId,ctx))
    assert.ok(!docs.has(dest)&&docs.get(trash)===edited)
    assert.ok(await svc.restore(row.itemId,ctx))
    assert.ok(docs.get(dest)===edited&&!docs.has(trash))
    const next=restart()
    assert.ok(await next.syncLibraryStructure(ctx))
    assert.equal(next.resolveAttachmentPath(row,ctx),dest)
    assert.ok(next.getBrowsableAttachmentFolderUri(row))
  })
}

for(const variant of ['header','catalog','page tree','trailer'])for(const origin of [
  'staging','trash','legacy','supplement','published','published supplement']){
  test('retained PDF structure is checked without a promotion digest: '+origin+' '+variant,async t=>{
    const pdf=revisionHistory(t).initial
    const broken=variant==='header'?'!'+pdf.slice(1):variant==='catalog'?pdf.replace('/Root 1','/Root 9'):
      variant==='page tree'?pdf.replace('/Kids [3','/Kids [9'):pdf.replace('trailer','xyzxxxx')
    assert.notEqual(broken,pdf)
    assert.equal(broken.length,pdf.length)
    const {b,row,ctx,docs,dest,inc,trash,restart}=await retainedCleanupFixture(t,pdf.length,pdf)
    row.promotionDigest=''
    row.isPrimary=!origin.includes('supplement')
    await b.safeExecuteSql("UPDATE attachments SET promotionDigest='',isPrimary=? WHERE id=?",
      [row.isPrimary?1:0,row.id])
    const conflict=origin.startsWith('published')
    const path=conflict?dest:origin==='legacy'?'/mock/'+row.relativePath:origin==='trash'?trash:inc
    docs.set(path,broken)
    if(conflict)docs.set(inc,pdf)
    for(let i=0;i<2;i++){
      const ok=await restart().syncLibraryStructure(ctx)
      assert.equal(docs.get(path),broken)
      if(conflict){
        assert.equal(ok,false)
        assert.equal(docs.get(inc),pdf)
      }else assert.equal(docs.has(dest),false)
    }
    docs.set(path,pdf)
    assert.ok(await restart().syncLibraryStructure(ctx))
    assert.equal(docs.get(dest),pdf)
    assert.equal(docs.has(inc),false)
  })
}

for(const variant of ['same bytes','replacement','new alias','uri alias','provider alias']){
  test('retained PDF registration replaces all completed removal aliases: '+variant,async t=>{
    const {b,row,ctx,docs,dest,inc,bytes,edit,hash,restart}=await retainedCleanupFixture(t)
    const saved=inc+'.citeora-recovery-123-0'
    const alias=variant==='provider alias'?'file://docs'+saved.replace('/abcdefab/','/%61bcdefab/'):
      variant==='uri alias'?'file://'+saved.replace('/abcdefab/','/%61bcdefab/'):saved.replace('/mock/','/mock/./')
    docs.set(saved,bytes)
    docs.set(dest,bytes)
    for(const key of [saved,alias])await b.retainMigrationFallback(key,row,row.promotionDigest)
    const exec=b.store.executeSql
    let deletes=0
    b.store.executeSql=(sql,...args)=>{
      if(sql.startsWith('DELETE FROM migration_retained_files')&&++deletes===2)throw Error('offline')
      return exec(sql,...args)
    }
    const first=restart()
    first.uriToPath=p=>p.startsWith('file://')?decodeURIComponent(new URL(p).pathname):p
    assert.equal(await first.syncLibraryStructure(ctx),false)
    assert.equal(deletes,2)
    assert.ok(!docs.has(saved)&&docs.get(dest)===bytes)
    b.store.executeSql=exec
    for(const key of [saved,alias])assert.ok(await b.retainedMigrationPath(key))
    const next=variant==='replacement'?edit:bytes
    row.promotionDigest=hash(next)
    await b.safeExecuteSql('UPDATE attachments SET promotionDigest=? WHERE id=?',[row.promotionDigest,row.id])
    docs.delete(dest)
    docs.set(saved,next)
    const registration=variant==='new alias'?saved.replace('/mock/','/mock//'):saved
    await b.retainMigrationFallback(registration,row,row.promotionDigest)
    const pending=new Set()
    const current=await b.retainedDuplicates(row,undefined,pending)
    assert.equal(pending.size,0)
    assert.deepEqual([...current.keys()],[registration])
    assert.ok(await restart().syncLibraryStructure(ctx))
    assert.ok(!docs.has(saved)&&docs.get(dest)===next)
    for(const key of [saved,alias,registration])assert.equal(await b.retainedMigrationPath(key),false)
  })
}

for(const busy of ['none','live','isolated']){
  test('large PDF cleanup respects a nonblocking file lock: '+busy,async t=>{
    const {st,fs,row,docs,dest,inc,bytes}=await retainedCleanupFixture(t)
    docs.set(dest,bytes)
    docs.set(inc,bytes)
    const open=fs.openSync,close=fs.closeSync,unlink=fs.unlinkSync
    const held=new Set()
    let retired=0,attempts=0
    fs.openSync=(p,...args)=>{
      const file=open(p,...args)
      file.tryLock=exclusive=>{
        attempts++
        assert.equal(exclusive,false)
        if((p===dest?'live':'isolated')===busy)throw Object.assign(Error('busy'),{code:13900034})
        held.add(file)
      }
      return file
    }
    fs.closeSync=file=>{held.delete(file);close(file)}
    fs.unlinkSync=p=>{
      if(p.includes('.citeora-recovery-')){
        assert.equal(held.size,2)
        retired++
      }
      unlink(p)
    }
    assert.equal(await st.removeExternalStagingAttachmentCopy(row),busy==='none')
    assert.equal(attempts,busy==='live'?1:2)
    assert.equal(held.size,0)
    assert.equal(retired,busy==='none'?1:0)
    assert.equal(docs.get(inc),busy==='none'?undefined:bytes)
    assert.equal(docs.get(dest),bytes)
  })
}

for(const pass of [1,2])test('reader retries the only valid fallback on pass '+pass,async t=>{
  const pdf=revisionHistory(t).document(270000)
  const {st,row,ctx,docs,dest,inc}=await retainedCleanupFixture(t,pdf.length,pdf)
  useRevisionScanner(t,st,docs,64*1024)
  docs.set(dest,pdf.replace('/Kids [3','/Kids [9'))
  docs.set(inc,pdf)
  const digest=st.wrapperDigest
  let reads=0
  st.wrapperDigest=(p,...args)=>p===inc&&++reads===pass?'':digest(p,...args)
  const rejected=new Set()
  assert.equal(await st.resolveReaderAttachmentPath(row,ctx,rejected),inc)
  assert.ok(rejected.has(dest)&&!rejected.has(inc))
})

test('orphan cleanup checks purge protection after the last ownership lookup',async t=>{
  const {row,b,ctx,docs,fs,local}=await retainedCleanupFixture(t)
  await b.safeExecuteSql('DELETE FROM attachments WHERE id=?',[row.id])
  await b.safeExecuteSql('DELETE FROM local_articles WHERE id=1')
  docs.set(local,'new private document')
  b.queryAllAttachmentsAfterId=()=>[]
  b.queryAllLiteratureItemIds=()=>[]
  const reserved=b.migrationReservedPaths
  b.migrationReservedPaths=async(...args)=>{
    const paths=await reserved(...args)
    await b.guardPrivatePurge(row.id,'2:2')
    return paths
  }
  const next=load(source('services/StorageService'),{DBHelper:b,fs,hilog},'StorageService')
  next.getSandboxStorageDir=()=>ctx.filesDir+'/Storage'
  next.isExternalStorage=()=>false
  assert.equal(await next.cleanupOrphanedPrivateStorage(ctx),0)
  assert.equal(docs.get(local),'new private document')
  assert.ok(await b.hasPrivatePurge(row.id))
})

test('orphan cleanup defers when a new owner commits during the purge guard query',async t=>{
  const {row,b,ctx,docs,fs,local}=await retainedCleanupFixture(t)
  await b.safeExecuteSql('DELETE FROM attachments WHERE id=?',[row.id])
  await b.safeExecuteSql('DELETE FROM local_articles WHERE id=1')
  docs.set(local,'new private document')
  b.queryAllAttachmentsAfterId=()=>[]
  b.queryAllLiteratureItemIds=()=>[]
  const guard=b.hasPrivatePurge
  b.hasPrivatePurge=async(...args)=>{
    const pending=await guard(...args)
    await b.safeExecuteSql('INSERT INTO local_articles(id,filePath,fileType) VALUES(2,?,?)',[row.relativePath,'pdf'])
    return pending
  }
  const next=load(source('services/StorageService'),{DBHelper:b,fs,hilog},'StorageService')
  next.getSandboxStorageDir=()=>ctx.filesDir+'/Storage'
  next.isExternalStorage=()=>false
  assert.equal(await next.cleanupOrphanedPrivateStorage(ctx),0)
  assert.equal(docs.get(local),'new private document')
  assert.equal((await b.queryLiteratureItemById(2)).filePath,row.relativePath)
})

for(const external of [false,true])for(const change of ['bigint','generation','renamed','transient lock',
  'accessSync','listFileSync','lstatSync','replace on move','replace on unlink','busy rename',
  'pending own','pending partial','pending foreign','pending changed','rename acknowledged late',
  'unlink ignored','long filename','missing move','different inode','persistent lock','missing lock']){
  test('permanent PDF snapshot '+(external?'external':'sandbox')+': '+change,async t=>{
    const payload='%'+('X'.repeat(300000))+'\n0 0 300 300 re f'
    const pdf=publicationPdf('',String(payload.length),'\n',payload)
    const edited=pdf.slice(0,12523)+'Y'+pdf.slice(12524)
    const {st,row,b,ctx,fs,docs,trash,local}=await retainedCleanupFixture(t,pdf.length)
    let path=external?trash:local
    const dir=local.slice(0,local.lastIndexOf('/'))
    if(change==='long filename'){
      row.fileName='文'.repeat(82)+'.pdf'
      row.relativePath=row.relativePath.replace('main.pdf',row.fileName)
      path=path.replace('main.pdf',row.fileName)
      await b.safeExecuteSql('UPDATE attachments SET fileName=?,relativePath=? WHERE id=?',[row.fileName,row.relativePath,row.id])
    }
    if(!external){st.isExternalStorage=()=>false;st.resolveAttachmentPath=()=>path}
    docs.set(path,pdf)
    await b.safeExecuteSql('UPDATE local_articles SET deletedAt=1 WHERE id=1')
    let gone=false,injected=false,locks=0,active=row
    b.queryAttachmentsByItemId=()=>gone?[]:[active]
    b.queryAllLiteratureItemIds=()=>gone?[]:[1]
    b.queryAllAttachmentsAfterId=()=>[]
    const svc=load(source('services/TrashService'),{DBHelper:b,StorageService:st,hilog,
      PdfTextCache:{remove:noop}},'TrashService')
    const pending=dir+'/metadata.json.citeora-pending-abc123-1797900000000-0'
    const own=JSON.stringify({schemaVersion:1,item:{id:1},attachment:row,attachments:[row],generatedAt:1797900000000})
    const foreign=JSON.stringify({...JSON.parse(own),item:{id:99}})
    if(change.startsWith('pending '))docs.set(pending,change==='pending foreign'?foreign:
      change==='pending partial'?'{"item":':own)
    const open=fs.openSync,close=fs.closeSync
    fs.openSync=(...args)=>Object.assign(open(...args),{tryLock(){
      if(change==='transient lock'&&!injected){injected=true;throw Error('busy')}
      if(change==='persistent lock'){injected=true;throw Error('busy')}
      this.locked=true
      locks++
    }})
    if(change==='missing lock')fs.openSync=(...args)=>{injected=true;return open(...args)}
    fs.closeSync=(file,...args)=>{if(file.locked)locks--;return close(file,...args)}
    if(change==='bigint'){
      const stat=fs.statSync
      fs.statSync=p=>({...stat(p),ino:9007199254740993n,mtimeNs:1797900000000000001n,ctimeNs:1797900000000000011n})
    }
    if(['accessSync','lstatSync','listFileSync'].includes(change)){
      if(external)docs.set(local,pdf)
      const operation=fs[change]
      fs[change]=(p,...args)=>{
        if(gone&&!injected&&p===dir){injected=true;throw Error('offline')}
        return operation(p,...args)
      }
    }
    if(change==='generation'||change==='renamed'){
      const ensure=st.ensureRecoverableItemFiles
      st.ensureRecoverableItemFiles=async(...args)=>{
        const ok=await ensure(...args)
        active=change==='generation'?{...row,createdTime:888}:
          {...row,fileName:'new.pdf',relativePath:row.relativePath.replace('main','new')}
        await b.safeExecuteSql('UPDATE attachments SET fileName=?,relativePath=?,createdTime=? WHERE id=?',
          [active.fileName,active.relativePath,active.createdTime,row.id])
        injected=true
        return ok
      }
    }
    const remove=b.permanentlyDeleteLiteratureItem
    b.permanentlyDeleteLiteratureItem=async(...args)=>{
      gone=await remove(...args)
      if(change==='pending changed')docs.set(pending,foreign)
      return gone
    }
    const move=fs.moveFileSync,unlink=fs.unlinkSync
    fs.moveFileSync=(from,to,mode)=>{
      if(from===path&&gone&&!injected){
        if(change==='busy rename'){injected=true;throw Error('busy')}
        if(change==='replace on move'){docs.set(path,edited);injected=true}
        if(change==='rename acknowledged late'){injected=true;move(from,to,mode);throw Error('lost acknowledgement')}
        if(change==='long filename'){
          injected=true
          if(Buffer.byteLength(to.slice(to.lastIndexOf('/')+1))>255)throw Error('name too long')
        }
        if(change==='different inode'){
          injected=true
          const stat=fs.statSync
          fs.statSync=p=>p===to?{...stat(p),ino:123}:stat(p)
        }
      }
      return move(from,to,mode)
    }
    if(change==='missing move')delete fs.moveFileSync
    fs.unlinkSync=p=>{
      if(change==='replace on unlink'&&gone&&!injected){docs.set(path,edited);injected=true}
      if(change==='unlink ignored'&&gone&&!injected){injected=true;return}
      return unlink(p)
    }
    const result=await svc.permanentlyDelete(1,ctx,false)
    assert.equal(locks,0)
    if(['generation','renamed','missing move','persistent lock','missing lock'].includes(change)){
      if(change!=='missing move')assert.ok(injected)
      assert.equal(result,false)
      assert.equal((await b.queryLiteratureItemById(1)).deletedAt,1)
      assert.ok(docs.get(path)===pdf)
      return
    }
    assert.equal(result,true)
    if(!change.startsWith('pending ')&&change!=='bigint')assert.ok(injected)
    const deferred=change==='different inode'
    if(deferred)assert.ok(await b.hasPrivatePurge(row.id))
    const next=load(source('services/StorageService'),{DBHelper:b,fs,hilog},'StorageService')
    next.getSandboxStorageDir=()=>ctx.filesDir+'/Storage'
    next.isExternalStorage=()=>false
    await next.cleanupOrphanedPrivateStorage(ctx)
    if(change.startsWith('replace '))assert.ok(docs.get(path)===edited,'concurrent PDF lost')
    else if(deferred){
      assert.ok(docs.get(path)===pdf,'provider error must leave the PDF reachable')
      // Changing the active root must not clear an outstanding purge plan.
      assert.equal(await b.hasPrivatePurge(row.id),true)
    }
    else{
      assert.ok(!docs.has(path)&&!docs.has(local),'verified PDF left behind')
      assert.equal(await b.retainedMigrationPath(local),false)
    }
    if(change.startsWith('pending ')&&change!=='pending own'){
      assert.equal(docs.get(pending),change==='pending partial'?'{"item":':foreign)
      assert.ok(await b.hasPrivatePurge(row.id))
    }else assert.ok(!docs.has(pending))
  })
}

for(const external of [false,true])for(const mode of ['sequential','sequential save','limited','short','short edit']){
  test('permanent purge provider reads '+(external?'external':'sandbox')+': '+mode,async t=>{
    const payload='%'+('X'.repeat(mode.startsWith('short')?300000:1400000))+'\n0 0 300 300 re f'
    const pdf=publicationPdf('',String(payload.length),'\n',payload)
    const edited=pdf.slice(0,252523)+'Y'+pdf.slice(252524)
    const {st,row,b,ctx,fs,docs,trash,local}=await retainedCleanupFixture(t,pdf.length)
    const target=external?trash:local
    if(!external)st.isExternalStorage=()=>false
    docs.set(target,pdf)
    await b.safeExecuteSql('UPDATE local_articles SET deletedAt=1 WHERE id=1')
    let gone=false,editedDuringRead=false,reads=0,maxBytes=0,probes=0
    const remove=b.permanentlyDeleteLiteratureItem
    b.permanentlyDeleteLiteratureItem=async(...args)=>{gone=await remove(...args);return gone}
    b.queryAttachmentsByItemId=()=>gone?[]:[row]
    const open=fs.openSync,stat=fs.statSync,read=fs.readSync
    fs.openSync=(...args)=>Object.assign(open(...args),{tryLock:noop})
    const sequential=mode.startsWith('sequential')
    let detached=pdf,changed=false,postReads=0
    if(sequential){
      // File descriptors keep their original inode across move and unlink.
      const initial=stat(target),unlink=fs.unlinkSync,write=fs.writeSync
      fs.mkdirSync=noop
      fs.statSync=p=>p?.path===target?initial:stat(p?.path??p)
      fs.lseek=()=>{throw Error('ESPIPE')}
      fs.unlinkSync=p=>{
        if(gone&&docs.get(p)===pdf&&mode==='sequential save'){
          detached=edited
          changed=true
        }
        return unlink(p)
      }
      const lockedOpen=fs.openSync
      fs.openSync=(p,flags)=>{
        if(flags&&p.includes('.citeora-recovery-')&&!docs.has(p))docs.set(p,'')
        return lockedOpen(p,flags)
      }
      fs.writeSync=(fd,data)=>{
        if(!fd.path)return write(fd,data)
        docs.set(fd.path,docs.get(fd.path)+Buffer.from(data).toString())
        return data.byteLength
      }
    }
    fs.readSync=(fd,buf,opts)=>{
      if(fd.path!==target)return read(fd,buf,opts)
      maxBytes=Math.max(maxBytes,buf.byteLength)
      if(mode==='limited'&&buf.byteLength>1024*1024)throw Error('read limit exceeded')
      if(sequential&&opts?.offset!==undefined){probes++;throw Error('ESPIPE')}
      if(sequential&&!docs.has(target)){
        postReads++
        const count=Buffer.from(detached).copy(Buffer.from(buf),0,fd.offset)
        fd.offset+=count
        return count
      }
      if(!mode.startsWith('short'))return read(fd,buf,opts)
      const from=opts?.offset??fd.offset
      const count=Buffer.from(docs.get(target)).copy(Buffer.from(buf),0,from,from+65536)
      if(opts?.offset===undefined)fd.offset+=count
      if(count&&++reads===1&&mode==='short edit'){
        queueMicrotask(()=>{docs.set(target,edited);editedDuringRead=true})
      }
      return count
    }
    const Sha256Compat=load(source('utils/Sha256Compat'),{canIUse:()=>false},'Sha256Compat')
    const real=load(source('services/StorageService'),{fs,hilog,Sha256Compat,
      ServiceMsg:{format:key=>key}},'StorageService')
    real.yieldToUi=async()=>{}
    st.sha256File=real.sha256File
    const svc=load(source('services/TrashService'),{DBHelper:b,StorageService:st,hilog,
      PdfTextCache:{remove:noop}},'TrashService')
    const report={pendingFiles:0}
    const result=await svc.permanentlyDelete(1,ctx,false,undefined,report)
    if(sequential)assert.ok(probes>=2&&postReads>0)
    if(mode==='sequential save'){
      assert.ok(changed&&gone&&result)
      assert.equal(report.pendingFiles,1)
      assert.ok(docs.get(target)===edited)
      assert.ok(await b.hasPrivatePurge(row.id))
      return
    }
    assert.equal(editedDuringRead,mode==='short edit')
    assert.equal(result,!editedDuringRead)
    assert.equal(gone,result)
    assert.equal(report.pendingFiles,0)
    assert.equal(await b.hasPrivatePurge(row.id),false)
    if(mode==='limited')assert.ok(maxBytes<=1024*1024)
    if(editedDuringRead){
      assert.ok(docs.get(target)===edited)
      assert.equal((await b.queryLiteratureItemById(1)).deletedAt,1)
    }else assert.ok(!docs.has(target))
  })
}

for(const mode of ['seek','short async']){
  test('permanent purge rechecks the detached descriptor with '+mode+' reads',async t=>{
    const {st,fs,docs,local,row,b,ctx,bytes}=await retainedCleanupFixture(t,1400000)
    const data=bytes.slice(0,342767)+'Z'+bytes.slice(342768)
    docs.set(local,data)
    st.isExternalStorage=()=>false
    await b.safeExecuteSql('UPDATE local_articles SET deletedAt=1 WHERE id=1')
    let gone=false,reads=0,unlinked=false
    const remove=b.permanentlyDeleteLiteratureItem
    b.permanentlyDeleteLiteratureItem=async(...args)=>{gone=await remove(...args);return gone}
    b.queryAttachmentsByItemId=()=>gone?[]:[row]
    const open=fs.openSync,stat=fs.statSync,read=fs.readSync,copy=fs.copyFile,unlink=fs.unlinkSync
    fs.mkdirSync=noop
    fs.openSync=(...args)=>Object.assign(open(...args),{tryLock:noop})
    fs.statSync=p=>p?.path===local&&!docs.has(local)?{size:data.length,ino:2,mtime:9,ctime:9}:stat(p?.path??p)
    fs.copyFile=(p,q)=>copy(p?.path??p,q)
    fs.unlinkSync=p=>{if(p.endsWith('/detached.pdf'))unlinked=true;return unlink(p)}
    const readBlock=(fd,buf,opts,asyncRead)=>{
      if(!fd?.path)return read(fd,buf,opts)
      if(opts?.offset!==undefined&&mode==='seek')throw Error('ESPIPE')
      const from=opts?.offset??fd.offset
      const source=fd.path===local?data:docs.get(fd.path)
      const limit=asyncRead&&mode==='short async'?(fd.path===local?65535:32767):buf.byteLength
      const n=Buffer.from(source).copy(Buffer.from(buf),0,from,from+limit)
      if(!opts)fd.offset+=n
      if(asyncRead&&unlinked)reads++
      return n
    }
    fs.readSync=(fd,buf,opts)=>readBlock(fd,buf,opts,false)
    fs.read=async(fd,buf,opts)=>readBlock(fd,buf,opts,true)
    const svc=load(source('services/TrashService'),{DBHelper:b,StorageService:st,hilog,
      PdfTextCache:{remove:noop}},'TrashService')
    const report={pendingFiles:0}
    assert.ok(await svc.permanentlyDelete(1,ctx,false,undefined,report))
    assert.ok(gone&&unlinked&&reads>0)
    assert.equal(report.pendingFiles,0)
    assert.equal(await b.hasPrivatePurge(row.id),false)
    assert.ok(!docs.has(local))
  })
}

for(const mode of ['sync','async','after commit','different splits','edited mirror','truncated','small']){
  test('permanent purge compares complete mirrors after short reads: '+mode,async t=>{
    const {st,fs,docs,trash,inc,bytes,b,row,ctx}=await retainedCleanupFixture(t,mode==='small'?150000:300000)
    const edited=bytes.slice(0,103907)+'Y'+bytes.slice(103908)
    docs.set(trash,bytes)
    docs.set(inc,mode==='edited mirror'?edited:bytes)
    await b.safeExecuteSql('UPDATE local_articles SET deletedAt=1 WHERE id=1')
    let gone=false,short=0
    const remove=b.permanentlyDeleteLiteratureItem
    b.permanentlyDeleteLiteratureItem=async(...args)=>{gone=await remove(...args);return gone}
    b.queryAttachmentsByItemId=()=>gone?[]:[row]
    const open=fs.openSync,read=fs.readSync
    fs.openSync=(...args)=>Object.assign(open(...args),{tryLock:noop})
    const readBlock=(fd,buf,opt,asyncRead)=>{
      if(!fd.path||mode==='after commit'&&!gone||mode==='sync'&&asyncRead||mode==='async'&&!asyncRead)
        return read(fd,buf,opt)
      const from=opt?.offset??fd.offset
      if(mode==='truncated'&&fd.path===inc&&from>=65535)return 0
      const limit=fd.path===inc?65535:32767
      const n=Buffer.from(docs.get(fd.path)).copy(Buffer.from(buf),0,from,from+limit)
      if(!opt)fd.offset+=n
      if(n&&n<buf.byteLength)short++
      return n
    }
    fs.readSync=(fd,buf,opt)=>readBlock(fd,buf,opt,false)
    fs.read=async(fd,buf,opt)=>readBlock(fd,buf,opt,true)
    const svc=load(source('services/TrashService'),{DBHelper:b,StorageService:st,hilog,
      PdfTextCache:{remove:noop}},'TrashService')
    const report={pendingFiles:0}
    const removed=await svc.permanentlyDelete(1,ctx,false,undefined,report)
    assert.ok(short>0)
    assert.equal(removed,!['edited mirror','truncated'].includes(mode))
    assert.equal(gone,removed)
    assert.equal(report.pendingFiles,0)
    assert.equal(await b.hasPrivatePurge(row.id),false)
    if(removed)assert.ok(!docs.has(inc)&&!docs.has(trash))
    else assert.ok(docs.get(inc)===(mode==='edited mirror'?edited:bytes)&&docs.get(trash)===bytes)
  })
}

for(const external of [false,true])for(const watch of [false,true]){
  test('permanent purge rejects a save on initial lock contention '+(external?'external':'sandbox')+' watch '+watch,async t=>{
    const {st,fs,docs,trash,local,b,row,bytes,ctx}=await retainedCleanupFixture(t,2400000)
    const target=external?trash:local
    const edited=bytes.slice(0,12523)+'Y'+bytes.slice(12524)
    if(!external)st.isExternalStorage=()=>false
    docs.set(target,bytes)
    await b.safeExecuteSql('UPDATE local_articles SET deletedAt=1 WHERE id=1')
    b.queryAttachmentsByItemId=()=>[row]
    const stat=fs.statSync,open=fs.openSync
    fs.statSync=p=>stat(p?.path??p)
    fs.read=async(fd,buf,opt)=>fs.readSync(fd,buf,opt)
    let saved=false,notify,stopped=false
    if(watch)fs.createWatcher=(_,mask,fn)=>({start(){notify=fn},stop(){stopped=true}})
    fs.openSync=(p,...args)=>Object.assign(open(p,...args),{tryLock(){
      if(saved||p!==target)return
      saved=true
      docs.set(target,edited)
      notify?.()
      throw Error('busy')
    }})
    const svc=load(source('services/TrashService'),{DBHelper:b,StorageService:st,hilog,
      PdfTextCache:{remove:noop}},'TrashService')
    assert.equal(await svc.permanentlyDelete(1,ctx,false),false)
    assert.ok(saved&&docs.get(target)===edited)
    assert.equal(stopped,watch)
    assert.equal((await b.queryLiteratureItemById(1)).deletedAt,1)
    assert.equal(await b.hasPrivatePurge(row.id),false)
  })
}

for(const mode of ['replaced inode','in-place change','moved away']){
  test('purge edit resumes after an interrupted copy is '+mode,async t=>{
    const {st,restart,b,fs,docs,local,edit,hash}=await retainedCleanupFixture(t,300000)
    const isolation=local+'.citeora-recovery-1777777777777-1'
    const copy=local+'.citeora-recovery-1777777777777-2'
    const query=b.store.querySql,stat=fs.statSync,open=fs.openSync
    b.store.querySql=(...args)=>{
      const rows=query(...args)
      rows.getBlob=i=>rows.getString(i)
      return rows
    }
    fs.statSync=p=>stat(p?.path??p)
    fs.openSync=(p,flags)=>{
      if(flags&&!docs.has(p))docs.set(p,'')
      return open(p,flags)
    }
    fs.writeSync=(fd,buf)=>{
      docs.set(fd.path,docs.get(fd.path)+Buffer.from(buf).toString())
      return buf.byteLength
    }
    const replacement='X'.repeat(edit.length)
    if(mode!=='moved away')docs.set(copy,replacement)
    await b.savePurgeRecovery(isolation,JSON.stringify({
      path:local,copy,inode:mode==='replaced inode'?'3':'2',size:edit.length,digest:hash(edit)
    }),new Uint8Array(Buffer.from(edit)))
    const next=restart()
    if(!await st.resumePurgeEdit(local,isolation,()=>true)){
      clearTimeout(st.pendingPurgeEdit?.retry)
      const ok=await next.resumePurgeEdit(local,isolation,()=>true)
      clearTimeout(next.pendingPurgeEdit?.retry)
      assert.equal(ok,true)
    }
    assert.ok(docs.get(local)===edit)
    assert.ok(mode==='moved away'?!docs.has(copy):docs.get(copy)===replacement)
    assert.equal(await b.archiveHint('pdfEdit:'+isolation),'')
  })
}

test('purge edit writes and verifies a short stream without writer descriptor metadata',async t=>{
  const {st,docs,local,edit,hash,fs}=await retainedCleanupFixture(t,300000)
  const open=fs.openSync,stat=fs.statSync
  let writes=0
  fs.openSync=(p,mode)=>{
    if(mode&&!docs.has(p))docs.set(p,'')
    return open(p,mode)
  }
  fs.statSync=p=>{
    if(p?.path)throw Error('no descriptor metadata')
    return stat(p)
  }
  fs.writeSync=(fd,buf)=>{
    writes++
    const block=Buffer.from(buf).subarray(0,8191)
    docs.set(fd.path,docs.get(fd.path)+block.toString())
    return block.length
  }
  st.pendingPurgeEdit={path:local,bytes:new Uint8Array(Buffer.from(edit)),digest:hash(edit),retry:1}
  assert.ok(await st.flushPurgeEdit())
  assert.ok(writes>1&&docs.get(local)===edit&&!st.pendingPurgeEdit)
  assert.equal([...docs.keys()].filter(p=>p.startsWith(local+'.citeora-recovery-')).length,0)
})

for(const mode of ['append','occupied','interrupted','short writes','known length']){
  test('permanent purge streams a sequential save beyond eight MiB: '+mode,async t=>{
    const {st,fs,docs,local,bytes,hash}=await retainedCleanupFixture(t,120000)
    const isolated=local+'.citeora-recovery-1777777777777-1'
    const updated=bytes+'P'.repeat(8388609)
    const open=fs.openSync,read=fs.readSync,unlink=fs.unlinkSync
    const stat=fs.statSync
    let detached=false,position=0,reads=0
    docs.set(isolated,bytes)
    fs.openSync=(p,flags)=>{
      if(flags&&!docs.has(p))docs.set(p,'')
      return open(p,flags)
    }
    fs.statSync=p=>{
      if(p?.path)throw Error('no fd metadata')
      return stat(p)
    }
    fs.unlinkSync=p=>{
      unlink(p)
      if(p===isolated){
        detached=true
        if(mode==='occupied')docs.set(local,'other PDF')
      }
    }
    fs.readSync=(fd,buffer,options)=>{
      if(fd.path!==isolated||!detached)return read(fd,buffer,options)
      reads++
      if(mode==='interrupted'&&position>8388608)throw Error('lost stream')
      const block=updated.slice(position,position+Math.min(buffer.byteLength,65535))
      position+=block.length
      return Buffer.from(block).copy(Buffer.from(buffer))
    }
    fs.writeSync=(fd,buf)=>{
      const part=Buffer.from(buf).subarray(0,mode==='short writes'?4093:buf.byteLength)
      docs.set(fd.path,docs.get(fd.path)+part.toString())
      return part.length
    }
    const initial=stat(isolated)
    if(mode==='known length'){
      const handle=fs.openSync(isolated,0)
      fs.unlinkSync(isolated)
      const buf=new ArrayBuffer(65536),stream=require('node:crypto').createHash('sha256')
      await st.streamPurgeEdit(handle,local,new Uint8Array(0),buf,fs.readSync(handle.fd,buf),
        {updateSync:block=>stream.update(block),digestHexSync:()=>stream.digest('hex')},updated.length)
      fs.closeSync(handle)
    }else{
      assert.equal(await st.retirePathPurgeReader(local,isolated,initial,hash(bytes),()=>true),false)
    }
    assert.ok(detached&&reads>1&&!st.pendingPurgeEdit)
    if(mode==='interrupted')assert.ok(!docs.has(local))
    else{
      assert.equal(position,updated.length)
      assert.ok(docs.get(local)===(mode==='occupied'?'other PDF':updated))
      assert.equal([...docs.values()].filter(x=>x===updated).length,1)
    }
  })
}

for(const size of [120000,300000,1400000,2097152])for(const recorded of [false,true]){
  test('permanent purge locks before bounded selection '+size+' recorded '+recorded,async t=>{
    const {st,fs,docs,trash,b,row,bytes,ctx}=await retainedCleanupFixture(t,size)
    const edited=bytes.slice(0,-1)+'Y'
    if(!recorded)row.promotionDigest=''
    docs.set(trash,bytes)
    b.queryAttachmentsByItemId=()=>[row]
    const open=fs.openSync,read=fs.readSync
    let attempted=false,saved=false
    fs.openSync=(...args)=>Object.assign(open(...args),{tryLock(){this.fd.locked=true}})
    fs.readSync=(fd,buf,opts)=>{
      if(fd.path!==trash)return read(fd,buf,opts)
      const start=opts?.offset??fd.offset
      const count=Buffer.from(docs.get(trash)).copy(Buffer.from(buf),0,start,start+65535)
      if(opts?.offset===undefined)fd.offset+=count
      if(!attempted){
        attempted=true
        if(!fd.locked){docs.set(trash,edited);saved=true}
      }
      return count
    }
    assert.ok(await st.ensureRecoverableItemFiles(1,ctx,true,new Map()))
    assert.ok(attempted&&!saved&&docs.get(trash)===bytes)
  })
}

for(const mode of ['no lock','unsupported','transient','busy','busy edit','busy unverified']){
  test('permanent purge checks the first small PDF lock '+mode,async t=>{
    const {st,fs,docs,trash,b,row,bytes,ctx}=await retainedCleanupFixture(t,120000)
    docs.set(trash,bytes)
    b.queryAttachmentsByItemId=()=>[row]
    const open=fs.openSync
    let attempts=0
    const edited=bytes.slice(0,-1)+'Z'
    if(mode==='busy unverified')row.promotionDigest=''
    if(mode!=='no lock')fs.openSync=(...args)=>Object.assign(open(...args),{tryLock(){
      attempts++
      if(attempts===1&&mode.startsWith('busy '))docs.set(trash,edited)
      if(mode==='unsupported')throw Object.assign(Error('unsupported'),{code:13900031})
      if(mode==='busy'||attempts===1)throw Object.assign(Error('busy'),{code:13900014})
    }})
    assert.equal(await st.ensureRecoverableItemFiles(1,ctx,true,new Map()),!mode.startsWith('busy'))
    assert.ok(docs.get(trash)===(mode.startsWith('busy ')?edited:bytes))
    assert.equal(attempts,mode==='no lock'?0:mode==='unsupported'||mode==='busy unverified'?1:2)
  })
}

for(const size of [120000,300000])for(const statAvailable of [true,false]){
  test('permanent purge probes rename with the correct reader '+size+' fd stat '+statAvailable,async t=>{
    const {st,fs,docs,trash,b,row,bytes,ctx}=await retainedCleanupFixture(t,size)
    docs.set(trash,bytes)
    b.queryAttachmentsByItemId=()=>[row]
    const open=fs.openSync,close=fs.closeSync,stat=fs.statSync,move=fs.moveFileSync
    const active=new Set()
    let blocked=0
    fs.mkdirSync=noop
    fs.openSync=(p,mode)=>{
      const file=p.includes('.citeora-probe-')&&!mode?{fd:{path:p}}:open(p,mode)
      if(file.fd.path)active.add(file.fd)
      return Object.assign(file,{tryLock:noop})
    }
    fs.closeSync=file=>{active.delete(file.fd??file);close(file)}
    fs.statSync=p=>{
      if(!p?.path)return stat(p)
      if(!statAvailable)throw Error('no fd stat')
      return stat(p.path)
    }
    fs.moveFileSync=(p,q,...args)=>{
      if([...active].some(fd=>fd.path===p)){
        blocked++
        throw Object.assign(Error('busy'),{code:13900014})
      }
      move(p,q,...args)
    }
    assert.equal(await st.ensureRecoverableItemFiles(1,ctx,true,new Map()),!statAvailable)
    assert.equal(blocked>0,statAvailable)
    assert.equal(active.size,0)
    assert.ok(docs.get(trash)===bytes)
    assert.ok(![...docs.keys()].some(p=>p.includes('.citeora-probe-')||p.includes('.citeora-recovery-')))
  })
}

for(const size of [2400000,4194304])for(const mode of ['stable','busy','busy save']){
  test('permanent purge requires a locked selection without an old digest '+size+' '+mode,async t=>{
    const {st,fs,docs,trash,b,row,bytes,ctx}=await retainedCleanupFixture(t,size)
    row.promotionDigest=''
    await b.safeExecuteSql('UPDATE attachments SET promotionDigest=? WHERE id=?',['',row.id])
    docs.set(trash,bytes)
    const edit=bytes.slice(0,size-1)+'X'
    b.queryAttachmentsByItemId=()=>[row]
    const stat=fs.statSync,open=fs.openSync,read=fs.readSync
    let attempts=0,firstReadLocked=false,readAny=false
    fs.statSync=p=>stat(p?.path??p)
    fs.openSync=(...args)=>Object.assign(open(...args),{tryLock(){
      if(++attempts===1&&mode!=='stable'){
        if(mode==='busy save')docs.set(trash,edit)
        throw Error('busy')
      }
      this.fd.locked=true
    }})
    fs.readSync=(fd,...args)=>{
      const n=read(fd,...args)
      if(!readAny&&fd.path===trash){
        readAny=true
        firstReadLocked=!!fd.locked
        if(!firstReadLocked)docs.set(trash,edit)
      }
      return n
    }
    fs.read=async(...args)=>fs.readSync(...args)
    assert.equal(await st.ensureRecoverableItemFiles(1,ctx,true,new Map()),mode==='stable')
    assert.equal(firstReadLocked,mode==='stable')
    assert.equal(readAny,mode==='stable')
    assert.ok(docs.get(trash)===(mode==='busy save'?edit:bytes))
    if(mode!=='stable')assert.equal(attempts,1)
  })
}

for(const size of [120000,262144,300000])for(const mode of ['first empty','middle empty','incomplete']){
  test('permanent purge confirms a sequential EOF '+size+' '+mode,async t=>{
    const {st,fs,docs,local,bytes,hash}=await retainedCleanupFixture(t,size)
    const isolated=local+'.citeora-recovery-1777777777777-1'
    const saved=bytes+'x'.repeat(55149)
    docs.set(isolated,bytes)
    const stat=fs.statSync,initial=stat(isolated)
    const reader=fs.openSync(isolated,0)
    const content=Buffer.from(saved)
    let interrupted=false
    fs.statSync=p=>p===reader.fd?{...initial,size:saved.length}:stat(p)
    fs.readSync=(fd,buf)=>{
      if((!interrupted||mode==='incomplete')&&(mode==='first empty'||fd.offset>0)){
        interrupted=true
        return 0
      }
      const count=content.copy(Buffer.from(buf),0,fd.offset,fd.offset+65535)
      fd.offset+=count
      return count
    }
    try{
      assert.equal(await st.retireSequentialPurgeReader(local,isolated,isolated,reader,size,
        hash(bytes),()=>true,new Uint8Array(Buffer.from(bytes))),false)
      assert.ok(interrupted)
      const expected=mode==='incomplete'?bytes:saved
      assert.equal(st.pendingPurgeEdit?.digest,hash(expected))
      assert.ok(Buffer.from(st.pendingPurgeEdit.bytes).equals(Buffer.from(expected)))
    }finally{
      fs.closeSync(reader)
      st.pendingPurgeEdit=undefined
    }
  })
}

for(const size of [120000,300000])for(const mode of ['busy','ignored']){
  test('permanent purge leaves trash intact when open files cannot be removed '+size+' '+mode,async t=>{
    const {st,fs,docs,trash,b,row,bytes,ctx}=await retainedCleanupFixture(t,size)
    docs.set(trash,bytes)
    await b.safeExecuteSql('UPDATE local_articles SET deletedAt=1 WHERE id=1')
    b.queryAttachmentsByItemId=()=>[row]
    const open=fs.openSync,close=fs.closeSync,unlink=fs.unlinkSync,active=new Set()
    let refused=0
    fs.openSync=(p,...args)=>{
      if(active.has(p))throw Object.assign(Error('busy'),{code:13900014})
      const reader=Object.assign(open(p,...args),{tryLock:noop})
      active.add(p)
      return reader
    }
    fs.closeSync=file=>{active.delete(file.fd?.path??file.path??file.fd??file);close(file)}
    fs.unlinkSync=p=>{
      if(active.has(p)){
        refused++
        if(mode==='busy')throw Object.assign(Error('busy'),{code:13900014})
        return
      }
      unlink(p)
    }
    const svc=load(source('services/TrashService'),{DBHelper:b,StorageService:st,hilog,
      PdfTextCache:{remove:noop}},'TrashService')
    assert.equal(await svc.permanentlyDelete(1,ctx,false),false)
    assert.ok(refused>0)
    assert.equal(active.size,0)
    assert.equal((await b.queryLiteratureItemById(1)).deletedAt,1)
    assert.equal(await b.hasPrivatePurge(row.id),false)
    assert.ok(docs.get(trash)===bytes)
    assert.ok(![...docs.keys()].some(p=>p.includes('.citeora-probe-')||p.includes('.citeora-recovery-')))
  })
}

for(const at of [0,1252123,2399999]){
  test('permanent purge without stored digest refuses edits inside the first busy lock '+at,async t=>{
    const {st,fs,docs,local,bytes}=await retainedCleanupFixture(t,2400000)
    docs.set(local,bytes)
    const edited=bytes.slice(0,at)+'Z'+bytes.slice(at+1)
    const open=fs.openSync
    let busy=true
    fs.openSync=(...args)=>Object.assign(open(...args),{tryLock(){
      if(!busy)return
      busy=false
      docs.set(local,edited)
      throw Error('busy')
    }})
    assert.equal(await st.selectPurgeDigest(local,fs.statSync(local),''),'')
    assert.ok(docs.get(local)===edited)
  })
}

for(const large of [false,true])for(const mode of ['no space','short write','move busy','move copied','move incomplete',
  ...(large?['damaged journal','failed receipt','second interruption']:[])]){

  test('permanent purge retries a '+(large?'large':'bounded')+' sequential edit after '+mode,async t=>{
    const {st,restart,b,fs,docs,local,bytes,hash}=await retainedCleanupFixture(t,120000)
    const isolated=local+'.citeora-recovery-1777777777777-1'
    const updated=bytes+'S'.repeat(large?8500000:230000)
    const open=fs.openSync,read=fs.readSync,unlink=fs.unlinkSync,move=fs.moveFileSync,query=b.store.querySql
    const stat=fs.statSync
    b.store.querySql=(...a)=>{
      const rows=query(...a)
      rows.getBlob=i=>rows.getString(i)
      return rows
    }
    let detached=false,position=0,blocked=true
    docs.set(isolated,bytes)
    fs.openSync=(p,flags)=>{
      if(flags&&blocked&&['no space','damaged journal','second interruption'].includes(mode))throw Error('target volume full')
      if(flags&&!docs.has(p))docs.set(p,'')
      return open(p,flags)
    }
    fs.unlinkSync=p=>{unlink(p);if(p===isolated)detached=true}
    fs.readSync=(fd,buf,opts)=>{
      if(fd.path!==isolated||!detached)return read(fd,buf,opts)
      const str=updated.slice(position,position+Math.min(buf.byteLength,65535))
      position+=str.length
      return Buffer.from(str).copy(Buffer.from(buf))
    }
    fs.writeSync=(fd,buf)=>{
      if(mode==='short write'&&blocked&&docs.get(fd.path).length>(large?8400000:100000))throw Error('volume full')
      docs.set(fd.path,docs.get(fd.path)+Buffer.from(buf).toString())
      return buf.byteLength
    }
    fs.moveFileSync=(p,q,...args)=>{
      if(q===local&&blocked&&mode.startsWith('move')){
        if(mode==='move copied')docs.set(local,docs.get(p))
        if(mode==='move incomplete')docs.set(local,docs.get(p).slice(0,1200))
        throw Error('move failed')
      }
      return move(p,q,...args)
    }
    const sql=b.store.executeSql
    let failed=false
    b.store.executeSql=(query,args)=>{
      if(mode==='failed receipt'&&args?.[0]==='pdfEdit:'+isolated){
        failed=true
        throw Error('private store busy')
      }
      return sql(query,args)
    }
    assert.equal(await st.retirePathPurgeReader(local,isolated,stat(isolated),hash(bytes),()=>true),false)
    if(st.pendingPurgeEdit){
      await st.flushPurgeEdit()
      clearTimeout(st.pendingPurgeEdit?.retry)
    }
    assert.ok(detached&&position===updated.length)
    assert.equal(failed,mode==='failed receipt')
    if(mode==='second interruption'){
      assert.equal(await restart().resumePurgeEdit(local,isolated,()=>true),false)
      assert.ok(await b.archiveHint('pdfEdit:'+isolated))
    }
    blocked=false
    if(mode==='damaged journal'){
      await b.safeExecuteSql('UPDATE citeora_app_metadata SET metadataValue=? WHERE metadataKey=?',
        [new Uint8Array(262144),'pdfEditPart:'+isolated+':0'])
      const files=docs.size
      for(let i=0;i<2;i++)assert.equal(await restart().resumePurgeEdit(local,isolated,()=>true),false)
      assert.ok(!docs.has(local)&&docs.size===files&&await b.archiveHint('pdfEdit:'+isolated))
      return
    }
    const next=restart()
    const done=await next.resumePurgeEdit(local,isolated,()=>true)
    if(next.pendingPurgeEdit)clearTimeout(next.pendingPurgeEdit.retry)
    assert.ok(done&&docs.get(local)===updated)
    assert.equal(await b.archiveHint('pdfEditPart:'+isolated+':0'),'')
    assert.equal([...docs.values()].filter(x=>x===updated).length,1)
    assert.equal(await b.archiveHint('pdfEdit:'+isolated),'')
  })
}

test('permanent purge keeps one fragment across repeated short moves and restarts',async t=>{
  const {st,fs,docs,local,edit,hash,b,restart}=await retainedCleanupFixture(t,300000)
  const isolation=local+'.citeora-recovery-1777777777777-1'
  const move=fs.moveFileSync,open=fs.openSync,stat=fs.statSync,query=b.store.querySql
  b.store.querySql=(...args)=>{
    const rows=query(...args)
    rows.getBlob=i=>rows.getString(i)
    return rows
  }
  fs.openSync=(p,mode)=>{
    if(mode&&!docs.has(p))docs.set(p,'')
    return open(p,mode)
  }
  fs.statSync=p=>stat(p?.path??p)
  fs.writeSync=(fd,buf)=>{
    docs.set(fd.path,docs.get(fd.path)+Buffer.from(buf).toString())
    return buf.byteLength
  }
  let attempts=0
  fs.moveFileSync=(p,q,...args)=>{
    if(q===local&&attempts++<4){
      docs.set(q,docs.get(p).slice(0,1200))
      throw Error('interrupted')
    }
    return move(p,q,...args)
  }
  st.pendingPurgeEdit={path:local,bytes:new Uint8Array(Buffer.from(edit)),digest:hash(edit),isolation,retry:1}
  assert.equal(await st.flushPurgeEdit(),false)
  for(let i=0;i<4;i++){
    const next=restart()
    const done=await next.resumePurgeEdit(local,isolation,()=>true)
    clearTimeout(next.pendingPurgeEdit?.retry)
    assert.equal(done,i===3)
    assert.equal([...docs.values()].filter(x=>x===edit.slice(0,1200)).length,1)
  }
  assert.ok(docs.get(local)===edit)
  assert.equal([...docs.values()].filter(x=>x===edit).length,1)
  assert.equal(await b.archiveHint('pdfEdit:'+isolation),'')
})

for(const overflow of [false,true])for(const fault of ['two empty reads','error then empty']){
  test('permanent purge rechecks mixed interruptions before EOF '+overflow+' '+fault,async t=>{
    const {st,fs,docs,local,bytes,hash}=await retainedCleanupFixture(t,120000)
    const isolated=local+'.citeora-recovery-1777777777777-1'
    const content=Buffer.from(bytes+'A'.repeat(overflow?8500000:80000))
    docs.set(isolated,bytes)
    const reader=fs.openSync(isolated,0)
    const stat=fs.statSync,initial=stat(isolated),read=fs.readSync,open=fs.openSync
    let faults=0
    fs.statSync=p=>p===reader.fd?{...initial,size:content.length}:stat(p?.path??p)
    fs.openSync=(p,flags)=>{
      if(flags&&!docs.has(p))docs.set(p,'')
      return open(p,flags)
    }
    fs.readSync=(fd,buf,opts)=>{
      if(fd!==reader.fd)return read(fd,buf,opts)
      if(fd.offset>(overflow?8388608:0)&&faults<2){
        if(++faults===1&&fault==='error then empty')throw Error('transient')
        return 0
      }
      const n=content.copy(Buffer.from(buf),0,fd.offset,fd.offset+65535)
      fd.offset+=n
      return n
    }
    fs.writeSync=(fd,buf)=>{
      docs.set(fd.path,docs.get(fd.path)+Buffer.from(buf).toString())
      return buf.byteLength
    }
    try{
      assert.equal(await st.retireSequentialPurgeReader(local,isolated,isolated,reader,bytes.length,
        hash(bytes),()=>true,new Uint8Array(Buffer.from(bytes))),false)
      assert.equal(faults,2)
      assert.equal(reader.fd.offset,content.length)
      if(overflow)assert.ok(docs.get(local)===content.toString())
      else assert.ok(Buffer.from(st.pendingPurgeEdit.bytes).equals(content))
    }finally{
      fs.closeSync(reader)
      st.pendingPurgeEdit=undefined
    }
  })
}

for(const loseSource of [false,true]){
  test('permanent purge keeps a complete PDF after '+(loseSource?'losing the source during':'varying')+' short moves',async t=>{
    const {st,fs,docs,local,edit,hash,b,restart}=await retainedCleanupFixture(t,300000)
    const isolation=local+'.citeora-recovery-1777777777777-1'
    const move=fs.moveFileSync,open=fs.openSync,stat=fs.statSync,query=b.store.querySql
    b.store.querySql=(...args)=>{
      const rows=query(...args)
      rows.getBlob=i=>rows.getString(i)
      return rows
    }
    fs.openSync=(p,mode)=>{
      if(mode&&!docs.has(p))docs.set(p,'')
      return open(p,mode)
    }
    fs.statSync=p=>stat(p?.path??p)
    fs.writeSync=(fd,buf)=>{
      docs.set(fd.path,docs.get(fd.path)+Buffer.from(buf).toString())
      return buf.byteLength
    }
    let attempts=0
    fs.moveFileSync=(p,q,...args)=>{
      if(q===local&&attempts++<4){
        docs.set(q,docs.get(p).slice(0,1200*attempts))
        if(loseSource)docs.delete(p)
        throw Error('interrupted')
      }
      return move(p,q,...args)
    }
    st.pendingPurgeEdit={path:local,bytes:new Uint8Array(Buffer.from(edit)),digest:hash(edit),isolation,retry:1}
    assert.equal(await st.flushPurgeEdit(),false)
    for(let i=0;i<4;i++){
      const next=restart()
      const done=await next.resumePurgeEdit(local,isolation,()=>true)
      clearTimeout(next.pendingPurgeEdit?.retry)
      assert.equal(done,i===3)
      if(!done)assert.ok(await b.archiveHint('pdfEdit:'+isolation))
      if(!done&&!loseSource)assert.ok(!docs.has(local))
      assert.equal([...docs.keys()].filter(p=>p.endsWith('.partial')).length,1)
    }
    assert.ok(docs.get(local)===edit)
    assert.equal([...docs.values()].filter(x=>x===edit).length,1)
    assert.equal(await b.archiveHint('pdfEdit:'+isolation),'')
  })
}

for(const mode of ['receipt blocked','lost stat','root changed','move interrupted','replaced prefix','source lost',
  'stat interrupted','lstat interrupted','other file']){
  test('permanent purge stream replay guards interrupted output: '+mode,async t=>{
    const {st,fs,docs,local,edit,hash,b,restart}=await retainedCleanupFixture(t,300000)
    const isolation=local+'.citeora-recovery-1777777777777-1'
    const key='pdfEdit:'+isolation
    const editBytes=new Uint8Array(Buffer.from(edit))
    const receipt=JSON.stringify({stream:true,path:local,size:editBytes.length,digest:hash(edit)})
    const open=fs.openSync,stat=fs.statSync,query=b.store.querySql,move=fs.moveFileSync
    b.store.querySql=(...args)=>{
      const rows=query(...args)
      rows.getBlob=i=>rows.getString(i)
      return rows
    }
    await b.savePurgeStream(isolation,async append=>{await append(editBytes);return receipt})
    let blocked=true,active=true
    const update=b.savePurgeRecovery
    b.savePurgeRecovery=async(...args)=>{
      if(blocked&&mode==='receipt blocked')throw Error('database busy')
      return update(...args)
    }
    fs.openSync=(p,flags)=>{
      if(flags&&!docs.has(p))docs.set(p,'')
      return open(p,flags)
    }
    fs.statSync=p=>{
      if(blocked&&mode==='lost stat'&&docs.has(p)&&p.includes('.citeora-recovery-')&&!docs.get(p))throw Error('busy')
      return stat(p?.path??p)
    }
    fs.writeSync=(fd,buf)=>{
      docs.set(fd.path,docs.get(fd.path)+Buffer.from(buf).toString())
      return buf.byteLength
    }
    let failures=0
    const interrupt=mode==='stat interrupted'||mode==='lstat interrupted'
    fs.moveFileSync=(p,q,...args)=>{
      if(blocked&&(mode==='source lost'||interrupt)&&q===local){
        if(interrupt&&failures===0){
          const method=mode.startsWith('stat')?'statSync':'lstatSync'
          const previous=fs[method]
          fs[method]=p=>{
            if(p===local&&failures===0){failures++;throw Error('metadata busy')}
            return previous(p)
          }
        }
        docs.set(q,docs.get(p).slice(0,535))
        docs.delete(p)
        throw Error('short move removed source')
      }
      if(blocked&&(mode==='move interrupted'||mode==='replaced prefix')){
        if(q===local)docs.set(q,docs.get(p).slice(0,535))
        throw Error('locked')
      }
      if(mode==='other file'&&q===local){
        docs.set(local,'another PDF')
        throw Object.assign(Error('occupied'),{code:13900015})
      }
      return move(p,q,...args)
    }
    const copies=()=>[...docs.keys()].filter(x=>x.startsWith(local+'.citeora-recovery-'))
    for(let pass=0;pass<3;pass++){
      const service=restart()
      const verify=service.finalCleanupHash
      if(mode==='root changed')service.finalCleanupHash=async p=>{
        const h=await verify(p)
        active=false
        return h
      }
      active=true
      const done=await service.resumePurgeEdit(local,isolation,()=>active)
      if(mode==='other file')break
      assert.equal(done,false)
      if(mode==='root changed')assert.ok(!docs.has(local))
      assert.ok(await b.archiveHint(key))
      assert.ok(copies().length<=1)
    }
    if(mode==='replaced prefix')docs.set(local,'X'.repeat(535))
    blocked=false
    assert.ok(await restart().resumePurgeEdit(local,isolation,()=>true))
    assert.ok(docs.get(local)===(mode==='other file'?'another PDF':mode==='replaced prefix'?'X'.repeat(535):edit))
    assert.equal([...docs.values()].filter(x=>x===edit).length,1)
    if(interrupt)assert.equal(failures,1)
    assert.equal(await b.archiveHint(key),'')
    assert.equal(copies().filter(x=>!docs.get(x)).length,0)
  })
}

test('purge recovery commits binary bytes and their receipt atomically',async t=>{
  const {DBHelper:b}=fixture(t)
  const write=b.store.executeSql,query=b.store.querySql
  const token='private-isolation'
  const data=new Uint8Array(2*1024*1024+17)
  for(let i=0;i<data.length;i++)data[i]=i%256
  b.store.querySql=(...args)=>{
    const rows=query(...args)
    rows.getBlob=i=>rows.getString(i)
    return rows
  }
  b.store.executeSql=(sql,args)=>{
    if(args?.[0]==='pdfEdit:'+token)throw Error('private store full')
    return write(sql,args)
  }
  await assert.rejects(b.savePurgeRecovery(token,'receipt',data),/private store full/)
  assert.equal(await b.archiveHint('pdfEditBytes:'+token),'')
  assert.equal(await b.archiveHint('pdfEdit:'+token),'')
  b.store.executeSql=write
  await b.savePurgeRecovery(token,'receipt',data)
  await b.finishPurgeRecovery(token,'stale receipt')
  assert.ok(Buffer.from(await b.readPurgeRecovery(token,data.length)).equals(Buffer.from(data)))
  await b.finishPurgeRecovery(token,'receipt')
  assert.equal(await b.archiveHint('pdfEditBytes:'+token),'')
  assert.equal(await b.archiveHint('pdfEdit:'+token),'')
})


for(const external of [false,true]){
  test('committed purge replays the saved editor bytes after restart '+(external?'external':'sandbox'),async t=>{
    const {st,restart,fs,docs,b,ctx,row,bytes,edit,trash,local}=await retainedCleanupFixture(t,350000)
    const target=external?trash:local
    docs.set(target,bytes)
    await b.safeExecuteSql('UPDATE local_articles SET deletedAt=1 WHERE id=1')
    let gone=false,blocked=true,edited=false
    const remove=b.permanentlyDeleteLiteratureItem
    b.permanentlyDeleteLiteratureItem=async(...args)=>{gone=await remove(...args);return gone}
    b.queryAttachmentsByItemId=()=>gone?[]:[row]
    b.queryAllAttachmentsAfterId=()=>[]
    b.queryAllLiteratureItemIds=()=>gone?[]:[1]
    b.store.query=(pred,cols)=>b.store.querySql('SELECT '+cols.join(',')+' FROM attachments WHERE id=?',[pred.filters.id])
    const sql=b.store.querySql
    b.store.querySql=(...args)=>{
      const result=sql(...args)
      result.getBlob=i=>result.getString(i)
      return result
    }
    st.isExternalStorage=()=>external
    trackPurgeInodes(fs)
    const open=fs.openSync,stat=fs.statSync,read=fs.readSync,write=fs.writeSync,unlink=fs.unlinkSync
    fs.mkdirSync=noop
    fs.copyFile=async()=>{throw Error('not enough room for reserve')}
    fs.openSync=(p,flags)=>{
      if(flags&&p.includes('.citeora-recovery-')){
        if(blocked)throw Error('no space on target volume')
        if(!docs.has(p))docs.set(p,'')
      }
      const f=Object.assign(open(p,flags),{tryLock:noop})
      if(p===target)f.fd.initial=stat(p)
      return f
    }
    fs.statSync=p=>p?.initial??stat(p?.path??p)
    fs.readSync=(fd,data,opts)=>fd.initial&&!docs.has(target)?
      Buffer.from(edited?edit:bytes).copy(Buffer.from(data),0,opts?.offset??0):read(fd,data,opts)
    fs.unlinkSync=p=>{
      if(p.endsWith('/detached.pdf'))edited=true
      unlink(p)
    }
    fs.writeSync=(fd,data)=>{
      if(!fd.path)return write(fd,data)
      docs.set(fd.path,docs.get(fd.path)+Buffer.from(data).toString())
      return data.byteLength
    }
    const svc=load(source('services/TrashService'),{DBHelper:b,StorageService:st,hilog,
      PdfTextCache:{remove:noop}},'TrashService')
    const report={pendingFiles:0}
    const ok=await svc.permanentlyDelete(1,ctx,false,undefined,report)
    if(st.pendingPurgeEdit)clearTimeout(st.pendingPurgeEdit.retry)
    assert.ok(ok&&gone&&edited)
    assert.equal(report.pendingFiles,1)
    assert.ok(st.pendingPurgeEdit?.receipt)
    const key=st.pendingPurgeEdit.isolation
    blocked=false
    for(let i=0;i<2;i++){
      const next=restart()
      next.isExternalStorage=()=>external
      await next.cleanupOrphanedPrivateStorage(ctx)
      if(next.pendingPurgeEdit)clearTimeout(next.pendingPurgeEdit.retry)
      assert.ok(docs.get(target)===edit)
      assert.equal(await b.archiveHint('pdfEdit:'+key),'')
      assert.equal([...docs.values()].filter(data=>data===edit).length,1)
    }
  })
}

for(const mode of ['restart','metadata','collision','second interruption','lost acknowledgement','damaged','second edit']){
  test('purge edit survives storage failure and restart: '+mode,async t=>{
    const {st,restart,b,fs,docs,local,bytes,edit,hash}=await retainedCleanupFixture(t,300000)
    const isolated=local+'.citeora-recovery-1777777777777-1'
    const receipt='pdfEdit:'+isolated
    const dataKey='pdfEditBytes:'+isolated
    const originalQuery=b.store.querySql
    b.store.querySql=(sql,args)=>{
      const rows=originalQuery(sql,args)
      rows.getBlob=index=>rows.getString(index)
      return rows
    }
    let blocked=true,failRead=false
    const open=fs.openSync,stat=fs.statSync,write=fs.writeSync
    fs.openSync=(p,mode)=>{
      if(!p.includes('.citeora-recovery-'))return open(p,mode)
      if(blocked)throw Error('external volume offline')
      if(mode&&!docs.has(p))docs.set(p,'')
      if(!mode&&failRead)throw Error('readback unavailable')
      return open(p,mode)
    }
    fs.statSync=p=>stat(p?.path??p)
    fs.writeSync=(fd,buf)=>{
      if(!fd.path)return write(fd,buf)
      docs.set(fd.path,docs.get(fd.path)+Buffer.from(buf).toString())
      return buf.byteLength
    }
    const pending={path:local,isolation:isolated,bytes:new Uint8Array(Buffer.from(edit)),digest:hash(edit)}
    st.pendingPurgeEdit={...pending,retry:1}
    assert.equal(await st.flushPurgeEdit(),false)
    assert.equal(JSON.parse(await b.archiveHint(receipt)).digest,hash(edit))
    assert.ok(!docs.has(local))
    blocked=false
    if(mode==='collision')docs.set(local,'another document')
    if(mode==='lost acknowledgement')docs.set(local,edit)
    if(mode==='damaged')await b.safeExecuteSql('UPDATE citeora_app_metadata SET metadataValue=? WHERE metadataKey=?',
      [new Uint8Array(Buffer.from(bytes)),dataKey])
    const next=restart()
    if(mode==='metadata')assert.equal(await next.resumePurgeEdit(local,isolated,()=>false),false)
    if(mode==='second edit'){
      await assert.rejects(b.savePurgeRecovery(isolated,'other',new Uint8Array(Buffer.from(bytes))))
    }
    if(mode==='second interruption'){
      failRead=true
      assert.equal(await next.resumePurgeEdit(local,isolated,()=>true),false)
      assert.equal([...docs.keys()].filter(p=>p.startsWith(local+'.citeora-recovery-')).length,1)
      clearTimeout(next.pendingPurgeEdit.retry)
      failRead=false
    }
    const recovered=restart()
    const ok=await recovered.resumePurgeEdit(local,isolated,()=>true)
    if(mode==='damaged'){
      assert.equal(ok,false)
      assert.ok(await b.archiveHint(receipt))
      assert.ok(!docs.has(local))
      return
    }
    assert.equal(ok,true)
    assert.equal(await b.archiveHint(receipt),'')
    assert.equal(await b.archiveHint(dataKey),'')
    if(mode==='collision'){
      assert.equal(docs.get(local),'another document')
      assert.equal([...docs.values()].filter(content=>content===edit).length,1)
    }else{
      assert.ok(docs.get(local)===edit)
      assert.equal([...docs.keys()].filter(p=>p.startsWith(local+'.citeora-recovery-')).length,0)
    }
  })
}

for(const size of [2400000,4800000])for(const mode of ['initial read','busy without proof','busy edit']){
  test('permanent purge locks before reading any large block '+size+': '+mode,async t=>{
    const {st,fs,docs,local,bytes,hash}=await retainedCleanupFixture(t,size)
    const at=size===2400000?12000:2300011
    const edited=bytes.slice(0,at)+'Y'+bytes.slice(at+1)
    docs.set(local,bytes)
    const read=fs.readSync,open=fs.openSync,close=fs.closeSync
    let locked=false,attempts=0,reads=0
    fs.openSync=(p,...args)=>Object.assign(open(p,...args),{tryLock(){
      if(++attempts===1&&mode!=='initial read'){
        if(mode==='busy edit')docs.set(local,edited)
        throw Error('busy')
      }
      locked=true
    }})
    fs.closeSync=f=>{locked=false;close(f)}
    fs.readSync=(...args)=>{
      const n=read(...args)
      if(!reads++&&!locked&&mode==='initial read')docs.set(local,edited)
      return n
    }
    const prior=mode==='busy without proof'?'':hash(bytes)
    const selected=await st.selectPurgeDigest(local,fs.statSync(local),prior)
    const covered=mode==='busy without proof'&&size<=4*1024*1024
    assert.equal(selected,mode==='initial read'||covered?hash(bytes):'')
    assert.ok(docs.get(local)===(mode==='busy edit'?edited:bytes))
    assert.equal(attempts,mode==='busy edit'||covered?2:1)
    assert.equal(reads>0,mode!=='busy without proof'||covered)
    assert.equal(locked,false)
  })
}

for(const size of [120000,262144,300000])for(const mode of ['append','shrink','first block','later block']){
  test('permanent purge reads through EOF after sequential handoff '+size+': '+mode,async t=>{
    const {st,fs,docs,local,bytes,hash}=await retainedCleanupFixture(t,size)
    const isolated=local+'.citeora-recovery-1777777777777-1'
    const saved=mode==='shrink'?bytes.slice(12000):bytes+'x'.repeat(55149)
    docs.set(local,bytes)
    const open=fs.openSync,close=fs.closeSync,stat=fs.statSync,unlink=fs.unlinkSync
    const initial=stat(local)
    let unlinked=false,failed=false,eof=false,opened=0
    fs.openSync=(...args)=>{
      if(opened)throw Object.assign(Error('busy'),{code:13900014})
      opened++
      return Object.assign(open(...args),{tryLock:noop})
    }
    fs.closeSync=f=>{opened--;close(f)}
    fs.statSync=p=>{
      if(!p?.path)return stat(p)
      if(unlinked&&!mode.endsWith('block'))throw Error('descriptor metadata lost')
      return {...initial,size:unlinked?saved.length:bytes.length}
    }
    fs.unlinkSync=p=>{unlink(p);unlinked=true}
    fs.readSync=(fd,buf,options)=>{
      if(options?.offset!==undefined)throw Error('ESPIPE')
      if(unlinked&&!failed&&(mode==='first block'||(mode==='later block'&&fd.offset))){
        failed=true
        throw Error('interrupted')
      }
      const data=unlinked?saved:bytes
      const n=Buffer.from(data).copy(Buffer.from(buf),0,fd.offset,fd.offset+65535)
      fd.offset+=n
      if(unlinked&&!n)eof=true
      return n
    }
    let reader=fs.openSync(local,0)
    try{
      const result=await st.retireBoundedReader(local,isolated,reader,initial,hash(bytes),()=>true,
        false,true,true,next=>{reader=next})
      assert.equal(result,false)
      assert.ok(unlinked&&eof&&!docs.has(isolated))
      assert.equal(failed,mode.endsWith('block'))
      assert.equal(st.pendingPurgeEdit?.digest,hash(saved))
      assert.ok(Buffer.from(st.pendingPurgeEdit.bytes).equals(Buffer.from(saved)))
      assert.equal(st.pendingPurgeEdit.isolation,isolated)
    }finally{
      if(reader)fs.closeSync(reader)
      st.pendingPurgeEdit=undefined
    }
    assert.equal(opened,0)
  })
}

for(const mode of ['stable','no proof','verified retry','changed retry']){
  test('permanent purge holds a lock through the first full read: '+mode,async t=>{
    const {st,fs,docs,local,bytes,hash}=await retainedCleanupFixture(t,4800000)
    const edit=bytes.slice(0,2300011)+'Y'+bytes.slice(2300012)
    docs.set(local,bytes)
    const open=fs.openSync,close=fs.closeSync,read=fs.read
    let locked=false,attempts=0,blocks=0,saved=false
    fs.openSync=(...args)=>Object.assign(open(...args),{tryLock(){
      if(++attempts===1&&mode!=='stable'){
        if(mode==='changed retry'){docs.set(local,edit);saved=true}
        throw Error('busy')
      }
      locked=true
    }})
    fs.closeSync=f=>{locked=false;close(f)}
    fs.read=async(...args)=>{
      const n=await read(...args)
      if(!blocks++&&!locked){docs.set(local,edit);saved=true}
      return n
    }
    const prior=mode.endsWith('retry')?hash(bytes):''
    const selected=await st.selectPurgeDigest(local,fs.statSync(local),prior)
    assert.equal(selected,['stable','verified retry'].includes(mode)?hash(bytes):'')
    assert.equal(saved,mode==='changed retry')
    assert.equal(attempts,mode.endsWith('retry')?2:1)
    assert.equal(blocks>0,mode!=='no proof')
    assert.equal(locked,false)
  })
}

for(const size of [120000,262144,300000])for(const mode of ['stable','edited handoff','append','resume','interrupted lookup']){
  test('permanent purge keeps sequential reads without fd stat '+size+': '+mode,async t=>{
    const {st,fs,docs,trash:target,b,row,bytes,edit,ctx}=await retainedCleanupFixture(t,size)
    const expected=mode==='append'?bytes+'x'.repeat(55149):edit
    docs.set(target,bytes)
    await b.safeExecuteSql('UPDATE local_articles SET deletedAt=1 WHERE id=1')
    let gone=false,isolated='',unlinked=false,failed=false,held=bytes
    const remove=b.permanentlyDeleteLiteratureItem
    b.permanentlyDeleteLiteratureItem=async(...args)=>{gone=await remove(...args);return gone}
    b.queryAttachmentsByItemId=()=>gone?[]:[row]
    b.queryAllLiteratureItemIds=()=>gone?[]:[1]
    b.queryAllAttachmentsAfterId=()=>[]
    b.store.query=(pred,columns)=>b.store.querySql('SELECT '+columns.join(',')+
      ' FROM attachments WHERE id=?',[pred.filters.id])
    const active=new Set(),open=fs.openSync,close=fs.closeSync,move=fs.moveFileSync
    const stat=fs.statSync,unlink=fs.unlinkSync,read=fs.readSync
    const isPdf=p=>p===target||!!isolated&&p===isolated
    fs.mkdirSync=noop
    fs.openSync=(p,...args)=>{
      if(isPdf(p)&&active.size){
        throw Object.assign(Error('busy'),{code:13900014})
      }
      if(p.startsWith(target+'.citeora-recovery-')&&(args[0]&fs.OpenMode.CREATE)){
        docs.set(p,'')
        return {fd:{path:p,writing:true}}
      }
      const f=Object.assign(open(p,...args),{tryLock:noop})
      if(isPdf(p))active.add(f.fd)
      return f
    }
    fs.closeSync=f=>{active.delete(f.fd??f);close(f)}
    fs.statSync=p=>{
      if(!p?.path)return stat(p)
      if(p.writing)return stat(p.path)
      throw Error('no descriptor stat')
    }
    fs.lseek=()=>{throw Error('ESPIPE')}
    fs.readSync=(fd,buf,opt)=>{
      if(!isPdf(fd?.path))return read(fd,buf,opt)
      if(opt?.offset!==undefined)throw Error('ESPIPE')
      if(unlinked&&mode==='append'&&!failed){failed=true;throw Error('temporary read failure')}
      const n=Buffer.from(held).copy(Buffer.from(buf),0,fd.offset,fd.offset+65535)
      fd.offset+=n
      return n
    }
    fs.moveFileSync=(p,q,...args)=>{
      move(p,q,...args)
      if(p===target)isolated=q
    }
    fs.unlinkSync=p=>{
      if(p===isolated){
        if(mode==='resume'&&!failed)throw Error('temporarily busy')
        if(mode!=='stable')held=expected
        unlinked=true
      }
      return unlink(p)
    }
    const access=fs.accessSync
    fs.accessSync=p=>{
      if(mode==='interrupted lookup'&&unlinked&&p===isolated&&!failed){failed=true;throw Error('interrupted')}
      return access(p)
    }
    const write=fs.writeSync
    fs.writeSync=(fd,data)=>{
      if(!fd?.writing)return write(fd,data)
      docs.set(fd.path,docs.get(fd.path)+Buffer.from(data).toString())
      return data.byteLength
    }
    const svc=load(source('services/TrashService'),{DBHelper:b,StorageService:st,hilog,
      PdfTextCache:{remove:noop}},'TrashService')
    const report={pendingFiles:0}
    assert.ok(await svc.permanentlyDelete(1,ctx,false,undefined,report))
    assert.equal(report.pendingFiles,Number(mode!=='stable'))
    if(mode==='resume'){
      assert.ok(docs.has(isolated)&&!unlinked)
      failed=true
      await st.cleanupOrphanedPrivateStorage(ctx)
    }
    if(mode==='interrupted lookup'||mode==='append')assert.ok(failed)
    assert.equal(active.size,0)
    assert.ok(gone&&unlinked&&!docs.has(isolated))
    assert.equal(await b.hasPrivatePurge(row.id),mode!=='stable')
    if(mode!=='stable')assert.ok(docs.get(target)===expected&&!st.pendingPurgeEdit)
    else assert.ok(!docs.has(target))
  })
}


for(const external of [true,false])for(const mode of ['no fd stat','sequential','late restriction','edited handoff','resume']){
  test('permanent purge combines exclusive reads and limited descriptors '+(external?'external':'sandbox')+': '+mode,async t=>{
    const {st,fs,docs,local,trash,b,row,bytes,edit,ctx}=await retainedCleanupFixture(t,300000)
    const target=external?trash:local
    if(!external)st.isExternalStorage=()=>false
    docs.set(target,bytes)
    await b.safeExecuteSql('UPDATE local_articles SET deletedAt=1 WHERE id=1')
    let gone=false,isolated='',unlinked=false,blocked=0,failed=false,held=bytes
    const remove=b.permanentlyDeleteLiteratureItem
    b.permanentlyDeleteLiteratureItem=async(...args)=>{gone=await remove(...args);return gone}
    b.queryAttachmentsByItemId=()=>gone?[]:[row]
    b.queryAllLiteratureItemIds=()=>gone?[]:[1]
    b.queryAllAttachmentsAfterId=()=>[]
    b.store.query=(pred,columns)=>b.store.querySql('SELECT '+columns.join(',')+
      ' FROM attachments WHERE id=?',[pred.filters.id])
    const active=new Set(),open=fs.openSync,close=fs.closeSync,move=fs.moveFileSync
    const stat=fs.statSync,unlink=fs.unlinkSync,read=fs.readSync,original=stat(target)
    const isPdf=p=>p===target||!!isolated&&p===isolated
    fs.mkdirSync=noop
    fs.openSync=(p,...args)=>{
      if(isPdf(p)&&active.size&&(mode!=='late restriction'||gone)){
        blocked++
        throw Object.assign(Error('busy'),{code:13900014})
      }
      if(mode==='edited handoff'&&p.startsWith(target+'.citeora-recovery-')&&(args[0]&fs.OpenMode.CREATE)){
        docs.set(p,'')
        return {fd:{path:p,writing:true}}
      }
      const f=Object.assign(open(p,...args),{tryLock:noop})
      if(isPdf(p))active.add(f.fd)
      return f
    }
    fs.closeSync=f=>{active.delete(f.fd??f);close(f)}
    fs.statSync=p=>{
      if(!p?.path)return stat(p)
      if(p.writing)return stat(p.path)
      if(mode==='no fd stat')throw Error('no descriptor stat')
      return isPdf(p.path)?original:stat(p.path)
    }
    fs.lseek=()=>{throw Error('ESPIPE')}
    fs.readSync=(fd,buf,opt)=>{
      if(!isPdf(fd?.path))return read(fd,buf,opt)
      if(opt?.offset!==undefined)throw Error('ESPIPE')
      const n=Buffer.from(held).copy(Buffer.from(buf),0,fd.offset,fd.offset+65535)
      fd.offset+=n
      return n
    }
    fs.moveFileSync=(p,q,...args)=>{
      move(p,q,...args)
      if(p===target)isolated=q
    }
    fs.unlinkSync=p=>{
      if(p===isolated){
        if(mode==='resume'&&!failed){failed=true;throw Error('temporarily busy')}
        if(mode==='edited handoff')held=edit
        unlinked=true
      }
      return unlink(p)
    }
    const write=fs.writeSync
    fs.writeSync=(fd,data)=>{
      if(!fd?.writing)return write(fd,data)
      docs.set(fd.path,docs.get(fd.path)+Buffer.from(data).toString())
      return data.byteLength
    }
    const svc=load(source('services/TrashService'),{DBHelper:b,StorageService:st,hilog,
      PdfTextCache:{remove:noop}},'TrashService')
    const report={pendingFiles:0}
    assert.ok(await svc.permanentlyDelete(1,ctx,false,undefined,report))
    assert.ok(blocked>=2)
    assert.equal(report.pendingFiles,Number(['resume','edited handoff'].includes(mode)))
    if(mode==='resume'){
      assert.ok(failed&&docs.has(isolated))
      await st.cleanupOrphanedPrivateStorage(ctx)
    }
    assert.equal(active.size,0)
    assert.ok(gone&&unlinked&&!docs.has(isolated))
    assert.equal(await b.hasPrivatePurge(row.id),mode==='edited handoff')
    if(mode==='edited handoff')assert.ok(docs.get(target)===edit&&!st.pendingPurgeEdit)
    else assert.ok(!docs.has(target))
  })
}

for(const mode of ['small','medium','large','resource busy','edited','denied']){
  test('permanent purge supports one reader per document: '+mode,async t=>{
    const size=mode==='large'?2400000:mode==='small'?150000:300000
    const {st,fs,docs,local,b,row,bytes,edit,ctx}=await retainedCleanupFixture(t,size)
    st.isExternalStorage=()=>false
    docs.set(local,bytes)
    await b.safeExecuteSql('UPDATE local_articles SET deletedAt=1 WHERE id=1')
    const remove=b.permanentlyDeleteLiteratureItem
    let gone=false,opens=0
    b.permanentlyDeleteLiteratureItem=async(...args)=>{gone=await remove(...args);return gone}
    b.queryAttachmentsByItemId=()=>gone?[]:[row]
    const open=fs.openSync,close=fs.closeSync,active=new Set(),stat=fs.statSync,read=fs.readSync
    const copy=fs.copyFile,original=stat(local)
    fs.mkdirSync=noop
    fs.statSync=p=>p?.path===local?original:stat(p?.path??p)
    fs.readSync=(fd,buf,opts)=>fd.path===local&&!docs.has(local)?
      Buffer.from(bytes).copy(Buffer.from(buf),0,opts?.offset??0):read(fd,buf,opts)
    fs.read=async(fd,buf,opts)=>fs.readSync(fd,buf,opts)
    fs.copyFile=(p,q)=>copy(p?.path??p,q)
    fs.openSync=(p,...args)=>{
      if(p===local&&active.size){
        if(mode==='edited')docs.set(local,edit)
        if(mode==='resource busy')throw Object.assign(Error('unavailable'),{code:13900014})
        throw Error(mode==='denied'?'permission denied':'busy')
      }
      const file=Object.assign(open(p,...args),{tryLock:noop})
      if(p===local){opens++;active.add(file.fd)}
      return file
    }
    fs.closeSync=file=>{active.delete(file.fd??file);return close(file)}
    const Sha256Compat=load(source('utils/Sha256Compat'),{canIUse:()=>false},'Sha256Compat')
    const real=load(source('services/StorageService'),{fs,hilog,Sha256Compat,
      ServiceMsg:{format:key=>key}},'StorageService')
    real.yieldToUi=async()=>{}
    st.sha256File=real.sha256File
    const svc=load(source('services/TrashService'),{DBHelper:b,StorageService:st,hilog,
      PdfTextCache:{remove:noop}},'TrashService')
    const report={pendingFiles:0}
    const expected=!['edited','denied'].includes(mode)
    assert.equal(await svc.permanentlyDelete(1,ctx,false,undefined,report),expected)
    assert.equal(gone,expected)
    assert.ok(opens>0)
    if(expected)assert.ok(!docs.has(local))
    else assert.ok(docs.get(local)===(mode==='edited'?edit:bytes))
    assert.equal(active.size,0)
    assert.equal(report.pendingFiles,0)
    assert.equal(await b.hasPrivatePurge(row.id),false)
  })
}

for(const mode of ['retry','lock changed','read limit']){
  test('permanent purge keeps large selection during '+mode,async t=>{
    const {st,fs,docs,local,bytes,edit,hash}=await retainedCleanupFixture(t,2500000)
    docs.set(local,bytes)
    let locks=0,readers=0
    const open=fs.openSync,read=fs.readSync
    fs.openSync=(...args)=>{
      readers++
      return Object.assign(open(...args),{tryLock(){
        if(++locks===1&&mode!=='read limit')throw Error('busy')
      }})
    }
    fs.readSync=(fd,buf,opts)=>{
      if(buf.byteLength>1024*1024)throw Error('read limit exceeded')
      return read(fd,buf,opts)
    }
    st.yieldToUi=async()=>{if(mode==='lock changed')docs.set(local,edit)}
    const expected=mode==='lock changed'?'':hash(bytes)
    assert.equal(await st.selectPurgeDigest(local,fs.statSync(local)),expected)
    assert.equal(locks,mode==='read limit'?1:2)
    assert.equal(readers,1)
  })
}

test('permanent purge positions held descriptors after a transient failure and captures short reads',async t=>{
  const {st,fs,docs,local,bytes,hash}=await retainedCleanupFixture(t,1400000)
  const content=bytes.slice(0,275313)+'Z'+bytes.slice(275314)
  docs.set(local,content)
  const reader=fs.openSync(local),seek=fs.lseek
  let attempts=0
  fs.lseek=(...args)=>{if(attempts===1)throw Error('unavailable');return seek(...args)}
  fs.readSync=(fd,buf,opts)=>{
    if(opts&&++attempts!==2)throw Error('position unavailable')
    const from=opts?.offset??fd.offset
    const count=Buffer.from(content).copy(Buffer.from(buf),0,from,from+32768)
    if(!opts)fd.offset+=count
    return count
  }
  try{
    assert.equal(st.canReadPurgePosition(reader),true)
    assert.equal(attempts,2)
    const capture=new Uint8Array(content.length)
    reader.fd.offset=17000
    assert.equal(st.boundedPurgeDigest(reader,content.length,0,capture),hash(content))
    assert.ok(Buffer.from(capture).equals(Buffer.from(content)))
    assert.equal(st.boundedPurgeDigest(reader,content.length-123,123),hash(content.slice(123)))
    assert.equal(st.boundedPurgeDigest(reader,content.length,0,new Uint8Array(1)),'')
  }finally{fs.closeSync(reader)}
})

for(const mode of ['unchanged','unread block','large tail','watched middle','unwatched middle','native middle']){
  test('permanent purge initial digest rejects a save in an unread block: '+mode,async t=>{
    const size=mode.endsWith('middle')?4800000:mode==='large tail'?2400000:1400000
    const {st,fs,docs,local,bytes,hash}=await retainedCleanupFixture(t,size)
    const at=mode.endsWith('middle')?2300011:mode==='large tail'?size-12345:1252523
    const edited=bytes.slice(0,at)+'Y'+bytes.slice(at+1)
    docs.set(local,bytes)
    const Sha256Compat=load(source('utils/Sha256Compat'),{canIUse:()=>false},'Sha256Compat')
    const real=load(source('services/StorageService'),{fs,hilog,Sha256Compat,
      ServiceMsg:{format:key=>key}},'StorageService')
    real.yieldToUi=async()=>{}
    let nativeReads=0
    if(mode==='native middle'){
      const native=load(source('services/StorageService'),{fs,hilog,Sha256Compat,
        fileHash:{hash:async p=>{nativeReads++;return hash(docs.get(p))}}},'StorageService')
      st.unwatchedPurgeDigest=native.unwatchedPurgeDigest
    }
    let hashing=false,injected=false,locks=0,notify,stopped=false
    st.sha256File=(...args)=>{hashing=true;return real.sha256File(...args)}
    const read=fs.readSync,open=fs.openSync,close=fs.closeSync
    fs.openSync=(...args)=>Object.assign(open(...args),{tryLock(){this.locked=true;locks++}})
    fs.closeSync=file=>{if(file.locked)locks--;close(file)}
    if(mode==='watched middle')fs.createWatcher=(_,mask,fn)=>({start(){notify=fn},stop(){stopped=true}})
    fs.readSync=(fd,...args)=>{
      const count=read(fd,...args)
      if(hashing&&count&&fd.path===local&&!injected&&mode!=='unchanged'){
        injected=true
        queueMicrotask(()=>{docs.set(local,edited);notify?.()})
      }
      return count
    }
    const digest=await st.selectPurgeDigest(local,fs.statSync(local))
    assert.equal(injected,mode!=='unchanged')
    assert.equal(digest,injected?'':hash(bytes))
    assert.ok(docs.get(local)===(injected?edited:bytes))
    assert.equal(locks,0)
    assert.equal(stopped,mode==='watched middle')
    assert.equal(nativeReads,Number(mode==='native middle'))
  })
}

for(const fault of ['open','lock','close','offline']){
  test('permanent purge abandons an incomplete selection: '+fault,async t=>{
    const {st,fs,docs,local,bytes}=await retainedCleanupFixture(t,2200000)
    docs.set(local,bytes)
    const open=fs.openSync,close=fs.closeSync
    let injected=false,opened=0
    const fail=()=>{injected=true;throw Error('unavailable')}
    fs.openSync=(...args)=>{
      if(fault==='open')fail()
      opened++
      return Object.assign(open(...args),{tryLock:fault==='lock'?fail:noop})
    }
    fs.closeSync=file=>{close(file);opened--;if(fault==='close')fail()}
    if(fault==='offline')fs.read=fail
    assert.equal(await st.selectPurgeDigest(local,fs.statSync(local)),'')
    assert.ok(injected&&docs.get(local)===bytes)
    assert.equal(opened,0)
  })
}

for(const phase of ['unchanged','reserve read','reserve stat','reserve unlink','coarse reserve unlink','large reserve read']){
  test('permanent purge protects a detached editor: '+phase,async t=>{
    const {st,fs,docs,local,bytes,edit,hash}=await retainedCleanupFixture(t,
      phase==='large reserve read'?2200000:150000)
    docs.set(local,bytes)
    const work=local+'.citeora-recovery-123-0',reserve=work+'/reserve.pdf'
    const stat=fs.statSync,unlink=fs.unlinkSync,read=fs.readSync,copy=fs.copyFile
    let removed=false,held=bytes,compared=false
    fs.mkdirSync=noop
    fs.statSync=p=>{
      if(p===reserve&&compared&&phase==='reserve stat')held=edit
      if(p?.path===local&&!docs.has(local)){
        const time=held===edit&&phase==='reserve unlink'?17:9
        return {ino:2,size:held.length,ctime:time,mtime:time}
      }
      return stat(p?.path??p)
    }
    fs.copyFile=async(p,q)=>{
      if(removed&&p?.path===local)docs.set(q,held)
      else await copy(p?.path??p,q)
    }
    fs.readSync=(fd,buf,opts)=>!docs.has(local)&&fd.path===local?
      Buffer.from(held).copy(Buffer.from(buf),0,opts?.offset??0):read(fd,buf,opts)
    fs.read=async(fd,buf,opts)=>{
      const n=fs.readSync(fd,buf,opts)
      if(removed&&fd.path===reserve&&opts?.offset===0){
        compared=true
        if(phase.endsWith('reserve read'))held=edit
      }
      return n
    }
    fs.unlinkSync=p=>{
      if(p===work+'/detached.pdf')removed=true
      if(p===reserve&&phase.endsWith('reserve unlink'))held=edit
      unlink(p)
    }
    const reader=fs.openSync(local)
    try{
      const done=await st.purgeHeldCopy(local,reader,hash(bytes),()=>true,work)
      assert.ok(removed&&compared)
      assert.equal(done,phase==='unchanged')
      if(done)assert.ok(!docs.has(local))
      else assert.ok(held===edit&&docs.get(local)===edit,'detached edit lost')
    }finally{fs.closeSync(reader)}
  })
}

for(const external of [false,true])for(const phase of ['unchanged','coarse timestamp','replaced','identical replacement']){
  test('permanent purge pins all attachments before copying '+(external?'external':'sandbox')+': '+phase,async t=>{
    const payload='%'+('X'.repeat(300000))+'\n0 0 300 300 re f'
    const pdf=publicationPdf('',String(payload.length),'\n',payload)
    const edited=pdf.slice(0,12523)+'Y'+pdf.slice(12524)
    const {st,row,b,ctx,fs,docs,trash,local,inc}=await retainedCleanupFixture(t,pdf.length)
    const first=external?inc:local
    const other={...row,id:'234567ab',fileName:'supplement.pdf',relativePath:'Storage/234567ab/supplement.pdf',isPrimary:false}
    const second=(external?trash:local).replace(row.id,other.id).replace(row.fileName,other.fileName)
    docs.set(first,pdf)
    docs.set(second,pdf)
    if(!external)st.isExternalStorage=()=>false
    await b.safeExecuteSql('UPDATE local_articles SET deletedAt=1 WHERE id=1')
    await b.safeExecuteSql('INSERT INTO attachments(id,itemId,fileName,relativePath,fileSize,isPrimary,createdTime) '+
      'VALUES(?,1,?,?,?,0,1)',[other.id,other.fileName,other.relativePath,other.fileSize])
    let gone=false,saved=false
    b.queryAttachmentsByItemId=()=>gone?[]:[row,other]
    const remove=b.permanentlyDeleteLiteratureItem
    b.permanentlyDeleteLiteratureItem=async(...args)=>{gone=await remove(...args);return gone}
    trackPurgeInodes(fs)
    const stat=fs.statSync,open=fs.openSync
    fs.openSync=(...args)=>Object.assign(open(...args),{tryLock:noop})
    fs.statSync=p=>p===second&&saved&&phase!=='coarse timestamp'?{...stat(p),ino:982n,ctime:18}:stat(p)
    const save=()=>{
      if(saved||phase==='unchanged')return
      saved=true
      docs.set(second,phase==='identical replacement'?pdf:edited)
    }
    if(external){
      const copy=fs.copyFile
      fs.copyFile=async(p,q)=>{await copy(p,q);if(p===first)save()}
    }else{
      const preserve=st.copyPdfIfChanged
      st.copyPdfIfChanged=async(...args)=>{const ok=await preserve(...args);if(args[0]===first)save();return ok}
    }
    const svc=load(source('services/TrashService'),{DBHelper:b,StorageService:st,hilog,
      PdfTextCache:{remove:noop}},'TrashService')
    const report={pendingFiles:0}
    const ok=await svc.permanentlyDelete(1,ctx,false,undefined,report)
    assert.equal(saved,phase!=='unchanged')
    assert.equal(ok,!saved)
    assert.equal(gone,!saved)
    assert.equal(report.pendingFiles,0)
    if(saved){
      assert.equal((await b.queryLiteratureItemById(1)).deletedAt,1)
      assert.ok(docs.get(first)===pdf&&docs.get(second)===(phase==='identical replacement'?pdf:edited))
      assert.equal(await b.hasPrivatePurge(other.id),false)
    }else assert.ok(!docs.has(first)&&!docs.has(second)&&!docs.has(trash))
  })
}

for(const fault of ['new target','target offline','isolation unavailable','root switch']){
  test('permanent purge preserves incoming PDF before commit: '+fault,async t=>{
    const {st,row,b,ctx,fs,docs,trash,inc,bytes,prefs}=await retainedCleanupFixture(t,500)
    docs.set(inc,bytes)
    await b.safeExecuteSql('UPDATE local_articles SET deletedAt=1 WHERE id=1')
    b.queryAttachmentsByItemId=()=>[row]
    const hash=st.sha256File,access=fs.accessSync
    let injected=false
    st.sha256File=async(p,...args)=>{
      const value=await hash(p,...args)
      if(!injected&&p===inc&&fault!=='isolation unavailable'){
        injected=true
        if(fault==='new target')docs.set(trash,bytes)
        if(fault==='root switch')await prefs.setStorageUriAndWait('/other')
        if(fault==='target offline')fs.accessSync=q=>{if(q===trash)throw Error('offline');return access(q)}
      }
      return value
    }
    if(fault==='isolation unavailable')st.uniqueMigrationPath=(p,marker)=>{
      if(marker==='.citeora-recovery-'){injected=true;throw Error('no spare name')}
      return p+marker+'1'
    }
    const svc=load(source('services/TrashService'),{DBHelper:b,StorageService:st,hilog,
      PdfTextCache:{remove:noop}},'TrashService')
    assert.equal(await svc.permanentlyDelete(1,ctx,false),false)
    assert.ok(injected&&docs.get(inc)===bytes)
    if(fault==='new target')assert.equal(docs.get(trash),bytes)
    assert.equal((await b.queryLiteratureItemById(1)).deletedAt,1)
    assert.equal(await b.hasPrivatePurge(row.id),false)
  })
}

for(const external of [false,true])for(const phase of ['coarse ownership lookup','initial hash','second hash','busy reader','ownership lookup',
  ...(external?['published','new publication','published replacement','published without staging',
    'published during move','published owner changed','published locked']:[])]){
  test('permanent purge verifies original files '+(external?'external':'sandbox')+': '+phase,async t=>{
    const payload='%'+('X'.repeat(300000))+'\n0 0 300 300 re f'
    const pdf=publicationPdf('',String(payload.length),'\n',payload)
    const edited=pdf.slice(0,12523)+'Y'+pdf.slice(12524)
    const {st,row,b,ctx,fs,docs,trash,local,dest,dir,inc}=await retainedCleanupFixture(t,pdf.length)
    const path=external?trash:local
    if(!external){st.isExternalStorage=()=>false;st.resolveAttachmentPath=()=>path}
    docs.set(path,pdf)
    const category=phase.startsWith('published')
    if(category)docs.set(dest,pdf)
    if(phase==='published replacement')docs.set(inc,pdf)
    await b.safeExecuteSql('UPDATE local_articles SET deletedAt=1 WHERE id=1')
    let gone=false,injected=false,locks=0
    b.queryAttachmentsByItemId=()=>gone?[]:[row]
    const svc=load(source('services/TrashService'),{DBHelper:b,StorageService:st,hilog,
      PdfTextCache:{remove:noop}},'TrashService')
    trackPurgeInodes(fs)
    const open=fs.openSync,close=fs.closeSync,move=fs.moveFileSync,stat=fs.statSync
    const replace=p=>{injected=true;docs.set(p,edited)}
    fs.statSync=p=>docs.get(p)===edited&&phase!=='coarse ownership lookup'?{...stat(p),ino:131,mtime:18,ctime:18}:stat(p)
    if(phase.endsWith('ownership lookup')){
      const read=b.migrationReservedPaths
      b.migrationReservedPaths=async(...args)=>{
        const result=await read(...args)
        if(!injected)replace(path)
        return result
      }
    }
    fs.openSync=(p,...args)=>Object.assign(open(p,...args),{tryLock(){
      if(phase==='busy reader'&&!injected){replace(path);throw Error('busy')}
      if(phase==='published locked'&&p===dest){injected=true;throw Error('busy')}
      this.locked=true
      locks++
    }})
    fs.closeSync=(file,...args)=>{if(file.locked)locks--;return close(file,...args)}
    const remove=b.permanentlyDeleteLiteratureItem
    b.permanentlyDeleteLiteratureItem=async(...args)=>{
      gone=await remove(...args)
      if(['new publication','published replacement','published without staging'].includes(phase))replace(dest)
      if(phase==='published owner changed'){
        injected=true
        docs.set(dir+'/metadata.json',JSON.stringify({item:{id:99}}))
      }
      return gone
    }
    fs.moveFileSync=(from,...args)=>{
      if(phase==='published during move'&&from===dest&&!injected)replace(dest)
      return move(from,...args)
    }
    if(phase.endsWith('hash')){
      // The digest itself detects the save. An exception must not start
      // a replacement snapshot of the newly edited file.
      const Sha256Compat=load(source('utils/Sha256Compat'),{canIUse:()=>false},'Sha256Compat')
      const real=load(source('services/StorageService'),{fs,hilog,Sha256Compat,
        ServiceMsg:{format:(key,args)=>key+args}},'StorageService')
      const read=fs.readSync
      let n=0
      st.sha256File=(p,...args)=>{if(p===path)n++;return real.sha256File(p,...args)}
      fs.readSync=(fd,...args)=>{
        const bytes=read(fd,...args)
        if(!injected&&fd.path===path&&bytes&&n===(phase==='initial hash'?1:2))replace(path)
        return bytes
      }
    }
    const result=await svc.permanentlyDelete(1,ctx,false)
    assert.equal(locks,0)
    if(phase!=='published')assert.ok(injected)
    if((!category&&phase!=='new publication')||phase==='published locked'){
      assert.equal(result,false)
      assert.equal(gone,false)
      assert.equal((await b.queryLiteratureItemById(1)).deletedAt,1)
      assert.ok(docs.get(path)===(phase==='published locked'?pdf:edited))
    }else{
      assert.ok(gone)
      if(phase==='published')assert.ok(!docs.has(dest)&&!docs.has(path))
      else if(phase==='published owner changed')assert.ok(docs.get(dest)===pdf)
      else assert.ok(docs.get(dest)===edited,'concurrent PDF lost')
    }
  })
}

for(const external of [false,true])for(const mode of ['busy','changed','registered','pending read','pending unlink',
  'pending truncated','pending new notes','pending short','pending short first','pending short last','denied unlink','offline after move','edit after move','edited isolation',
  'pending read once','pending unlink once','large marker','locked after commit','same bytes new inode',
  'unsupported moves','copy instead of move','silent move']){
  test('retry committed purge '+(external?'external':'sandbox')+' '+mode,async t=>{
    const payload='%'+('X'.repeat(300000))+'\n0 0 300 300 re f'
    const pdf=publicationPdf('',String(payload.length),'\n',payload)
    const {st,row,b,ctx,fs,docs,trash,local,restart}=await retainedCleanupFixture(t,pdf.length)
    b.store.query=(pred,columns)=>{
      assert.equal(pred.table,'attachments')
      return b.store.querySql('SELECT '+columns.join(',')+' FROM attachments WHERE id=?',[pred.filters.id])
    }
    const target=external?trash:local,dir=local.slice(0,local.lastIndexOf('/'))
    const marker=dir+'/metadata.json',pending=marker+'.citeora-pending-abc123-1797900000000-0'
    const content=JSON.stringify({schemaVersion:1,itemKey:row.id,item:{id:1},attachment:row,attachments:[row],
      notes:[{content:mode==='large marker'?'x'.repeat(2200000):'private notes'}]})
    if(!external){st.isExternalStorage=()=>false;st.resolveAttachmentPath=()=>target}
    docs.set(target,pdf)
    const metadata=mode.startsWith('pending')||mode==='large marker'
    if(metadata){docs.set(marker,content);docs.set(pending,content)}
    if(mode==='pending truncated')docs.set(pending,content.slice(0,-2))
    if(mode==='pending new notes')docs.set(pending,content.replace('private notes','updated notes').slice(0,-5))
    const fragment=marker+'.citeora-pending-xyz-1797900000001-0'
    if(mode==='pending short')docs.set(pending,'{"item":')
    if(mode.startsWith('pending short ')){
      if(mode.endsWith('first'))docs.delete(pending)
      docs.set(fragment,'{"item":')
      if(mode.endsWith('first'))docs.set(pending,content)
    }
    await b.safeExecuteSql('UPDATE local_articles SET deletedAt=1 WHERE id=1')
    let gone=false,busy=true,faults=0,replaced=false
    b.queryAttachmentsByItemId=()=>gone?[]:[row]
    b.queryAllLiteratureItemIds=()=>gone?[]:[1]
    b.queryAllAttachmentsAfterId=()=>[]
    const remove=b.permanentlyDeleteLiteratureItem
    b.permanentlyDeleteLiteratureItem=async(...args)=>{gone=await remove(...args);return gone}
    const move=fs.moveFileSync,read=fs.readTextSync,unlink=fs.unlinkSync,stat=fs.statSync,open=fs.openSync
    fs.openSync=(...a)=>Object.assign(open(...a),{tryLock(){
      if(mode==='locked after commit'&&gone&&busy){faults++;throw Error('locked')}
    }})
    let isolated='',renames=0
    const planned=['denied unlink','offline after move','edit after move','edited isolation'].includes(mode)
    const access=fs.accessSync
    fs.accessSync=p=>{
      if(isolated&&busy){
        if(p===isolated&&['offline after move','edited isolation'].includes(mode)){faults++;throw Error('offline')}
        if(p===target&&mode==='edit after move'&&!faults){faults++;docs.set(isolated,'U'+pdf.slice(1))}
      }
      return access(p)
    }
    fs.moveFileSync=(from,to,...a)=>{
      if(mode==='unsupported moves')throw Object.assign(Error('no move'),{code:13900031})
      if(planned&&gone&&(from===target||to===target)){
        move(from,to,...a);renames++
        if(from===target)isolated=to
        return
      }
      if(mode==='copy instead of move'){docs.set(to,docs.get(from));return}
      if(mode==='silent move')return
      if(from===target&&gone&&busy&&!metadata&&mode!=='locked after commit'){
        faults++;throw Object.assign(Error('no move'),{code:13900031})
      }
      return move(from,to,...a)
    }
    fs.statSync=p=>p===target&&replaced?{...stat(p),ino:123}:planned&&(p===target||p===isolated)?
      {...stat(p),ctime:9+renames,ctimeNs:BigInt(9+renames)}:stat(p)
    fs.readTextSync=p=>{
      if(p===pending&&mode.startsWith('pending read')&&busy&&(gone||mode.endsWith('once'))){
        faults++;if(mode.endsWith('once'))busy=false
        throw Error('busy')
      }
      return read(p)
    }
    fs.unlinkSync=p=>{
      if(isolated&&p===isolated&&mode==='denied unlink'&&busy){faults++;throw Error('busy')}
      if(p===pending&&mode.startsWith('pending unlink')&&busy){
        faults++;if(mode.endsWith('once'))busy=false
        return
      }
      return unlink(p)
    }
    const svc=load(source('services/TrashService'),{DBHelper:b,StorageService:st,hilog,
      PdfTextCache:{remove:noop}},'TrashService')
    const report={pendingFiles:0}
    if(['unsupported moves','copy instead of move','silent move'].includes(mode)){
      const before=new Map(docs)
      assert.equal(await svc.permanentlyDelete(1,ctx,false,undefined,report),false)
      assert.equal(gone,false)
      assert.equal((await b.queryLiteratureItemById(1)).deletedAt,1)
      assert.deepEqual(docs,before)
      assert.equal(await b.hasPrivatePurge(row.id),false)
      return
    }
    assert.ok(await svc.permanentlyDelete(1,ctx,false,undefined,report))
    const deferred=!['large marker','pending truncated','pending new notes'].includes(mode)&&!mode.endsWith('once')
    assert.equal(report.pendingFiles,Number(deferred))
    assert.equal(gone,true)
    if(!['large marker','pending truncated','pending new notes'].includes(mode)&&
      !mode.startsWith('pending short'))assert.ok(faults>0)
    if(deferred){
      assert.ok(await b.hasPrivatePurge(row.id))
      assert.ok(docs.has(metadata?pending:target)||(planned&&docs.has(isolated))||docs.has(fragment))
      const plan=await b.archiveHint('pdfCleanup:'+row.id+':1:1')
      assert.ok(plan&&!plan.includes('private notes'))
    }
    busy=false
    if(mode==='changed')docs.set(target,'U'+pdf.slice(1))
    if(mode==='edited isolation')docs.set(isolated,'U'+pdf.slice(1))
    if(mode==='same bytes new inode')replaced=true
    if(mode==='registered'){
      await b.safeExecuteSql("INSERT INTO local_articles(id,title) VALUES(2,'new owner')")
      await b.safeExecuteSql('INSERT INTO attachments(id,itemId,fileName,relativePath) VALUES(?,?,?,?)',
        [row.id,2,row.fileName,row.relativePath])
    }
    for(let i=0;i<3;i++){
      const next=restart()
      next.isExternalStorage=()=>external
      await next.cleanupOrphanedPrivateStorage(ctx)
    }
    if(mode.startsWith('pending short')){
      if(mode!=='pending short')assert.ok(!docs.has(pending))
      assert.equal(docs.get(mode==='pending short'?pending:fragment),'{"item":')
      assert.ok(!docs.has(marker)&&!docs.has(target)&&await b.hasPrivatePurge(row.id))
    }else if(['edit after move','edited isolation'].includes(mode)){
      assert.ok([docs.get(target),docs.get(isolated)].includes('U'+pdf.slice(1)),'concurrent edit lost')
      assert.ok(await b.hasPrivatePurge(row.id))
    }else if(['changed','same bytes new inode','registered'].includes(mode)){
      assert.equal(docs.get(target),mode==='changed'?'U'+pdf.slice(1):pdf)
    }else{
      assert.ok(!docs.has(target)&&!docs.has(pending)&&!docs.has(marker),'unchanged files must be removed')
      if(planned)assert.ok(isolated&&!docs.has(isolated),'lost track of isolated PDF')
      assert.equal(await b.hasPrivatePurge(row.id),false)
      assert.equal(await b.archiveHint('pdfCleanup:'+row.id+':1:1'),'')
    }
  })
}

// Keep inode identity through a rename for path-only fixtures used by purge.
function trackPurgeInodes(fs){
  const stat=fs.statSync,move=fs.moveFileSync,unlink=fs.unlinkSync,ids=new Map()
  let serial=1n
  fs.statSync=p=>{
    const value=stat(p)
    if(!ids.has(p))ids.set(p,serial++)
    return {...value,ino:ids.get(p)}
  }
  fs.moveFileSync=(p,q,mode)=>{
    const {ino}=fs.statSync(p)
    move(p,q,mode)
    ids.delete(p)
    ids.set(q,ino)
  }
  fs.unlinkSync=p=>{unlink(p);ids.delete(p)}
}

for(const noStat of [false,true])for(const mode of ['before first','known length','grew during read','changed in place','stream']){
  test('permanent purge resumes a stalled sequential save: '+mode+(noStat?' without stat':''),async t=>{
    const {st,fs,docs,local,bytes,hash}=await retainedCleanupFixture(t,120000)
    const isolated=local+'.citeora-recovery-1777777777777-1'
    const saved=mode==='changed in place'?bytes.slice(0,-1)+'Z':bytes+'x'.repeat(mode==='stream'?8500000:55149)
    docs.set(isolated,bytes)
    const stat=fs.statSync,initial=stat(isolated),open=fs.openSync,read=fs.readSync
    const reader=open(isolated,0),content=Buffer.from(saved)
    const stall=mode==='before first'?0:mode==='grew during read'?bytes.length:mode==='stream'?8420000:65535
    let empties=0
    fs.statSync=p=>{
      if(p!==reader.fd)return stat(p?.path??p)
      if(noStat)throw Error('no descriptor metadata')
      return {...initial,size:mode==='grew during read'&&!reader.fd.offset?bytes.length:saved.length}
    }
    fs.openSync=(p,flags)=>{
      if(flags&&!docs.has(p))docs.set(p,'')
      return open(p,flags)
    }
    fs.readSync=(fd,buf,opts)=>{
      if(fd!==reader.fd)return read(fd,buf,opts)
      if(fd.offset>=stall&&empties<3){empties++;return 0}
      const n=content.copy(Buffer.from(buf),0,fd.offset,fd.offset+(mode==='grew during read'?bytes.length:65535))
      fd.offset+=n
      return n
    }
    fs.writeSync=(fd,buf)=>{
      docs.set(fd.path,docs.get(fd.path)+Buffer.from(buf).toString())
      return buf.byteLength
    }
    try{
      assert.equal(await st.retireSequentialPurgeReader(local,isolated,isolated,reader,bytes.length,
        hash(bytes),()=>true,new Uint8Array(Buffer.from(bytes))),false)
      assert.equal(empties,3)
      assert.equal(reader.fd.offset,content.length)
      if(mode==='stream')assert.ok(docs.get(local)===saved)
      else assert.ok(Buffer.from(st.pendingPurgeEdit.bytes).equals(content))
    }finally{
      fs.closeSync(reader)
      st.pendingPurgeEdit=undefined
    }
  })
}

for(const code of [13900031,13900043])for(const mode of ['during lock','existing edit','existing edit watched']){
  test('permanent purge separates earlier saves from unsupported lock edits '+code+' '+mode,async t=>{
    const {st,fs,docs,trash,b,row,bytes,edit,ctx,hash}=await retainedCleanupFixture(t,120000)
    docs.set(trash,mode==='during lock'?bytes:edit)
    b.queryAttachmentsByItemId=()=>[row]
    const open=fs.openSync
    let attempted=false
    if(mode==='existing edit watched')fs.createWatcher=()=>({start:noop,stop:noop})
    fs.openSync=(p,...args)=>Object.assign(open(p,...args),{tryLock(){
      if(p!==trash)return
      attempted=true
      if(mode==='during lock')docs.set(trash,edit)
      if(mode!=='existing edit')throw Object.assign(Error('unsupported'),{code})
    }})
    const plan=new Map()
    const ok=await st.ensureRecoverableItemFiles(1,ctx,true,plan)
    assert.ok(attempted&&docs.get(trash)===edit)
    assert.equal(ok,mode!=='during lock')
    if(ok)assert.equal(plan.get(row.id),hash(edit))
    else {
      assert.ok(!plan.has(row.id))
      assert.ok(await st.ensureRecoverableItemFiles(1,ctx,true,plan))
      assert.equal(plan.get(row.id),hash(edit))
    }
  })
}

for(const mode of ['short empty','short stat','unrelated prefix','lost source','target empty',
  'prefix empty','target recheck','copy empty','copy stat','target stat']){
  test('purge replay retains evidence across repeated interruptions: '+mode,async t=>{
    const {fs,docs,local,edit,hash,b,restart}=await retainedCleanupFixture(t,300000)
    const isolation=local+'.citeora-recovery-1777777777777-1'
    const key='pdfEdit:'+isolation
    const open=fs.openSync,stat=fs.statSync,query=b.store.querySql,move=fs.moveFileSync,read=fs.readSync
    b.store.querySql=(...args)=>{
      const rows=query(...args)
      rows.getBlob=i=>rows.getString(i)
      return rows
    }
    await b.savePurgeStream(isolation,async append=>{
      await append(new Uint8Array(Buffer.from(edit)))
      return JSON.stringify({stream:true,path:local,size:edit.length,digest:hash(edit)})
    })
    let blocked=true,checks=0,unavailable=0
    const short=mode.startsWith('short')||mode==='unrelated prefix'
    fs.openSync=(p,flags)=>{
      if(flags&&!docs.has(p))docs.set(p,'')
      return open(p,flags)
    }
    fs.statSync=p=>{
      if(p===local&&unavailable>0){unavailable--;throw Error('metadata busy')}
      if(blocked&&mode.endsWith(' stat')&&p===local&&docs.has(local)&&checks++===2)throw Error('busy')
      if(blocked&&mode==='short stat'&&docs.get(p)?.length===262144&&checks++%2===1)throw Error('busy')
      return stat(p?.path??p)
    }
    fs.writeSync=(fd,buf)=>{
      if(blocked&&short&&docs.get(fd.path).length)throw Error('volume full')
      docs.set(fd.path,docs.get(fd.path)+Buffer.from(buf).toString())
      return buf.byteLength
    }
    fs.readSync=(fd,buf,opt)=>{
      if(blocked){
        if(mode==='prefix empty'&&fd.path!==local&&buf.byteLength===535)return 0
        if(fd.path===local&&['target empty','copy empty'].includes(mode))return 0
        if(fd.path===local&&mode==='target recheck'&&checks++===1)return 0
        if(mode==='short empty'&&docs.get(fd.path)?.length===262144)return 0
      }
      return read(fd,buf,opt)
    }
    fs.moveFileSync=(p,q,...args)=>{
      if(blocked&&q===local){
        docs.set(q,docs.get(p).slice(0,mode.startsWith('copy')?edit.length:535))
        if(mode==='lost source'){docs.delete(p);unavailable=2}
        throw Error('move interrupted')
      }
      return move(p,q,...args)
    }
    const copies=()=>[...docs.keys()].filter(x=>x.startsWith(local+'.citeora-recovery-'))
    const unrelated='X'.repeat(262144)
    for(let pass=0;pass<3;pass++){
      const done=await restart().resumePurgeEdit(local,isolation,()=>true)
      if(pass===0&&mode==='unrelated prefix')docs.set(copies()[0],unrelated)
      if(done)break
      assert.ok(await b.archiveHint(key))
      assert.ok(copies().filter(p=>docs.get(p)!==unrelated).length<=1)
    }
    blocked=false
    assert.ok(await restart().resumePurgeEdit(local,isolation,()=>true))
    assert.ok(docs.get(local)===edit)
    assert.deepEqual(copies().map(p=>docs.get(p)),mode==='unrelated prefix'?[unrelated]:[])
    assert.equal(await b.archiveHint(key),'')
  })
}

test('year pages sort globally, using id descending for ties and placing unknown years last both ways', async t => {
  const { db, DBHelper } = fixture(t)
  const add = db.prepare('INSERT INTO local_articles(id,year,dateAdded) VALUES(?,?,?)')
  const values = [2017, 0, 2026, -1, 2026, null, 1989]
  const rows = Array.from({ length: 717 }, (_, i) => ({ id: i + 1, year: values[i % values.length] }))
  for (const {id, year} of rows) add.run(id, year, id % 13)
  assert.deepEqual(await DBHelper.searchLibraryPage('  ', 0, false, null, 200), [])
  for (const order of [1, -1]) {
    const expected = rows.slice().sort((a, b) => {
      if (a.year > 0 && b.year > 0) return order * (a.year - b.year) || b.id - a.id
      if (a.year > 0) return -1
      if (b.year > 0) return 1
      return b.id - a.id
    })
    const result = []
    // Model a UI requesting a look-ahead row and keeping only the first 200.
    for (let page = 0; page < 5; page++) {
      const batch = await DBHelper.searchLibraryPage('  ', 0, false, result.at(-1) ?? null, 201, order)
      result.push(...batch.slice(0, 200))
      if (batch.length <= 200) break
    }
    assert.deepEqual(result.map(x => x.id), expected.map(x => x.id))
    assert.deepEqual(await DBHelper.searchLibraryPage('', 0, false, result.at(-1), 1, order), [])
  }
})

test('year pages respect categories, unfiled, trash, literal and Unicode searches at page size one', async t => {
  const { db, DBHelper } = fixture(t)
  db.exec(`INSERT INTO local_articles(id,title,author,year,dateAdded,deletedAt) VALUES
    (1,'100%_','ÖZTÜRK',2024,99,0),(2,'100X_','Li',2018,77,0),(3,'100%_','ÖZTÜRK',2026,1,0),
    (4,'100%_','ÖZTÜRK',0,15,0),(5,'100%_','Li',2021,32,0),(6,'100%_','Li',2021,3,0),
    (7,'100%_','ÖZTÜRK',2022,3,1),(8,'100%_','ÖZTÜRK',2010,3,2),(9,'100%_','Li',0,3,3);
    INSERT INTO collection_articles VALUES(7,1),(7,2),(8,1),(7,3),(8,6)`)
  async function ids(query, category, trash, order) {
    const result = []
    while (result.length < 10) {
      const [next] = await DBHelper.searchLibraryPage(query, category, trash, result.at(-1) ?? null, 1, order)
      if (!next) return result.map(x => x.id)
      result.push(next)
    }
    assert.fail('year cursor did not advance')
  }
  assert.deepEqual(await ids('', 7, false, 1), [2, 1, 3])
  assert.deepEqual(await ids('%_', 7, false, -1), [3, 1])
  assert.deepEqual(await ids('öztürk', 0, false, 1), [1, 3, 4])
  assert.deepEqual(await ids('öztürk', 0, false, -1), [3, 1, 4])
  assert.deepEqual(await ids('', -1, false, 1), [5, 4])
  assert.deepEqual(await ids('', 0, true, 1), [8, 7, 9])
  assert.deepEqual(await ids('%_', 0, true, -1), [7, 8, 9])
  assert.deepEqual(await ids('öztürk', 0, true, -1), [7, 8])
  assert.deepEqual(await ids('%_', 0, false, 0), [1, 5, 4, 6, 3])
})

test('year keyset cursor remains usable after the displayed anchor disappears', async t => {
  const { db, DBHelper } = fixture(t)
  db.exec('INSERT INTO local_articles(id,year) VALUES (1,2020),(2,2020),(3,2023),(4,0)')
  const [anchor] = await DBHelper.searchLibraryPage('', 0, false, null, 1, 1)
  assert.equal(anchor.id, 2)
  db.exec('DELETE FROM local_articles WHERE id=2; INSERT INTO local_articles(id,year) VALUES (5,2019)')
  const rest = await DBHelper.searchLibraryPage('', 0, false, anchor, 5, 1)
  assert.deepEqual(rest.map(x => x.id), [1, 3, 4])
})

test('year paging in Index keeps the right branch, caption, page boundary and latest sort selection', async t => {
  const { db, DBHelper } = fixture(t)
  const Page = load('class Page {' + methods('async loadLocalArticles(', 'loadMoreLocalArticles(') + '}', {
    DBHelper, hilog, DOMAIN: 0, TAG: '', LocalArticle: class {}, LOCAL_ARTICLE_PAGE_SIZE: 2, $r: x => x
  }, 'Page')
  db.exec(`INSERT INTO local_articles(id,title,year,dateAdded,deletedAt) VALUES
    (1,'A',2019,54,0),(2,'B',2022,80,0),(3,'AA',2022,30,0),(4,'X',0,21,0),(5,'A',2023,23,0),
    (6,'A',2006,52,60),(7,'A',2025,91,32);
    INSERT INTO collection_articles VALUES (12,1),(12,3),(12,2),(12,5)`)
  DBHelper.queryCollectionById = async id => ({ name: 'Category ' + id })
  const page = Object.assign(new Page(), {
    localSearchQuery: '', localYearOrder: -1, localLoadToken: 0, localArticles: [],
    activeTabType: 'collection', activeTabId: 'col_12',
    getCurrentCollectionId() { return this.activeTabType === 'collection' ? 12 : 0 }
  })
  const ids = () => page.localArticles.map(x => x.id)
  await page.loadLocalArticles()
  assert.equal(page.localFeedTitle, 'Category 12')
  assert.deepEqual(ids(), [5, 3])
  assert.equal(page.localHasMore, true)
  await page.loadLocalArticles(false)
  assert.deepEqual(ids(), [5, 3, 2, 1])
  assert.equal(page.localHasMore, false)
  page.localSearchQuery = 'a'
  page.localYearOrder = 1
  await page.loadLocalArticles()
  await page.loadLocalArticles(false)
  assert.deepEqual(ids(), [1, 3, 5])

  Object.assign(page, { activeTabType: 'library', activeTabId: 'col_unfiled', localSearchQuery: '' })
  await page.loadLocalArticles()
  assert.deepEqual(ids(), [4])
  assert.equal(page.localFeedTitle, 'app.string.nav_unfiled')
  page.activeTabId = 'col_trash'
  await page.loadLocalArticles()
  assert.deepEqual(ids(), [6, 7])
  assert.equal(page.localFeedTitle, 'app.string.nav_trash')
  page.activeTabId = 'library'
  await page.loadLocalArticles()
  assert.deepEqual(ids(), [1, 3])
  assert.equal(page.localFeedTitle, 'app.string.nav_my_library')

  const gate = Promise.withResolvers()
  const search = DBHelper.searchLibraryPage
  DBHelper.searchLibraryPage = async (...args) => {
    const rows = await search(...args)
    if (args[3] !== null) await gate.promise
    return rows
  }
  const stale = page.loadLocalArticles(false)
  page.localYearOrder = -1
  await page.loadLocalArticles()
  gate.resolve()
  await stale
  assert.deepEqual(ids(), [5, 3])
  assert.equal(page.localLoadingMore, false)
  page.localYearOrder = 0
  await page.loadLocalArticles()
  assert.deepEqual(ids(), [2, 1])
  DBHelper.queryRecentLocalArticles = async n => [{ id: n }]
  DBHelper.queryRecentlyReadArticles = async n => [{ id: n + 1 }]
  page.localYearOrder = 1
  for (const [id, expected] of [['col_recent', 50], ['col_reading', 51]]) {
    page.activeTabId = id
    await page.loadLocalArticles()
    assert.deepEqual(ids(), [expected])
    assert.equal(page.localHasMore, false)
  }
})
