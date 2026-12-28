'use strict'
// node --test tools/regression/restore-device-ui.cjs
const {test} = require('node:test')
const assert = require('node:assert/strict')
const {readFileSync} = require('node:fs')
const {join} = require('node:path')

// Use the same ArkTS loader and transfer service adapters as the preflight tests.
const {component, fixture, src, load} = Function('require', '__dirname',
  readFileSync(join(__dirname, 'restore-progress.cjs'), 'utf8').split('function checkingPanel')[0] +
  '\nreturn {component,fixture,src,load}')(require, __dirname)

// Model ArkUI's by-value builder arguments. Bind each Stat once, then evaluate
// only the expression inside Text on later ticks and snapshot changes.
function bindStats(env, panel) {
  const source = src('components/TransferTaskOverlay')
  const body = source.slice(source.indexOf('  BodyContent()'))
  const first = body.slice(body.indexOf('        if (!this.task.rollingBack)'), body.indexOf('\n      }\n      .width'))
  const last = body.slice(body.indexOf('          if (this.task.kind !=='), body.indexOf('\n        }.width', body.indexOf('          if (this.task.kind !==')))
  const text = source.match(/Text\((value(?:\(\))?)\)\.fontSize/)[1]
  const adapter = load('class Adapter { Stat(label,value) { this.readers[label.id] = () => ' + text +
    ' }\n render() {\n' + first + '\nif (this.task.ended) {\n' + last + '\n} } }', env, 'new Adapter()')
  Object.assign(panel, {Stat: adapter.Stat, readers: {}})
  adapter.render.call(panel)
  return key => panel.readers['transfer_ui_' + key]?.()
}

test('mounted transfer statistics follow elapsed time and fresh snapshots without reopening', () => {
  const {env, timers} = fixture()
  let now = 100000
  const pane = component('TransferTaskOverlay', 'trackClock stopClock', {...env, Date: {now: () => now}})
  Object.assign(pane, {opened: true, busy: true, clock: -1,
    task: {...new env.TransferSnapshot(), kind: 'citeora', started: now}})
  pane.trackClock()
  const read = bindStats(env, pane)
  assert.equal(read('elapsed'), '00:00')
  assert.equal(read('items'), '0')
  now += 152000
  for (const tick of timers) tick()
  assert.equal(read('elapsed'), '02:32')
  pane.task = {...pane.task, step: 2, items: 144, total: 320, files: 158}
  assert.equal(read('items'), '144 / 320')
  assert.equal(read('files'), '158')
  pane.task = {...pane.task, step: 3, ended: now + 2500, items: 319, files: 341,
    merged: 1, missing: 0, failed: 0}
  pane.busy = false
  pane.trackClock()
  assert.equal(timers.size, 0)
  assert.equal(read('elapsed'), '02:34')
  assert.equal(read('files'), '341')
  const result = bindStats(env, pane)
  assert.deepEqual(['added','files','merged','missing','errors'].map(result), ['319','341','1','0','0'])
  pane.task = {...pane.task, kind: 'export'}
  assert.equal(bindStats(env, pane)('items'), '319')
})

function center() {
  const {env, state, task} = fixture()
  const file = 'file:///documents/legacy.citeora'
  const interrupted = {digest: 'approved', started: 1, policy: 'add'}
  const model = {tasks: [interrupted], stored: 0, previews: 0, restores: 0}
  Object.assign(env, {
    Edge: {Top: 0},
    PreferencesUtil: {recentBackups: () => [file], rememberBackup(){}},
    LibraryBackupPreview: class { valid = false; sha256 = '' },
    DBHelper: {queryLocalArticleCount: async () => model.stored}
  })
  Object.assign(env.LibraryTransferService, {
    unfinishedRestores: async () => model.tasks,
    unlinkedPdfs: async () => [],
    previewLibraryFile: async () => {
      model.previews++
      return {valid: true, legacy: true, sha256: 'approved', items: 320, attachments: 341}
    }
  })
  const ui = component('BackupCenter',
    'aboutToAppear aboutToDisappear t locked confirm reportFailure count refreshRecovery verify', env)
  Object.assign(ui, {zh: true, request: 0, refreshId: 0, receipt: '', tasks: [], panel: {scrollEdge(){}},
    preview: new env.LibraryBackupPreview(), getUIContext: () => ({getHostContext: () => ({})})})
  state.set('transferSnapshot', {...new env.TransferSnapshot(), started: 1, ended: 2,
    kind: 'citeora', result: 'old receipt'})
  Object.defineProperty(ui, 'task', {get: () => state.get('transferSnapshot')})
  ui.onRestore = component('StorageSettingsDialog', 'restoreBackup', env).restoreBackup.bind(ui)
  return {ui, model, env, file, task}
}

for (const success of [false, true]) {
  test('old interrupted restore preserves its receipt and requires explicit recheck, success = ' + success, async () => {
    const {ui, model, env, file} = center()
    ui.aboutToAppear()
    await new Promise(resolve => setImmediate(resolve))
    assert.equal(model.previews, 0)
    assert.equal(ui.tasks.length, 1)
    await ui.verify(file, 'approved')
    assert.equal(ui.policy, 'resume')
    await ui.confirm()
    assert.ok(ui.reviewing)
    const message = success ? 'restored' : 'rolled back'
    env.LibraryTransferService.importLibraryFile = async (...args) => {
      model.restores++
      assert.equal(args[0], file)
      assert.deepEqual(args.slice(10), ['approved', '', 'resume'])
      if (success) {
        model.stored = 320
        model.tasks = []
      }
      return {success, imported: model.stored, attachments: success ? 341 : 0,
        message, failed: success ? 0 : 1, merged: 0, missingAttachments: 0}
    }
    await ui.confirm()
    await new Promise(resolve => setImmediate(resolve))
    assert.equal(ui.receipt, message)
    assert.equal(ui.receiptStarted, ui.task.started)
    assert.equal(ui.localCount, success ? 320 : 0)
    assert.equal(ui.tasks.length, success ? 0 : 1)
    assert.equal(ui.reviewing, false)
    assert.equal(ui.busy, false)
    assert.equal(ui.preview.valid, false)
    await ui.confirm()
    assert.equal(ui.reviewing, false)
    assert.equal(model.restores, 1)
    assert.equal(model.previews, 1)
    await ui.verify(ui.uri)
    assert.equal(model.previews, 2)
    assert.equal(ui.policy, success ? 'add' : 'resume')
    assert.equal(ui.preview.valid, true)
  })
}

test('an exception before the restore publishes a task invalidates the old approval without rescanning', async () => {
  const {ui, model, file} = center()
  await ui.verify(file)
  await ui.confirm()
  ui.onRestore = async () => {throw new Error('read failed')}
  await ui.confirm()
  assert.equal(ui.message, 'read failed')
  assert.equal(ui.busy, false)
  assert.equal(ui.receipt, '')
  assert.equal(ui.preview.valid, false)
  assert.equal(model.previews, 1)
})
