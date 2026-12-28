'use strict'
// Exercise the production cloud handlers using the same local provider and UI
// adapters as cloud-ui. No real account, cloud connection or disk write.
const { test } = require('node:test')
const assert = require('node:assert/strict')
const { readFileSync } = require('node:fs')
const { join } = require('node:path')
const source = readFileSync(join(__dirname, 'cloud-ui.cjs'), 'utf8')
const { settings, dialog } = Function('require', '__dirname', source.slice(0, source.indexOf("\ntest('")) +
  "\ncases.push('wide','hasDraft','handleCloudBack','leave')\nreturn {settings,dialog}")(require, __dirname)
const settle = () => new Promise(resolve => setImmediate(resolve))

function mount() {
  const view = settings()
  const { ui, prefs } = view
  ui.aboutToDisappear()
  prefs.isAppLanguageZh = () => true
  view.requests = []
  view.transitions = []
  const context = ui.getUIContext()
  context.getPromptAction = () => ({
    showDialog: () => new Promise(resolve => view.requests.push(index => resolve({ index })))
  })
  Object.assign(ui, {
    embedded: true, panel: '', lastBack: 0, paneWidth: 0, windowWidth: 1440,
    registerLeave: guard => { view.guard = guard },
    onRequestClose: () => view.transitions.push('from-cloud'),
    getUIContext: () => context
  })
  ui.aboutToAppear()
  view.leave = (back, page = 'settings') => view.guard(back, () => view.transitions.push(page))
  return view
}

test('cloud layout follows settings content width and keeps the current edit through resizes', () => {
  const { ui } = mount()
  ui.navigate('location')
  ui.remoteDir = 'draft'
  for (const [width, wide] of [[300, false], [460, false], [671, false], [672, true], [738, true], [320, false]]) {
    ui.paneWidth = width
    assert.equal(ui.wide(), wide)
    assert.equal(ui.panel, 'location')
    assert.equal(ui.remoteDir, 'draft')
  }
  const standalone = settings().ui
  standalone.windowWidth = 760
  assert.equal(standalone.wide(), true)
  standalone.windowWidth = 759
  assert.equal(standalone.wide(), false)
  assert.match(dialog, /if \(this\.embedded\) \{[\s\S]*?if \(this\.panel && !this\.parentBack\)[\s\S]*?this\.content\(\)[\s\S]*?this\.paneWidth = Number\(area\.width\)/)
  assert.match(dialog, /if \(!this\.embedded\) \{\s+SymbolGlyph\(\$r\('sys\.symbol\.xmark'\)/)
})

test('settings back pops each cloud subpage before returning to its parent', () => {
  const view = mount()
  for (const page of ['account', 'location', 'history', 'conflict', 'advanced']) {
    view.ui.navigate(page)
    view.leave(true)
    assert.equal(view.ui.panel, '')
    assert.equal(view.state.cloudEditing, false)
    assert.deepEqual(view.transitions, [])
  }
  view.leave(true)
  assert.deepEqual(view.transitions, ['settings'])
})

test('hardware back and toolbar back unwind an embedded cloud account exactly once', async () => {
  const { ui, requests, transitions, state } = mount()
  ui.navigate('account')
  ui.remoteDir = 'changed'
  ui.backRequest = 3
  ui.handleCloudBack()
  ui.handleCloudBack()
  assert.equal(requests.length, 1)
  requests.shift()(1)
  await settle()
  assert.equal(ui.panel, '')
  assert.equal(ui.remoteDir, state.dir)
  assert.deepEqual(transitions, [])
  ui.backRequest++
  ui.handleCloudBack()
  ui.handleCloudBack()
  assert.deepEqual(transitions, ['from-cloud'])
})

test('a sidebar switch can be cancelled, then explicitly discarded without changing account data', async () => {
  const { ui, requests, transitions, state, leave } = mount()
  ui.navigate('account')
  ui.user = 'edited'
  ui.editPassword('draft')
  leave(false, 'storage')
  leave(false, 'close')
  assert.equal(requests.length, 1)
  requests.shift()(0)
  await settle()
  assert.deepEqual(transitions, [])
  assert.equal(ui.user, 'edited')
  assert.equal(ui.appPassword, 'draft')
  leave(false, 'reading')
  requests.shift()(1)
  await settle()
  assert.deepEqual(transitions, ['reading'])
  ui.aboutToDisappear()
  assert.equal(state.cloudEditing, false)
  assert.equal(state.user, 'A')
  assert.equal(state.password, 'placeholder')
})

test('explicit save and test keeps cloud feedback visible and allows a later section change', async () => {
  const { ui, requests, transitions, state, leave } = mount()
  ui.navigate('location')
  ui.remoteDir = 'New'
  leave(false)
  requests.shift()(2)
  await settle()
  assert.deepEqual(transitions, [])
  assert.equal(state.dir, 'New')
  assert.equal(state.connected, true)
  assert.equal(ui.hasDraft(), false)
  leave(false, 'library')
  assert.deepEqual(transitions, ['library'])
})

test('detached cloud content cannot execute a pending navigation or respond to old callbacks', async () => {
  const view = mount()
  view.ui.navigate('account')
  view.ui.editPassword('draft')
  const saved = view.guard
  view.leave(false)
  view.ui.aboutToDisappear()
  assert.equal(view.guard, null)
  assert.equal(view.state.cloudEditing, false)
  view.requests.shift()(1)
  await settle()
  saved(false, () => view.transitions.push('late'))
  assert.deepEqual(view.transitions, [])
  assert.equal(view.requests.length, 0)
})
