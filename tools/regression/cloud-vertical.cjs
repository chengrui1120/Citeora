'use strict'
// Load the production layout predicates and handlers with cloud-ui's local adapters.
const { test } = require('node:test')
const assert = require('node:assert/strict')
const { readFileSync } = require('node:fs')
const { join } = require('node:path')
const source = readFileSync(join(__dirname, 'cloud-ui.cjs'), 'utf8')
const { settings, dialog, method } = Function('require', '__dirname', source.slice(0, source.indexOf("\ntest('")) +
  "\ncases.push('wide','cards','roomy','inlineAccount','hasDraft','leave','toggleAccount','changeService'," +
  "'openPanel','canSync','verified','runResetCloud')\nreturn { settings, dialog, method }")(require, __dirname)
const settle = () => new Promise(resolve => setImmediate(resolve))

function mount() {
  const view = settings()
  const { ui, prefs } = view
  ui.aboutToDisappear()
  view.service.getRestoreStatus = async () => ({ localItems: 6, itemsWithoutPdf: 1 })
  prefs.isAppLanguageZh = () => true
  view.requests = []
  const context = ui.getUIContext()
  context.getPromptAction = () => ({
    showDialog: () => new Promise(resolve => view.requests.push(index => resolve({ index })))
  })
  Object.assign(ui, {
    embedded: true, parentBack: false, panel: '', paneWidth: 738, windowWidth: 1440,
    ui: { desktop: true, body: 14 }, registerLeave: () => {}, getUIContext: () => context
  })
  ui.aboutToAppear()
  return view
}

test('desktop account survives narrow panes and large text, phone and standalone retain subpages', () => {
  const { ui } = mount()
  ui.parentBack = true
  ui.toggleAccount()
  ui.remoteDir = 'Draft'
  for (const [body, width, roomy] of [[14, 738, true], [14, 520, true], [14, 519, false],
    [16, 575, false], [16, 576, true], [16, 320, false]]) {
    ui.paneWidth = width
    ui.ui.body = body
    assert.equal(ui.roomy(), roomy)
    assert.equal(ui.inlineAccount(), true)
  }
  ui.ui.desktop = false
  assert.equal(ui.inlineAccount(), false)
  ui.parentBack = false
  assert.equal(ui.inlineAccount(), true)
  ui.parentBack = true
  ui.paneWidth = 672
  assert.equal(ui.inlineAccount(), true)
  ui.embedded = false
  assert.equal(ui.cards(), false)
  assert.equal(ui.inlineAccount(), false)
  assert.equal(ui.panel, 'account')
  assert.equal(ui.remoteDir, 'Draft')
})

test('only unconfigured WebDAV auto-expands and a saved password never populates the editor', () => {
  const { ui, state } = mount()
  ui.changeService('huawei')
  ui.changeService('webdav')
  assert.equal(ui.panel, '')
  ui.toggleAccount()
  assert.equal(ui.inlineAccount(), true)
  assert.equal(ui.hasPassword, true)
  assert.equal(ui.appPassword, '')
  ui.toggleAccount()
  assert.equal(ui.panel, '')
  assert.equal(state.cloudEditing, false)
  ui.changeService('huawei')
  state.password = ''
  ui.changeService('webdav')
  assert.equal(ui.inlineAccount(), true)
  assert.equal(state.cloudEditing, true)
  assert.equal(ui.hasPassword, false)
  assert.equal(ui.appPassword, '')
})

test('switch and collapse protect a WebDAV draft until explicit discard', async () => {
  const { ui, state, requests } = mount()
  ui.toggleAccount()
  ui.remoteDir = 'Draft'
  ui.editPassword('replacement')
  for (const action of [() => ui.toggleAccount(), () => ui.changeService('huawei')]) {
    action()
    ui.changeService('huawei')
    assert.equal(requests.length, 1)
    requests.shift()(0)
    await settle()
    assert.equal(state.provider, 'webdav')
    assert.equal(ui.inlineAccount(), true)
    assert.equal(ui.remoteDir, 'Draft')
    assert.equal(ui.appPassword, 'replacement')
    assert.equal(state.cloudEditing, true)
  }
  ui.changeService('huawei')
  requests.shift()(1)
  await settle()
  assert.equal(state.provider, 'huawei')
  assert.equal(ui.panel, '')
  assert.equal(ui.appPassword, '')
  assert.equal(state.cloudEditing, false)
  assert.equal(state.dir, 'Library')
  assert.equal(state.password, 'placeholder')
})

