'use strict'
// Run with node --test tools/regression/import-collections.cjs
const { test } = require('node:test')
const assert = require('node:assert/strict')
const { readFileSync } = require('node:fs')
const { join } = require('node:path')
const { stripTypeScriptTypes } = require('node:module')

const source = readFileSync(join(__dirname, '../../entry/src/main/ets/model/ImportCollectionIndex.ets'), 'utf8')
const Index = Function(stripTypeScriptTypes(source.replace(/^import .*$/gm, '').replace(/^export /gm, '')) +
  '\nreturn ImportCollectionIndex')()
const item = (id, name, parentId = 0) => Object.freeze({ id, name, parentId })
const ids = rows => rows.map(row => row.id)
const tree = () => new Index([
  item(13, 'Papers', 12), item(12, 'Neural Nets', 10), item(10, '机器学习'),
  item(21, 'Papers', 20), item(11, 'Algorithms', 10), item(20, 'Biology')
])

test('import picker respects sibling order even when children arrive before parents', () => {
  const index = tree()
  assert.deepEqual(ids(index.visible([], '')), [10, 20])
  assert.deepEqual(ids(index.visible([10, 20], '   ')), [10, 12, 11, 20, 21])
  assert.deepEqual(ids(index.visible([12], '')), [10, 20])
  assert.equal(index.get(10).hasChildren, true)
  assert.equal(index.get(13).hasChildren, false)
  assert.equal(index.get(13).depth, 2)
  assert.equal(index.get(13).path, '机器学习 / Neural Nets / Papers')
})

test('import picker searches collapsed paths by multiple literal terms without changing expansion', () => {
  const index = tree()
  const open = Object.freeze([20])
  assert.deepEqual(ids(index.visible(open, '  PAPers  ')), [13, 21])
  assert.deepEqual(ids(index.visible(open, '  nets\t  机器  paPers  ')), [13])
  assert.deepEqual(ids(index.visible(open, 'Papers Neural Biology')), [])
  assert.deepEqual(ids(index.visible(open, '.*')), [])
  assert.deepEqual(ids(index.visible(open, '')), [10, 20, 21])
})

test('import picker reveals all ancestors and preserves unrelated branches', () => {
  const index = tree()
  const open = Object.freeze([20])
  const revealed = index.reveal(open, 13)
  assert.deepEqual(revealed, [20, 10, 12])
  assert.deepEqual(index.reveal(revealed, 13), revealed)
  assert.deepEqual(ids(index.visible(revealed, '')), [10, 12, 13, 11, 20, 21])
  assert.deepEqual(index.reveal(open, 10), [20])
  assert.deepEqual(index.reveal(open, 999), [20])
})

test('import picker keeps three valid distinct recents and prefers the current collection', () => {
  const index = tree()
  const history = Object.freeze([99, 21, 21, 0, 13, 10, 11])
  assert.deepEqual(ids(index.recent(history)), [21, 13, 10])
  assert.equal(index.preferred(12, history), 12)
  assert.equal(index.preferred(99, history), 21)
  assert.equal(index.preferred(0, [99, -1]), 0)
  assert.equal(index.get(99), undefined)
})

test('import picker handles an empty library and stale IDs', () => {
  const index = new Index([])
  assert.deepEqual(index.visible([7], 'books'), [])
  assert.deepEqual(index.recent([10, 20]), [])
  assert.equal(index.preferred(10, [20]), 0)
})

test('import picker can reach every orphan and cycle member without duplicating rows', () => {
  const index = new Index([
    item(4, 'Leaf', 1), item(1, 'First', 2), item(2, 'Second', 1),
    item(3, 'Self', 3), item(5, 'Child', 6), item(6, 'Orphan', 999),
    item(5, 'Duplicate ID'), item(0, 'Invalid')
  ])
  const all = [1, 2, 3, 4, 5, 6]
  assert.deepEqual(ids(index.visible(all, '')).sort(), all)
  assert.equal(index.get(5).path, 'Orphan / Child')
  assert.equal(index.get(3).hasChildren, false)
  for (const id of all) {
    assert.ok(ids(index.visible(index.reveal([], id), '')).includes(id))
  }
})

test('import picker traverses a deeply nested branch iteratively', () => {
  const count = 12000
  const index = new Index(Array.from({ length: count }, (_, i) => item(count - i, 'n', count - i - 1)))
  assert.equal(index.get(count).depth, count - 1)
  const visible = index.visible(index.reveal([], count), '')
  assert.equal(visible.length, count)
  assert.equal(visible.at(-1).id, count)
})

