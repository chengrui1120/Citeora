'use strict'
// Native preference and ArkUI methods run with an in-memory platform adapter.
const { test } = require('node:test')
const assert = require('node:assert/strict')
const { stripTypeScriptTypes } = require('node:module')
const fs = require('node:fs')
const path = require('node:path')
const read = name => fs.readFileSync(path.join(__dirname, '../../entry/src/main/ets', name + '.ets'), 'utf8')
const load = (code, expr, env = {}) => Function(...Object.keys(env),
  stripTypeScriptTypes(code.replace(/^import .*$/gm, '').replace(/^export /gm, '')) +
  '\nreturn ' + expr)(...Object.values(env))
function part(text, from, to) {
  const start = text.indexOf(from), end = text.indexOf(to, start + from.length)
  assert.ok(start >= 0 && end > start, from)
  return text.slice(start, end)
}
const panel = read('components/SidebarOrderSettings')
const tree = read('components/CollectionTree')
const Layout = load(read('utils/LayoutMetrics'), 'LayoutMetrics')
const [site, lib, rss] = ['root_websites', 'root_library', 'root_subscriptions']
const initial = [site, lib, rss].join(',')
const Tree = load(read('model/TreeNode') + part(tree, 'const ROOT_MY_LIBRARY:', 'class CollectionUndo') +
  'class Tree {' + part(tree, '  private getCollectionNodes(', '  private rebuildCollectionIndex(') +
  part(tree, '  private getChildren(', '  private toggleExpand(') +
  part(tree, '  private buildVisibleNodes(', '  // ---- Drag-sort:') + '}', 'Tree', { $r: id => id })
const tick = () => new Promise(done => setImmediate(done))

async function setup(order, ui = new Layout(320, 680)) {
  const kv = new Map([['webDavPreferencesScoped', true], ['layout.sidebarOrder', order]])
  const store = {
    getSync: (k, fallback) => kv.get(k) ?? fallback,
    putSync: (k, v) => kv.set(k, v),
    hasSync: k => kv.has(k),
    flush: async () => {}
  }
  const changes = []
  const AppStorage = { setOrCreate(key, value) {
    if (key !== 'sidebarOrder') return
    changes.push(value)
    sidebar.sidebarOrder = value
    sidebar.rebuildVisibleNodes()
    editor.order = value
    editor.resetDrag()
  } }
  const Pref = load(read('utils/PreferencesUtil'), 'PreferencesUtil', {
    AppStorage, preferences: { getPreferences: () => store }, hilog: { error() {}, warn() {} }
  })
  const Editor = load('class Editor {' + part(panel, '  aboutToAppear()', '  @Builder') + '}', 'Editor', { PreferencesUtil: Pref })
  const editor = Object.assign(new Editor(), { ui, saving: false, error: false })
  editor.aboutToAppear()
  const sidebar = Object.assign(new Tree(), {
    websites: [{ id: 5, name: 'Site' }], feeds: [{ id: 6, title: 'Feed' }],
    expandedIdSet: new Set([site, lib, rss, 'col_8']),
    collectionsByParent: new Map([[0, [{ id: 8, name: 'A' }, { id: 11, name: 'B' }]], [8, [{ id: 10, name: 'C' }]]]),
    selectedId: 'col_10', isColNode: id => /^col_\d+$/.test(id),
    parseColId: id => Number(id.slice(4)), cancelDrag() {}
  })
  await Pref.init({})
  const ids = () => sidebar.cachedVisibleNodes.map(v => v.node.id)
  const roots = () => ids().filter(id => id.startsWith('root_'))
  return { Pref, kv, store, sidebar, editor, ids, roots, changes }
}

test('sidebar renders websites, library, subscriptions by default and recovers malformed preferences', async () => {
  for (const value of [undefined, null, 9, [rss, lib, site], '', [site, site, rss].join(','), initial + ',',
    initial.replace('library', 'unknown'), initial.replace('root_websites', 'root_websitesx')]) {
    const { Pref, roots, ids } = await setup(value)
    assert.equal(Pref.getSidebarOrder(), initial)
    assert.deepEqual(roots(), [site, lib, rss])
    assert.deepEqual(ids(), [site, 'site_5', lib, 'col_reading', 'col_recent', 'col_8', 'col_10', 'col_11',
      'col_unfiled', 'col_trash', rss, 'feed_6'])
  }
  assert.match(tree, /@StorageProp\('sidebarOrder'\) @Watch\('rebuildVisibleNodes'\)/)
  assert.match(panel, /@StorageProp\('sidebarOrder'\) @Watch\('resetDrag'\)/)
  assert.match(read('components/StorageSettingsDialog'), /SidebarOrderSettings\(\)/)
})