test('save and test commits the draft without applying the pending service switch', async () => {
  const { ui, state, requests } = mount()
  ui.toggleAccount()
  ui.remoteDir = 'Updated'
  ui.editPassword('replacement')
  ui.changeService('huawei')
  requests.shift()(2)
  await settle()
  assert.equal(state.provider, 'webdav')
  assert.equal(state.connected, true)
  assert.equal(state.dir, 'Updated')
  assert.equal(state.password, 'replacement')
  assert.equal(ui.appPassword, '')
  assert.equal(ui.hasDraft(), false)
})

test('invalid or blocked switches cannot open an unconfigured WebDAV editor', () => {
  const { ui, state, requests } = mount()
  ui.changeService('huawei')
  state.password = ''
  for (const provider of ['', 'invalid', 'huawei']) ui.changeService(provider)
  assert.equal(state.provider, 'huawei')
  ui.busyKind = 'testing'
  ui.toggleAccount()
  ui.changeService('webdav')
  assert.equal(ui.panel, '')
  assert.equal(state.provider, 'huawei')
  ui.busyKind = ''
  state.busy = true
  ui.changeService('webdav')
  assert.equal(ui.provider, 'huawei')
  assert.equal(state.provider, 'huawei')
  assert.equal(ui.panel, '')
  assert.equal(state.cloudEditing, false)
  assert.equal(requests.length, 0)
})

test('a late discard confirmation cannot switch providers after closing settings', async () => {
  const { ui, state, requests } = mount()
  ui.toggleAccount()
  ui.remoteDir = 'Draft'
  ui.changeService('huawei')
  ui.aboutToDisappear()
  requests.shift()(1)
  await settle()
  assert.equal(state.provider, 'webdav')
  assert.equal(state.dir, 'Library')
  assert.equal(state.cloudEditing, false)
})

test('each row expands and collapses, refreshing history and advanced details on demand', async () => {
  const { ui, state, requests } = mount()
  for (const page of ['account', 'location', 'history', 'advanced']) {
    if (page === 'history') state.records = ['Recent activity']
    ui.openPanel(page)
    await settle()
    assert.equal(ui.panel, page)
    assert.equal(ui.inlineAccount(), page === 'account')
    assert.equal(state.cloudEditing, page === 'account' || page === 'location')
    if (page === 'history') assert.deepEqual(ui.history, ['Recent activity'])
    if (page === 'advanced') assert.match(ui.restoreLines[1], /5 \/ 6/)
    ui.openPanel(page)
    await settle()
    assert.equal(ui.panel, '')
    assert.equal(state.cloudEditing, false)
  }
  assert.equal(requests.length, 0)
})

test('drafts disable sync for a connected account but still allow progress inspection', async () => {
  for (const page of ['account', 'location']) {
    const { ui, state, requests } = mount()
    await ui.runTest()
    ui.openPanel(page)
    assert.equal(ui.verified(), true)
    assert.equal(ui.canSync(), true)
    if (page === 'account') ui.editPassword('replacement')
    else ui.remoteDir = 'Draft'
    assert.equal(state.connected, true)
    assert.equal(ui.verified(), false)
    assert.equal(ui.canSync(), false)
    ui.task = { started: 10, ended: 0 }
    assert.equal(ui.canSync(), true)
    ui.openOrSync()
    assert.equal(ui.taskOpen, true)
    assert.equal(ui.hasDraft(), true)
    ui.task.ended = 20
    assert.equal(ui.canSync(), false)
    ui.openPanel(page)
    requests.shift()(1)
    await settle()
    assert.equal(ui.panel, '')
    assert.equal(ui.verified(), true)
    assert.equal(ui.canSync(), true)
  }
})