const ets = path => readFileSync(join(__dirname, '../../entry/src/main/ets', path + '.ets'), 'utf8')
function compile(text, name, env = {}) {
  return Function(...Object.keys(env), stripTypeScriptTypes(
    text.replace(/^import .*$/gm, '').replace(/^export /gm, '')) + '\nreturn ' + name)(...Object.values(env))
}
const hilog = { warn() {}, error() {} }
function prefs(initial) {
  const p = compile(ets('utils/PreferencesUtil'), 'PreferencesUtil', { hilog })
  const values = new Map([['recentImportCollections', initial]])
  p.prefs = {
    getSync: (k, fallback) => values.get(k) ?? fallback,
    putSync: (k, v) => values.set(k, v),
    flush: async () => {}
  }
  return p
}

test('recent import history handles damaged preferences and keeps three unique successful IDs', () => {
  for (const raw of ['invalid', '{}', 'null', '[true,[],{},-1,0,1.5,"bad"]']) {
    assert.deepEqual(prefs(raw).getRecentImportCollections(), [])
  }
  const p = prefs()
  for (const id of [1, 2, 3, 1, 4, 0, -1, NaN]) p.rememberImportCollection(id)
  assert.deepEqual(p.getRecentImportCollections(), [4, 1, 3])
})

function dialogFixture(current = 0, recent = [], rows = [
  item(1, 'Study'), item(2, 'A', 1), item(3, 'Journal', 2), item(4, 'B'), item(5, 'Journal', 4)
]) {
  const source = ets('components/SmartImportDialog')
  const excerpt = (from, to) => {
    const start = source.indexOf(from)
    const end = source.indexOf(to, start)
    assert.ok(start >= 0 && end > start)
    return source.slice(start, end)
  }
  const history = prefs(JSON.stringify(recent.map(String)))
  const inserts = [], moves = [], frames = [], imported = [], linked = []
  const db = {
    queryAllCollections: async () => rows,
    queryCollectionsByParentId: async parent => rows.filter(r => r.parentId === parent)
      .map((r, i) => ({ ...r, sortOrder: i + 7 })),
    insertCollection: async (...args) => { inserts.push(args); return 100 },
    addArticleToCollection: async (article, category) => { linked.push([article, category]) },
    finishImportLink() {}
  }
  const sync = { syncLibraryStructure: async () => true }
  const scroller = {
    offset: 0,
    currentOffset: () => ({ yOffset: scroller.offset }),
    scrollTo: ({ yOffset }) => moves.push(['offset', yOffset]),
    scrollToIndex: index => moves.push(['index', index])
  }
  const Dialog = compile(excerpt('class CollectionScrollFrame', '@CustomDialog') +
    'class Dialog {\n' + excerpt('  aboutToDisappear()', '  private onPdfStatusChanged(') +
    excerpt('  private async loadCollections(', '  private getDoneStatusText(') + '}', 'Dialog', {
      Collection: compile(ets('model/Collection'), 'Collection'), FrameCallback: class {},
      ScrollAlign: { CENTER: 0 }, ImportCollectionIndex: Index,
      AppStorage: { get: key => key === 'smartImportCollectionId' ? current : {} },
      DBHelper: db, PreferencesUtil: history, StorageService: sync,
      $r: key => key, hilog, DOMAIN: 0, TAG: 'dialog'
    })
  const d = Object.assign(new Dialog(), {
    listScroller: scroller, pendingBibtexItems: [], localDataVersion: 0, parentId: 0,
    scrollGeneration: 0, searchText: '', selectedCollectionId: 0, searchOffset: 0, searchSelection: 0,
    importResult: { articleId: 33, article: { doi: '' } }, importState: 'preview',
    getUIContext: () => ({ postFrameCallback: frame => frames.push(frame) }),
    onImported: id => imported.push(id), controller: { close() {} },
    rollbackConfirmationChanges: async () => { linked.pop() }
  })
  const render = () => frames.splice(0).forEach(frame => frame.onIdle(1))
  return { d, history, db, sync, moves, inserts, scroller, render, imported, linked }
}

test('dialog opens the current branch, falls back to valid history and never chooses an arbitrary row', async () => {
  for (const [current, history, expected] of [[3, [5], 3], [99, [100, 5], 5], [0, [100], 0]]) {
    const { d, imported } = dialogFixture(current, history)
    await d.loadCollections()
    assert.equal(d.selectedCollectionId, expected)
    assert.equal(d.recentRows.length, expected ? 1 : 0)
    if (expected) assert.equal(d.visibleRows[d.selectionIndex() - 1].id, expected)
    else await d.confirmImport()
    assert.deepEqual(imported, [])
  }
})

