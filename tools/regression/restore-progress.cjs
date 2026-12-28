'use strict'
// node --test tools/regression/restore-progress.cjs
const {test} = require('node:test')
const assert = require('node:assert/strict')
const {readFileSync} = require('node:fs')
const {join} = require('node:path')
const {stripTypeScriptTypes} = require('node:module')
const read = file => readFileSync(join(__dirname, '../../entry/src/main', file), 'utf8')
const src = file => read('ets/' + file + '.ets').replace(/^import \{[^}]*\} from [^\n]+/gm, '').replace(/^export /gm, '')
function load(body, env, result) {
  return Function(...Object.keys(env), stripTypeScriptTypes(body) + '\nreturn ' + result)(...Object.values(env))
}
function component(name, methods, env) {
  const source = src('components/' + name)
  const parts = methods.split(' ').map(key => {
    const start = source.search(new RegExp('^  (?:private )?(?:async )?' + key + '\\(', 'm'))
    assert.ok(start >= 0, key)
    return source.slice(start, source.indexOf('\n  }', start) + 4)
  })
  return load('class Panel {\n' + parts.join('\n') + '\n}', env, 'new Panel()')
}
const strings = language => new Map(JSON.parse(read('resources/' + language + '/element/string.json')).string
  .map(r => [r.name, r.value]))