test('changing rows guards unsaved location or account and opens only the confirmed destination', async () => {
  for (const [from, to] of [['location', 'account'], ['location', 'history'],
    ['location', 'advanced'], ['account', 'location']]) {
    const { ui, state, requests } = mount()
    ui.openPanel(from)
    ui.remoteDir = 'Draft'
    const change = () => to === 'account' ? ui.toggleAccount() : ui.openPanel(to)
    change()
    ui.openPanel('history')
    assert.equal(requests.length, 1)
    requests.shift()(0)
    await settle()
    assert.equal(ui.panel, from)
    assert.equal(ui.remoteDir, 'Draft')
    assert.equal(state.cloudEditing, true)
    change()
    requests.shift()(1)
    await settle()
    assert.equal(ui.panel, to)
    assert.equal(state.dir, 'Library')
    assert.equal(ui.remoteDir, state.dir)
    assert.equal(state.cloudEditing, to === 'account' || to === 'location')
    assert.equal(ui.hasDraft(), false)
  }
})

test('the location row opens the full account editor for an unconfigured WebDAV target', () => {
  const { ui, state, requests } = mount()
  state.password = ''
  ui.loadTarget()
  assert.equal(ui.panel, '')
  assert.equal(ui.configFilled(), false)
  ui.openPanel('location')
  assert.equal(ui.inlineAccount(), true)
  assert.equal(state.cloudEditing, true)
  assert.equal(requests.length, 0)
})

test('location keeps the auto-expanded WebDAV setup and its draft without asking to discard', () => {
  const { ui, state, requests } = mount()
  ui.changeService('huawei')
  state.password = ''
  ui.changeService('webdav')
  assert.equal(ui.inlineAccount(), true)
  ui.remoteDir = 'Draft'
  ui.editPassword('replacement')
  ui.openPanel('location')
  assert.equal(requests.length, 0)
  assert.equal(ui.inlineAccount(), true)
  assert.equal(ui.remoteDir, 'Draft')
  assert.equal(ui.appPassword, 'replacement')
  assert.equal(ui.hasDraft(), true)
  assert.equal(state.dir, 'Library')
  assert.equal(state.password, '')
})

test('saving only a directory updates verification even when the field text stays unchanged', async () => {
  const { ui, state } = mount()
  await ui.runTest()
  ui.openPanel('location')
  ui.remoteDir = 'Updated'
  assert.equal(ui.hasDraft(), true)
  assert.equal(ui.verified(), false)
  await ui.runTest()
  assert.equal(ui.remoteDir, 'Updated')
  assert.equal(state.dir, 'Updated')
  assert.equal(state.password, 'placeholder')
  assert.equal(ui.hasDraft(), false)
  assert.equal(ui.verified(), true)
  assert.equal(ui.canSync(), true)
})

test('reset invalidates an earlier restore confirmation and requires a fresh probe', async () => {
  const { ui, service } = mount()
  // Expose the production prototype method shadowed by the cloud-ui test double.
  delete ui.runResetCloud
  let resets = 0
  let probes = 0
  let restores = 0
  service.resetCloudData = async () => { resets++ }
  service.probeCloudLibrary = async () => {
    probes++
    return { success: true, cloudHasArchive: true, message: '' }
  }
  service.downloadAndRestore = async () => {
    restores++
    return { success: true, changed: false, message: '' }
  }
  ui.openPanel('advanced')
  await ui.runDownload()
  assert.equal(ui.pendingAction, 'download')
  await ui.runResetCloud()
  assert.equal(resets, 1)
  assert.equal(ui.pendingAction, '')
  await ui.runDownload()
  assert.equal(probes, 2)
  assert.equal(restores, 0)
  assert.equal(ui.pendingAction, 'download')
})

test('one scrollable column places the account above operations and suppresses stale retries during edits', () => {
  const body = method(dialog, 'content')
  assert.match(body, /Scroll\(this\.scroller\)[\s\S]*Column\([\s\S]*this\.accountCard\(\)[\s\S]*this\.options\(\)/)
  assert.doesNotMatch(body, /\bRow\(/)
  assert.match(method(dialog, 'operationsHeader'), /if \(!this\.hasDraft\(\)\)\s*\{\s*this\.notices\(\)/)
})

test('WebDAV input builders read live values when ArkUI refreshes an existing control', () => {
  const form = method(dialog, 'editAccount')
  for (const field of ['server', 'user', 'remoteDir']) {
    assert.ok(form.includes('(): string => this.' + field + ','))
  }
  assert.match(method(dialog, 'configField'), /TextInput\(\{\s*text: value\(\)/)
})