test('canceling creation restores search, expansion, selection and both scroll offsets', async () => {
  const { d, scroller, moves, render } = dialogFixture(1)
  await d.loadCollections()
  d.toggleCollection(4)
  scroller.offset = 85
  d.searchCollections('Journal')
  scroller.offset = 24
  d.beginCreation()
  d.searchCollections('Study')
  d.chooseCollection(2)
  assert.equal(d.activeId(), 2)
  d.cancelCreation()
  render()
  assert.equal(d.activeId(), 1)
  assert.deepEqual(d.expandedIds, [4])
  assert.deepEqual(ids(d.visibleRows), [3, 5])
  assert.deepEqual(moves, [['offset', 24]])
  d.searchCollections('')
  render()
  assert.deepEqual(moves.at(-1), ['offset', 85])
})

test('same-named recent categories show their paths and picking one reveals it without importing', async () => {
  const { d, imported, moves, render } = dialogFixture(1, [5, 3, 2])
  await d.loadCollections()
  assert.deepEqual(d.recentRows.map(row => d.recentLabel(row)), ['B / Journal', 'Study / A / Journal', 'A'])
  d.chooseCollection(3)
  d.locateSelection()
  render()
  assert.deepEqual(moves, [['index', 3]])
  assert.deepEqual(imported, [])
})

test('selecting a search hit opens its ancestors on clear and ignores expired scroll callbacks', async () => {
  const { d, moves, render } = dialogFixture(0, [5])
  await d.loadCollections()
  d.searchCollections('Journal')
  d.chooseCollection(3)
  d.searchCollections('')
  render()
  assert.deepEqual(ids(d.visibleRows), [1, 2, 3, 4, 5])
  assert.deepEqual(moves, [['index', 3]])
  d.searchCollections('missing')
  d.aboutToDisappear()
  render()
  assert.equal(moves.length, 1)
})

test('nested creation appends once and only explicit confirmation updates recent categories', async () => {
  const { d, inserts, linked, history, imported, moves, render } = dialogFixture(4, [5])
  await d.loadCollections()
  d.beginCreation()
  d.chooseCollection(2)
  d.newCollectionName = '  Review  '
  await Promise.all([d.createAndSelectCollection(), d.createAndSelectCollection(), d.confirmImport()])
  render()
  assert.deepEqual(inserts, [['Review', 2, 8]])
  assert.equal(d.activeId(), 100)
  assert.equal(d.collectionIndex.get(100).path, 'Study / A / Review')
  assert.equal(d.visibleRows[moves.at(-1)[1] - 1].id, 100)
  assert.deepEqual(imported, [])
  assert.deepEqual(linked, [])
  assert.deepEqual(history.getRecentImportCollections(), [5])
  await Promise.all([d.confirmImport(), d.confirmImport()])
  assert.deepEqual(linked, [[33, 100]])
  assert.deepEqual(imported, [33])
  assert.deepEqual(history.getRecentImportCollections(), [100, 5])
})

test('empty library supports retry, root creation and a committed category after sync failure', async () => {
  const { d, db, inserts, sync, history } = dialogFixture(0, [], [])
  const query = db.queryAllCollections
  db.queryAllCollections = async () => { throw Error('offline') }
  await d.loadCollections()
  assert.equal(d.loadFailed, true)
  db.queryAllCollections = query
  await d.loadCollections()
  assert.equal(d.loadFailed, false)
  assert.equal(d.showNewCollectionInput, true)
  d.newCollectionName = '   '
  await d.createAndSelectCollection()
  assert.deepEqual(inserts, [])
  d.newCollectionName = 'Topic'
  const insert = db.insertCollection
  db.insertCollection = async () => { throw Error('write failed') }
  await d.createAndSelectCollection()
  assert.equal(d.showNewCollectionInput, true)
  assert.equal(d.newCollectionName, 'Topic')
  db.insertCollection = insert
  sync.syncLibraryStructure = async () => { throw Error('sync failed') }
  await d.createAndSelectCollection()
  await d.createAndSelectCollection()
  assert.deepEqual(inserts, [['Topic', 0, 0]])
  assert.equal(d.showNewCollectionInput, false)
  assert.equal(d.activeId(), 100)
  assert.equal(d.categoryError, 'app.string.msg_category_saved_sync_failed')
  assert.deepEqual(history.getRecentImportCollections(), [])
})

test('failed publication preserves history while a preference error cannot undo successful publication', async () => {
  const { d, history, sync, linked, imported } = dialogFixture(3, [5])
  await d.loadCollections()
  sync.syncLibraryStructure = async () => false
  await d.confirmImport()
  assert.deepEqual(linked, [])
  assert.deepEqual(imported, [])
  assert.deepEqual(history.getRecentImportCollections(), [5])
  history.rememberImportCollection = () => { throw Error('unavailable') }
  sync.syncLibraryStructure = async () => true
  await d.confirmImport()
  assert.deepEqual(linked, [[33, 3]])
  assert.deepEqual(imported, [33])
})
