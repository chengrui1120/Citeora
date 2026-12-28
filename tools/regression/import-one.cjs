'use strict'
// Exercise the real import publisher, marker read-back, PDF copy verification
// and synchronization queue against a private in-memory filesystem.
const {test} = require('node:test')
const assert = require('node:assert/strict')
const {readFileSync} = require('node:fs')
const {join} = require('node:path')
const {stripTypeScriptTypes} = require('node:module')
const source = readFileSync(join(__dirname, '../../entry/src/main/ets/services/StorageService.ets'), 'utf8')
  .replace(/^import \{[^}]*\} from [^\n]+/gm, '').replace(/^export /gm, '')
const load = Function('fs', 'DBHelper', 'LiteratureItem', 'PreferencesUtil', 'hilog',
  stripTypeScriptTypes(source) + '\nreturn StorageService')
const root = '/private', ctx = {filesDir: root}, pdf = 'a'.repeat(600)
const name = 'paper.pdf', key = 'ab12cd34', initial = 'item-00000005'
const path = root + '/Storage/' + key, tree = root + '/Citeora'
const marker = '/metadata.json'

function fixture() {
  const files = new Map([[root, null]]), errors = []
  const state = {full: 0, copies: 0, mode: 'sandbox', generation: 1, ids: [], retained: [],
    item: {id: 5, title: 'paper', filePath: ''}, rows: [], digests: []}
  function stat(p) {
    if (!files.has(p)) throw Object.assign(Error('missing ' + p), {code: 13900002})
    return {isDirectory: () => files.get(p) === null, isFile: () => typeof files.get(p) === 'string',
      size: files.get(p)?.length ?? 0, mtimeNs: 17, ctimeNs: 23, ino: 1}
  }
  function mkdir(p) {
    if (!files.has(p)) { mkdir(p.slice(0, p.lastIndexOf('/'))); files.set(p, null) }
  }
  function move(from, to) {
    stat(from)
    for (const [p, value] of [...files]) {
      if (p === from || p.startsWith(from + '/')) { files.set(to + p.slice(from.length), value); files.delete(p) }
    }
  }
  const fs = {OpenMode: {}, accessSync: p => files.has(p), statSync: stat, lstatSync: stat,
    mkdirSync: mkdir, rmdirSync: p => files.delete(p), listFileSync: p => [...files.keys()]
      .filter(n => n.startsWith(p + '/') && !n.slice(p.length + 1).includes('/')).map(n => n.slice(p.length + 1)),
    readTextSync: p => { stat(p); return files.get(p) }, openSync: fd => ({fd}), closeSync() {},
    writeSync: (p, v) => files.set(p, state.short || (state.mirrorBusy && p.startsWith(tree + '/')) ? v.slice(0, 4) : v),
    renameSync: move, moveFileSync: move, unlinkSync: p => files.delete(p),
    async copyFile(a, b) { state.copies++; files.set(b, files.get(a)); await state.copy?.() }}
  const single = rows => ids => {
    assert.deepEqual(ids, [5])
    return new Map([[5, rows()]])
  }
  const db = {
    migrationWriteGuard: () => { const g = state.generation; return () => state.generation === g },
    queryActiveLiteratureItemById: id => id === 5 ? state.item : null,
    protectedMigrationPaths: () => state.retained, queryAttachmentsByItemIds: single(() => state.rows),
    queryAllCollections: () => [{id: 1, parentId: 0, name: 'Lab'}, {id: 2, parentId: 1, name: 'Study'},
      {id: 3, parentId: 0, name: 'Extra'}],
    queryCollectionIdsByArticleIds: single(() => state.ids),
    queryTagsByArticleIds: single(() => [{name: 'tag'}]), queryNotesByArticleIds: single(() => [{text: 'note'}])
  }
  const log = {info() {}, warn: (...args) => errors.push(args.at(-1)), error: (...args) => errors.push(args.at(-1))}
  const S = load(fs, db, class {}, {getStorageMode: () => state.mode}, log)
  S.syncLibraryStructureOnce = async () => { state.full++; return true }
  S.mirrorDigest = async p => { state.digests.push(p); return files.get(p) }
  function attach() {
    mkdir(path)
    files.set(path + '/' + name, pdf)
    state.item.filePath = 'Storage/' + key + '/' + name
    state.rows = [{id: key, itemId: 5, isPrimary: true, fileSize: pdf.length, relativePath: state.item.filePath, fileName: name}]
  }
  return {S, state, files, attach, errors, mkdir, sync: () => S.syncImportedItem(ctx, 5)}
}

test('metadata, browser attachment and classification publish exactly one verified PDF', async () => {
  const {state, sync, files, errors, attach} = fixture()
  assert.ok(await sync(), errors.join())
  const first = tree + '/未分类/' + initial
  assert.equal(files.get(first + marker), files.get(root + '/Storage/' + initial + marker))
  attach()
  assert.ok(await sync(), errors.join())
  assert.equal(files.has(first), false)
  assert.equal(files.get(tree + '/未分类/' + key + '/' + name), pdf)
  state.ids = [2, 3]
  assert.ok(await sync(), errors.join())
  assert.equal(files.has(tree + '/未分类/' + key), false)
  const target = tree + '/Lab/Study/' + key
  assert.equal(files.get(target + '/' + name), pdf)
  assert.equal(files.get(target + marker), files.get(path + marker))
  const data = JSON.parse(files.get(target + marker))
  assert.deepEqual(data.collections.map(c => c.id), [2, 3])
  assert.equal(data.notes[0].text, 'note')
  assert.equal(data.tags[0].name, 'tag')
  assert.equal(data.attachment.id, key)
  assert.equal(files.has(tree + '/Extra/' + key), false)
  assert.equal(state.copies, 1)
  assert.equal(state.digests.length, 9)
  assert.equal(state.full, 0)
})