test('all six layouts survive restart and preserve subtrees, active selection and collapsed sections', async () => {
  for (const keys of [[site, lib, rss], [site, rss, lib], [lib, site, rss], [lib, rss, site], [rss, site, lib], [rss, lib, site]]) {
    const { Pref, kv, roots, sidebar } = await setup()
    assert.equal(await Pref.saveSidebarOrder(initial, keys.join(',')), true)
    assert.deepEqual(roots(), keys)
    assert.equal(sidebar.selectedId, 'col_10')
    const restored = await setup(kv.get('layout.sidebarOrder'))
    assert.deepEqual(restored.roots(), keys)
    restored.sidebar.expandedIdSet.delete(rss)
    restored.sidebar.rebuildVisibleNodes()
    assert.equal(restored.ids().includes('feed_6'), false)
    assert.equal(await restored.Pref.saveSidebarOrder(keys.join(','), initial), true)
    assert.equal(restored.ids().includes('feed_6'), false)
    assert.deepEqual(restored.roots(), [site, lib, rss])
    assert.equal(restored.sidebar.cachedVisibleNodes.find(v => v.node.id === 'col_10').depth, 2)
  }
})

for (const [width, height, pc] of [[320, 230, false], [390, 844, false], [820, 1024, false], [1440, 900, true], [760, 720, false]]) {
  test('drag preview, cancel, multi-row drop and arrows at ' + width + 'vp', async () => {
    const { editor, roots, changes } = await setup(undefined, new Layout(width, height, 0, 2, pc))
    const h = editor.rowHeight()
    assert.ok(h >= 44)
    editor.source = 2
    editor.drag(2, -h * 2)
    assert.deepEqual([0, 1, 2].map(i => editor.shift(i)), [h, h, -h * 2])
    assert.deepEqual(roots(), [site, lib, rss])
    editor.resetDrag()
    editor.drop(2, -h * 2)
    editor.move(0, -1)
    editor.move(2, 3)
    assert.equal(changes.length, 1)
    editor.source = 0
    editor.drop(0, h * 3)
    await tick()
    assert.deepEqual(roots(), [lib, rss, site])
    editor.move(2, 1)
    await tick()
    assert.deepEqual(roots(), [lib, site, rss])
    editor.move(0, 1)
    await tick()
    assert.deepEqual(roots(), [site, lib, rss])
    assert.equal(editor.error, false)
    editor.source = 2
    editor.aboutToDisappear()
    editor.drop(2, -h * 2)
    await tick()
    assert.deepEqual(roots(), [site, lib, rss])
  })
}

test('failed flush restores the previous preference, reports failure and permits retry', async () => {
  const { editor, Pref, store, roots } = await setup()
  const flush = store.flush
  store.flush = async () => { throw Error('disk full') }
  editor.move(0, 2)
  await tick()
  assert.equal(editor.error, true)
  assert.equal(Pref.getSidebarOrder(), initial)
  assert.deepEqual(roots(), [site, lib, rss])
  store.flush = flush
  editor.move(0, 2)
  await tick()
  assert.equal(editor.error, false)
  assert.deepEqual(roots(), [lib, rss, site])
})

test('a dropped initial write must not publish an unsaved sidebar order', async () => {
  const { editor, store, roots } = await setup()
  store.putSync = () => {}
  editor.move(2, 0)
  await tick()
  assert.equal(editor.error, true)
  assert.deepEqual(roots(), [site, lib, rss])
})

test('obsolete or concurrent editors cannot commit stale or malformed orders', async () => {
  const { Pref, editor, store, roots } = await setup()
  assert.equal(await Pref.saveSidebarOrder(initial, [lib, lib, site].join(',')), false)
  let finish
  store.flush = () => new Promise(resolve => { finish = resolve })
  editor.move(0, 2)
  assert.equal(await Pref.saveSidebarOrder(initial, [rss, lib, site].join(',')), false)
  assert.deepEqual(roots(), [site, lib, rss])
  editor.aboutToDisappear()
  finish()
  await tick()
  assert.deepEqual(roots(), [lib, rss, site])
  editor.aboutToAppear()
  assert.equal(editor.saving, false)
  assert.equal(await Pref.saveSidebarOrder(initial, [rss, lib, site].join(',')), false)
})