const zh = strings('zh_CN')
const $r = key => ({id: key.split('.').pop()})
const I18nUtil = {format: (_, id, ...args) => args.reduce((text, arg) => text.replace('%s', arg), zh.get(id))}
function fixture() {
  const state = new Map(), history = [], timers = new Set()
  const AppStorage = {get: key => state.get(key), setOrCreate(key, value) {
    state.set(key, value)
    if (key === 'transferSnapshot') history.push(value)
  }}
  const env = {AppStorage, $r, I18nUtil, LibraryTransferService: {clearImportProgress(){}},
    CloudSyncService: {withLibraryTransfer: (_, work) => work()},
    setInterval: cb => {timers.add(cb); return cb}, clearInterval: cb => timers.delete(cb)}
  Object.assign(env, load(src('services/LibraryTransferTask'), env, '{LibraryTransferTask, TransferSnapshot}'))
  return {env, state, history, timers, task: env.LibraryTransferTask}
}
function checkingPanel(env, history) {
  const ui = component('BackupCenter', 't locked verify trackCheck aboutToDisappear', {
    ...env, LibraryBackupPreview: class {}, PreferencesUtil: {rememberBackup(){}, recentBackups: () => []}
  })
  Object.assign(ui, {request: 0, checkClock: -1, tasks: [], zh: true, getUIContext: () => ({getHostContext: () => ({})})})
  // Simulate ArkUI's @Watch dispatch and retain each rendered value object.
  Object.defineProperty(ui, 'checking', {get(){return this.active}, set(value){this.active = value; this.trackCheck()}})
  Object.defineProperty(ui, 'checkTask', {set(value){history.push(value)}})
  return ui
}
for (const schema of [1, 2]) {
  test('real preview reports copy, checksum, unpack and counted rows without publishing a restore, v' + schema, async () => {
    const {env, history, state, timers, task} = fixture()
    const rows = ['first', 'second'].map(title => ({item: {title}, attachments: []}))
    const header = {kind: 'citeora-library', schemaVersion: schema, itemCount: 0}
    const service = load(src('services/LibraryTransferService'), {
      ServiceMsg: {format: key => key},
      util: {generateRandomUUID: () => 'preview'}, fs: {stat: async () => ({size: 8192})},
      zlib: {decompressFile: async () => {}},
      StorageService: {sha256File: async (...args) => {args.at(-1)(2048, 8192); return 'reviewed'}}
    }, 'LibraryTransferService')
    Object.assign(service, {
      ensureDirectory: async () => {}, removeCreatedTree: async () => {},
      findArchivePackageRoot: async () => 'root',
      copyFileContents: async (_, dest, report, step) => report(step, undefined, undefined, undefined, undefined, 4096, 8192),
      fileExists: async path => schema === 2 && path.endsWith('.jsonl'),
      readMetadataText: async () => JSON.stringify({...header, collections: [], items: rows}),
      readJsonlRecords: async (_, visit) => {
        const lines = [{...header, recordType: 'header'}, ...rows.map(item => ({recordType:'item', item})),
          {recordType:'end', itemCount: 2, attachmentCount: 3}]
        for (const [i, row] of lines.entries()) await visit(JSON.stringify(row), i + 1)
      },
      inspectBackupItem: async (_, preview) => {preview.items++; preview.attachments += preview.items}
    })
    env.LibraryTransferService = service
    const ui = checkingPanel(env, history)
    await ui.verify('file.citeora')
    assert.ok(ui.preview.valid, ui.message)
    assert.deepEqual(history.map(s => [s.step, task.percent(s)]),
      [[0,-1],[0,50],[1,-1],[1,25],[1,-1],[2,0],[2,50],[2,-1],[3,-1]])
    assert.equal(task.counts(history[1], {}), '4.0 KiB / 8.0 KiB')
    assert.equal(history[4].bytes, 0)
    assert.equal(history[6].current, 'first')
    assert.equal(task.counts(history.at(-1), {}), '文献 2 / 2 · 附件 3')
    assert.equal(ui.checking, false)
    assert.equal(timers.size, 0)
    assert.equal(state.size, 0)
  })
}
test('closing a preview releases the clock and suppresses late callbacks', async () => {
  const {env, history, timers} = fixture()
  let report, resolve
  env.LibraryTransferService = {previewLibraryFile: (_, ctx, cb) => {report = cb; return new Promise(r => resolve = r)}}
  const ui = checkingPanel(env, history)
  const pending = ui.verify('sample')
  assert.equal(timers.size, 1)
  for (const tick of timers) tick()
  assert.ok(ui.now >= history[0].started)
  ui.aboutToDisappear()
  assert.equal(timers.size, 0)
  report(2, 6, 3, 10, 'late')
  resolve({valid: true, sha256: 'late'})
  await pending
  assert.equal(history.length, 1)
  assert.ok(!ui.preview.valid)
})
test('settings restore binds the chosen digest and shows live progress, not 100% until commit', async () => {
  const {env, history, state, task} = fixture()
  let received
  env.LibraryTransferService.importLibraryFile = async (...args) => {
    received = args
    const progress = args[8]
    progress(2, 0, 0)
    progress(2, 0, 0, 320)
    progress(2, 160, 171, 320, 'live')
    progress(2, 320, 341, 320)
    progress(3, 320, 341, 320)
    return {success: true, imported: 319, merged: 1, attachments: 341, preservedLegacyPdfs: 8,
      missingAttachments: 0, failed: 0, message: 'ok'}
  }
  const ui = component('StorageSettingsDialog', 'restoreBackup', env)
  ui.getUIContext = () => ({getHostContext: () => ({})})
  await ui.restoreBackup('file.citeora', 'approved', 'fill')
  assert.equal(received[5], true)
  assert.deepEqual(received.slice(10), ['approved', '', 'fill'])
  assert.deepEqual(history.map(s => task.percent(s)), [-1,-1,0,50,-1,-1,100])
  assert.equal(task.counts(history[3], {}), '文献 160 / 320 · 附件 171')
  assert.equal(history[3].current, 'live')
  assert.match(history.at(-1).result, /8 份 PDF/)
  assert.equal(history.at(-1).items, 319)
  assert.equal(history.at(-1).merged, 1)
  assert.equal(state.get('transferBusy'), false)
})
for (const kind of ['citeora', 'zotero', 'endnote']) {
  test(kind + ' rollback retains failed stage and never marks skipped work as complete', async () => {
    const {env, history, task} = fixture()
    await task.run(kind, 'archive', {}, async progress => {
      progress(2, 16, 5, -1, 'entry')
      progress(4)
      progress(3, 20, 6, 20)
      return {success: false, failed: 1, imported: 0, merged: 0, attachments: 0, message: 'rolled back'}
    })
    assert.equal(task.counts(history[1], {}), '文献 16 · 附件 5')
    assert.equal(history.length, 4)
    const pane = component('TransferTaskOverlay', 'titleText stepStatus stepDone', env)
    pane.task = history.at(-2)
    assert.equal(pane.titleText().id, 'transfer_ui_rollback')
    assert.equal(task.stage(pane.task).id, 'transfer_ui_rollback')
    assert.equal(task.counts(pane.task, {}), '')
    assert.equal(pane.stepStatus(2).id, 'transfer_ui_failure')
    pane.task = history.at(-1)
    assert.equal(pane.titleText().id, 'transfer_ui_fail')
    assert.equal(pane.task.result, 'rolled back')
    assert.equal(pane.stepStatus(3).id, 'transfer_ui_skipped')
    assert.ok(history.every(s => task.percent(s) === -1))
  })
}
test('every stage and count label resolves across supported locales', () => {
  const ids = [...src('services/LibraryTransferTask').matchAll(/app\.string\.(transfer_ui_\w+)/g)].map(m => m[1])
  for (const locale of ['base', 'en_US', 'zh_CN']) {
    const localized = strings(locale)
    for (const id of ids) {
      assert.ok(localized.get(id), locale + '.' + id)
      assert.equal(localized.get(id).split('%s').length, zh.get(id).split('%s').length)
    }
  }
})