test('same-attachment reimport verifies the existing copy and updates both markers without recopying', async () => {
  const {state, sync, files, errors, attach} = fixture()
  attach()
  state.ids = [1]
  assert.ok(await sync(), errors.join())
  state.item.title = 'corrected'
  assert.ok(await sync(), errors.join())
  const target = tree + '/Lab/' + key
  assert.equal(files.get(target + marker), files.get(path + marker))
  assert.equal(JSON.parse(files.get(target + marker)).item.title, 'corrected')
  assert.equal(state.digests.length, 9)
  assert.equal(state.copies, 1)
  assert.equal(state.full, 0)
})

for (const reason of ['external', 'legacy', 'size', 'old tree', 'multiple', 'protected', 'writer']) {
  test('retain full recovery and publication paths for ' + reason, async () => {
    const {sync, state, attach, mkdir, errors} = fixture()
    attach()
    if (reason === 'external') state.mode = 'external'
    if (reason === 'legacy') state.item.filePath = 'old.pdf'
    if (reason === 'size') state.rows[0].fileSize++
    if (reason === 'old tree') mkdir(root + '/Collections')
    if (reason === 'multiple') state.rows.push({...state.rows[0], id: '12345678'})
    if (reason === 'protected') state.retained = [tree + '/未分类/' + key + '/legacy.pdf']
    if (reason === 'writer') state.copy = () => { state.generation++ }
    assert.ok(await sync(), errors.join())
    assert.equal(state.full, 1)
  })
}

for (const reason of ['different owner', 'unknown folder', 'link', 'changed bytes', 'new file', 'short marker', 'root']) {
  test('does not overwrite other content on ' + reason, async () => {
    const {S, sync, state, files, attach, mkdir, errors} = fixture()
    attach()
    const target = tree + '/未分类/' + key
    if (reason === 'different owner') files.set(path + marker, '{"item":{"id":77}}')
    if (reason === 'unknown folder') { mkdir(target); files.set(target + '/other', 'mine') }
    if (reason === 'link') files.set(tree, {link: '/elsewhere'})
    if (reason === 'short marker') state.short = true
    if (reason === 'root') state.copy = () => { S.locationRevision++ }
    if (reason === 'changed bytes' || reason === 'new file') {
      assert.ok(await sync(), errors.join())
      if (reason === 'changed bytes') files.set(target + '/' + name, 'b'.repeat(pdf.length))
      else files.set(target + '/other', 'mine')
      state.item.title = 'update'
    }
    const before = [...files]
    assert.equal(await sync(), false)
    for (const [k, v] of before) assert.equal(files.get(k), v)
    assert.equal(state.full, 0)
  })
}

test('parallel full and single publications wait for the active import and both execute', async () => {
  const {S, sync, state, attach} = fixture()
  attach()
  const gate = Promise.withResolvers(), started = Promise.withResolvers()
  state.copy = () => { started.resolve(); return gate.promise }
  const first = sync()
  await started.promise
  const full = S.syncLibraryStructure(ctx)
  const second = sync()
  assert.equal(state.full, 0)
  gate.resolve()
  assert.deepEqual(await Promise.all([first, full, second]), [true, true, true])
  assert.equal(state.full, 1)
  assert.equal(state.digests.length, 9)
})

test('a failed marker installation is retryable without recopying the PDF', async () => {
  const {sync, state, files, attach, errors} = fixture()
  attach()
  state.short = true
  assert.equal(await sync(), false)
  state.short = false
  assert.ok(await sync(), errors.join())
  const previous = files.get(path + marker)
  state.item.title = 'retry'
  state.mirrorBusy = true
  assert.equal(await sync(), false)
  assert.equal(files.get(path + marker), previous)
  state.mirrorBusy = false
  assert.ok(await sync(), errors.join())
  assert.equal(JSON.parse(files.get(path + marker)).item.title, 'retry')
  assert.equal(state.full, 0)
  assert.equal(state.copies, 1)
})

test('divergent markers and unowned old projections are left intact', async () => {
  const {sync, state, files, attach, mkdir} = fixture()
  attach()
  assert.ok(await sync())
  const mirror = tree + '/未分类/' + key + marker
  const original = files.get(mirror)
  const changed = original.replace('paper', 'manual edit')
  files.set(mirror, changed)
  assert.equal(await sync(), false)
  assert.equal(files.get(mirror), changed)
  files.set(mirror, original)
  mkdir(tree + '/Lab/' + key)
  files.set(tree + '/Lab/' + key + '/other', 'old')
  assert.equal(await sync(), false)
  assert.equal(files.get(tree + '/Lab/' + key + '/other'), 'old')
  assert.equal(state.full, 0)
})
