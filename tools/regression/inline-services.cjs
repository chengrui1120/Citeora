'use strict'
// Run the actual section lifecycle and back handlers without opening a window.
const { test } = require('node:test')
const assert = require('node:assert/strict')
const { readFileSync } = require('node:fs')
const { join } = require('node:path')
const read = name => readFileSync(join(__dirname, name + '.cjs'), 'utf8').replaceAll('\r', '')
const { component, resize } = Function('require', '__dirname',
  read('review-devices').split('for(const [device')[0] + '\nreturn {component,resize}')(require, __dirname)
const translation = Function('require', '__dirname', read('translate-settings').split("\ntest('")[0] +
  '\nreturn fixture')(require, __dirname)

function host(panel) {
  const events = [], alerts = []
  const state = {
    events, alerts, panel,
    back() { state.handler(true, () => events.push('back')) },
    switch() { state.handler(false, () => events.push('switch')) }
  }
  Object.assign(panel, {
    registerLeave: handler => { state.handler = handler },
    onRequestClose: () => events.push('done'),
    getUIContext: () => ({ showAlertDialog: alert => alerts.push(alert) }),
    fold: { expanded: false }
  })
  panel.aboutToAppear()
  assert.equal(typeof state.handler, 'function')
  return state
}

function ai() {
  const PreferencesUtil = new Proxy({}, { get: () => () => '' })
  const panel = component('AiConfigDialog',
    'aboutToAppear aboutToDisappear requestClose splitPanel openSection hasPromptDraft resetProbe',
    { PreferencesUtil, LlmService: { getRoundPrompts: () => [] }, SecretStore: { isLoaded: () => true } })
  return host(Object.assign(panel, {
    currentTab: 0, panelWidth: 360, detailOpen: false, selectedId: '', endpoints: [],
    editingRound: -1, probeId: 0, loadEndpoints() {}, loadTaskRoutes() {}, loadActivities() {}
  }))
}

function translator() {
  const f = translation()
  const prefs = new Proxy({ getTranslateService: () => 'one', getTranslateFallbackServiceIds: () => ['two'] },
    { get: (obj, k) => obj[k] ?? (() => '') })
  const lifecycle = component('TranslateConfigDialog', 'aboutToAppear aboutToDisappear', {
    PreferencesUtil: prefs, LlmService: { isConfigured: () => false },
    TranslateServiceRegistry: { getAllServices: () => [], hasService: () => true }
  })
  return Object.assign(host(Object.assign(f.ui, {
    aboutToAppear: lifecycle.aboutToAppear, aboutToDisappear: lifecycle.aboutToDisappear,
    availableWidth: 360
  })), { fixture: f })
}

test('AI uses nested back, keeps a prompt draft and guards switching categories', () => {
  const h = ai()
  h.panel.openSection(3)
  h.panel.summaryPromptBuf = 'unsaved'
  h.back()
  assert.equal(h.panel.detailOpen, false)
  assert.deepEqual(h.events, [])
  h.switch()
  assert.equal(h.alerts.length, 1)
  h.alerts.pop().primaryButton.action()
  assert.equal(h.panel.detailOpen, true)
  assert.equal(h.panel.summaryPromptBuf, 'unsaved')
  h.switch()
  h.alerts.pop().secondaryButton.action()
  assert.deepEqual(h.events, ['switch'])
})

test('AI wide section changes do not close settings or reuse a stale discard callback', () => {
  const h = ai()
  resize('AiConfigDialog', h.panel, 760, 620, 'panelWidth')
  h.panel.openSection(4)
  h.switch()
  assert.deepEqual(h.events, ['switch'])
  h.panel.fillBuf = 'work in progress'
  h.back()
  const late = h.alerts.pop()
  const original = h.handler
  h.panel.aboutToDisappear()
  assert.equal(h.handler, null)
  late.secondaryButton.action()
  original(false, () => assert.fail('stale editor changed settings'))
  assert.deepEqual(h.events, ['switch'])
})

test('translation nested back preserves service drafts and discarding exits only the current category', () => {
  const h = translator()
  h.panel.openPage('service', 'two')
  h.panel.secretDirtyIds.two = true
  h.panel.secretBufs.two = 'pending'
  h.back()
  assert.equal(h.panel.page, 'services')
  h.back()
  assert.equal(h.panel.page, 'prefs')
  assert.deepEqual(h.events, [])
  assert.equal(h.panel.secretBufs.two, 'pending')
  h.switch()
  h.alerts.pop().primaryButton.action()
  assert.deepEqual(h.events, [])
  h.switch()
  h.alerts.pop().secondaryButton.action()
  assert.deepEqual(h.events, ['switch'])
  assert.equal(h.fixture.writes.length, 0)
  h.panel.aboutToDisappear()
  assert.equal(h.handler, null)
  assert.deepEqual(h.panel.secretBufs, {})
})

test('saving blocks simultaneous settings changes and leaves a clean, editable wide translation page', async () => {
  const h = translator()
  resize('TranslateConfigDialog', h.panel, 760, 620, 'availableWidth')
  h.panel.openPage('service', 'two')
  h.panel.secretDirtyIds.two = true
  h.panel.secretBufs.two = 'pending'
  const save = h.panel.save()
  h.switch()
  h.back()
  assert.deepEqual(h.events, [])
  await save
  assert.equal(h.panel.saving, false)
  assert.deepEqual(h.events, ['done'])
  assert.deepEqual(h.panel.secretDirtyIds, {})
  assert.equal(h.panel.loadedDraft, JSON.stringify(h.panel.draft()))
  assert.ok(!h.panel.loadedDraft.includes('pending'))
  assert.equal(h.fixture.writes.length, 1)
  h.switch()
  assert.deepEqual(h.events, ['done', 'switch'])
  assert.equal(h.alerts.length, 0)
})

test('late completion cannot navigate a newly mounted settings section', async () => {
  const h = translator()
  h.panel.featureEnabled = true
  const save = h.panel.save()
  h.panel.aboutToDisappear()
  await save
  assert.equal(h.handler, null)
  assert.deepEqual(h.events, [])
  assert.deepEqual(h.alerts, [])
})
