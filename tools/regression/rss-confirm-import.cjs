'use strict'
// Run the subscription detail and shared import picker against in-memory
// dialog, storage and network boundaries. Existing importer tests exercise
// real metadata matching, transaction guards and publication rollback.
const { test } = require('node:test')
const assert = require('node:assert/strict')
const { readFileSync } = require('node:fs')
const { join } = require('node:path')
const { stripTypeScriptTypes } = require('node:module')
const source = name => readFileSync(join(__dirname, '../../entry/src/main/ets', name + '.ets'), 'utf8')
const detailSource = source('components/ArticleDetail')
const pickerSource = source('components/SmartImportDialog')

function part(text, start, stop) {
  const a = text.indexOf(start), b = text.indexOf(stop, a + 1)
  assert.ok(a >= 0 && b > a, start)
  return text.slice(a, b)
}
function load(code, name, env = {}) {
  const clean = code.replace(/^import .*$/gm, '').replace(/^@Observed|^export /gm, '')
  return Function(...Object.keys(env), stripTypeScriptTypes(clean) + '\nreturn ' + name)(...Object.values(env))
}
const RssArticle = load(source('model/RssArticle'), 'RssArticle')
const ImportCollectionIndex = load(source('model/ImportCollectionIndex'), 'ImportCollectionIndex')
const tick = () => new Promise(resolve => setImmediate(resolve))
const noop = () => {}
const row = (id, name) => ({ id, name, parentId: 0 })

function fixture({ compact = false, doi = '10.1234/source', rows = [row(4, 'Methods')], recent = [] } = {}) {
  const log = { requested: [], linked: [], remembered: [], stored: [], local: [], visibility: [],
    saved: [], removed: [], messages: [], opened: [], closed: 0, published: 0, refreshed: 0 }
  const prefs = { smartImportDoi: 'queued', smartImportBrowserMetadata: 'leave intact',
    smartImportCollectionId: 4, localDataVersion: 0, abilityContext: {} }
  const db = {
    queryAllCollections: async () => rows,
    queryCollectionsByParentId: async () => [],
    insertCollection: async () => 9,
    rememberRssImport: async (source, owner) => log.remembered.push([source.id, source.link, owner]),
    insertLocalArticle: async (entry, fromRss, source) => { log.local.push([entry, fromRss, source.id]); return 70 },
    queryActiveLiteratureItemById: async () => null,
    addArticleToCollection: async (owner, category, touch, expectedDoi, link) => {
      log.linked.push([owner, category, touch, expectedDoi])
      link.linked = true
    },
    removeArticleFromCollection: async (owner, category) => log.removed.push([owner, category]),
    finishImportLink: noop
  }
  const storage = {
    syncImportedItem: async () => { log.published++; return true },
    syncLibraryStructure: async () => true
  }
  const service = {
    smartImportByDoi: async input => {
      log.requested.push(input)
      return { status: 'imported_with_pdf', articleId: 41, article: { doi: input, title: 'Fetched' }, hexId: '11223344' }
    },
    smartImport: async input => {
      log.requested.push(input)
      return { status: 'duplicate', articleId: 42, article: { doi: '10.1234/canonical' }, hexId: '' }
    },
    isCompositeDoi: value => value.includes(';')
  }
  class Result { articleId = 0; hexId = ''; status = ''; errorMessage = '' }
  class Controller {
    constructor(options) { this.o = options; this.p = options.builder; this.p.controller = this }
    open() { log.opened.push(this); this.p.aboutToAppear?.() }
    close() { log.closed++; this.p.aboutToDisappear?.(); this.o.onDidDisappear() }
    back() { this.o.onWillDismiss({ dismiss: () => this.close() }) }
  }
  const env = { ImportCollectionIndex, DBHelper: db, StorageService: storage, SmartImportService: service,
    SmartImportResult: Result, LocalArticle: class {}, Collection: class { sortOrder = 0 }, ReadStatus: { Unread: 0 },
    PreferencesUtil: { getRecentImportCollections: () => recent, rememberImportCollection: id => log.saved.push(id) },
    AppStorage: { get: k => prefs[k], setOrCreate: (k, v) => { prefs[k] = v; log.stored.push(k) } },
    DialogAlignment: { Bottom: 'bottom', Center: 'center' }, CustomDialogController: Controller,
    AddToCollectionsDialog: props => props, I18nUtil: { getString: (_, key) => key }, $r: id => ({ id }),
    FrameCallback: class {}, hilog: { error: noop, warn: noop }, DOMAIN: 0, TAG: 'test' }
  const pickerPart = (start, stop) => part(pickerSource, start, stop)
  const Picker = load(pickerPart('class CollectionScrollFrame', '@CustomDialog') +
    'class Picker {\n' + pickerPart('  aboutToAppear()', '  build()') +
    pickerPart('  private cancelPending(', '  private async startBibtexImport(') +
    pickerPart('  private async rollbackConfirmationChanges(', '  private getDoneStatusText(') + '}', 'Picker', env)
  env.SmartImportDialog = props => Object.assign(new Picker(), props, {
    website: null, bibtexCollectionId: -1, importResult: new Result(), batchRecords: [], pendingBibtexItems: [],
    isConfirming: false, fileRequest: 0, searchText: '', scrollGeneration: 0, parentId: 0, zh: true,
    localDataVersion: 0, listScroller: { currentOffset: () => ({ yOffset: 0 }) },
    getUIContext: () => ({ postFrameCallback: noop })
  })
  const Detail = load('class ArticleDetail {' + part(detailSource, '  aboutToAppear()', '  build()') + '}',
    'ArticleDetail', env)
  const article = Object.assign(RssArticle.of(12, 'Paper', 'Author', '2026-01-10', 'https://test/paper', 'test'),
    { id: 20, doi, dateAdded: 175 })
  const view = Object.assign(new Detail(), { article, libraryCheck: 0, ui: { compactWindow: compact },
    onClassification: open => log.visibility.push(open), onImported: () => { log.refreshed++ },
    showToast: text => log.messages.push(text), inLibrary: false, importing: false, zh: true })
  const open = async () => { view.openImport(); await tick(); return log.opened.at(-1).p }
  return { log, prefs, view, article, db, storage, service, Controller, open }
}

test('RSS add opens the shared picker only. Filed articles retain the collection editor', () => {
  const body = detailSource.slice(detailSource.indexOf('  build()'))
  assert.match(body, /if \(this\.inLibrary\) this\.openClassification\(\)\s+else this\.openImport\(\)/)
  assert.doesNotMatch(body, /this\.addToLibrary\(|onFavorite|onToggleRead|标为[已未]读/)
  assert.match(detailSource, /builder: SmartImportDialog\(\{\s+rss: request/)
  assert.match(pickerSource, /确认入库/)
  const { view, log } = fixture()
  Object.assign(view, { inLibrary: true, libraryId: 8 })
  view.openClassification()
  assert.equal(log.opened[0].p.articleId, 8)
  log.opened[0].close()
  assert.deepEqual(log.visibility, [true, false])
  assert.deepEqual(log.requested, [])
})

for (const compact of [true, false]) test('RSS preview and cancel are read-only, compact=' + compact, async () => {
  const { view, prefs, log, open } = fixture({ compact })
  const p = await open()
  assert.equal(log.opened[0].o.alignment, compact ? 'bottom' : 'center')
  view.openImport()
  assert.equal(log.opened.length, 1)
  assert.equal(p.importState, 'preview')
  assert.equal(p.previewArticle.title, 'Paper')
  assert.equal(p.previewArticle.author, 'Author')
  assert.equal(p.selectedCollectionId, 0)
  p.chooseCollection(4)
  p.backFromPicker()
  await p.confirmImport() // a queued late click cannot publish a cancelled dialog
  assert.equal(prefs.smartImportDoi, 'queued')
  assert.equal(prefs.smartImportBrowserMetadata, 'leave intact')
  assert.equal(prefs.smartImportCollectionId, 4)
  for (const key of ['requested', 'linked', 'remembered', 'stored', 'local', 'saved']) assert.deepEqual(log[key], [])
  assert.deepEqual(log.visibility, [true, false])
  assert.equal(log.refreshed, 0)
  await open()
  log.opened.at(-1).back()
  assert.deepEqual(log.visibility, [true, false, true, false])
})

test('confirmation pins original source and destination, ignores repeated submits and dismissals while busy', async () => {
  const { log, article, service, view, open } = fixture({ recent: [4] })
  let finish
  service.smartImportByDoi = input => new Promise(resolve => { log.requested.push(input); finish = resolve })
  const p = await open()
  assert.equal(p.selectedCollectionId, 4)
  assert.equal(p.selectionIndex(), 2) // Unfiled and Recent precede the collection tree.
  article.doi = '10.1234/changed'
  article.title = 'Different article'
  const task = p.confirmImport()
  p.chooseCollection(0)
  await p.confirmImport()
  log.opened[0].back()
  assert.equal(log.closed, 0)
  assert.deepEqual(log.requested, ['10.1234/source'])
  finish({ status: 'imported_no_pdf', articleId: 8, article: { doi: '10.1234/source' }, hexId: '' })
  await task
  assert.equal(view.inLibrary, false)
  assert.deepEqual(log.linked, [[8, 4, true, '10.1234/source']])
  assert.deepEqual(log.saved, [4])
  assert.deepEqual(log.visibility, [true, false])
  assert.equal(log.refreshed, 1)
  assert.equal(log.closed, 1)
})

test('a duplicate URL retains the RSS association and only retries category publication after rollback', async () => {
  const { log, open, storage, view } = fixture({ doi: '' })
  const p = await open()
  p.chooseCollection(4)
  storage.syncImportedItem = async () => false
  await p.confirmImport()
  assert.equal(p.hasCategoryError, true)
  assert.deepEqual(log.removed, [[42, 4]])
  assert.deepEqual(log.saved, [])
  assert.equal(log.closed, 0)
  storage.syncImportedItem = async () => true
  await p.confirmImport()
  assert.deepEqual(log.requested, ['https://test/paper'])
  assert.deepEqual(log.remembered, [[20, 'https://test/paper', 42]])
  assert.deepEqual(log.linked, Array(2).fill([42, 4, true, '10.1234/canonical']))
  assert.deepEqual(log.saved, [4])
  assert.equal(view.inLibrary, true)
  assert.equal(view.libraryId, 42)
  assert.equal(log.refreshed, 1)
  assert.equal(log.closed, 1)
})

test('no collections, offline metadata fallback and an explicit Unfiled confirmation', async () => {
  const { log, open, service, article } = fixture({ rows: [], doi: '' })
  article.link = ' '
  article.pdfLink = 'https://test/source.pdf'
  service.smartImport = async input => { log.requested.push(input); throw Error('offline') }
  const p = await open()
  assert.equal(p.showNewCollectionInput, false)
  await p.confirmImport()
  assert.deepEqual(log.requested, [article.pdfLink])
  assert.equal(log.local.length, 1)
  assert.equal(log.local[0][0].title, article.title)
  assert.equal(log.local[0][0].link, article.pdfLink)
  assert.equal(log.local[0][1], true)
  assert.equal(log.remembered[0][2], 70)
  assert.deepEqual(log.linked, [])
  assert.deepEqual(log.saved, [])
  assert.equal(log.published, 1)
  assert.equal(log.closed, 1)
})

test('creating a destination does not import until the user confirms it', async () => {
  const { log, open } = fixture({ rows: [] })
  const p = await open()
  let frames = 0
  p.getUIContext = () => ({ postFrameCallback: () => { frames++ } })
  p.beginCreation()
  assert.equal(frames, 0, 'the first collection form has no list to scroll')
  p.newCollectionName = 'Group'
  await p.createAndSelectCollection()
  assert.equal(p.selectedCollectionId, 9)
  assert.deepEqual(log.requested, [])
  await p.confirmImport()
  assert.deepEqual(log.linked, [[41, 9, true, '10.1234/source']])
  assert.deepEqual(log.saved, [9])
})

test('a rejected DOI never creates an empty record or a category link', async () => {
  const { log, open, service } = fixture({ doi: '10.1234/first;10.1234/second' })
  service.smartImportByDoi = async () => ({ status: 'error', articleId: 0, errorMessage: 'invalid DOI' })
  const p = await open()
  p.chooseCollection(4)
  await p.confirmImport()
  assert.equal(p.hasCategoryError, true)
  assert.equal(p.categoryError, 'invalid DOI')
  assert.equal(p.isConfirming, false)
  assert.deepEqual(log.local, [])
  assert.deepEqual(log.linked, [])
  assert.equal(log.closed, 0)
})

test('opening failures and panel teardown restore article visibility once', async () => {
  const { view, log, open, Controller } = fixture()
  const previous = Controller.prototype.open
  Controller.prototype.open = () => { throw Error('disposed') }
  view.openImport()
  assert.deepEqual(log.visibility, [true, false])
  Controller.prototype.open = previous
  await open()
  view.aboutToDisappear()
  log.opened[0].o.onDidDisappear()
  assert.deepEqual(log.visibility, [true, false, true, false])
  assert.deepEqual(log.requested, [])
})
