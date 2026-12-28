'use strict'
// Use the production settings and history methods. Only ArkUI, the DB and prompt storage
// are replaced here, so these tests never access conversations on a connected device.
const { test } = require('node:test')
const assert = require('node:assert/strict')
const { readFileSync } = require('node:fs')
const { join } = require('node:path')
const { stripTypeScriptTypes } = require('node:module')
const source = file => readFileSync(join(__dirname, '../../entry/src/main/ets/components', file + '.ets'),
  'utf8').replaceAll('\r', '')
const config = source('AiConfigDialog')
const history = source('AiHistoryDialog')

function mount(code, methods, globals = {}) {
  const body = methods.split(' ').map(name => {
    const start = code.search(new RegExp('^  (?:private )?(?:async )?' + name + '\\(', 'm'))
    assert.ok(start >= 0, name)
    return code.slice(start, code.indexOf('\n  }', start) + 4)
  }).join('\n')
  return Function(...Object.keys(globals), stripTypeScriptTypes('class View {\n' + body + '\n}') +
    '\nreturn new View()')(...Object.values(globals))
}

function settings(panelWidth, expanded = false) {
  const events = []
  const view = mount(config,
    'openSection navTitle sectionSelected requestClose hasPromptDraft resetProbe splitPanel onTabChange',
    { PreferencesUtil: new Proxy({}, { get: () => () => '' }) })
  Object.assign(view, {
    panelWidth, fold: { expanded }, probeId: 0, detailOpen: false, currentTab: 0, historyOpen: false,
    roundPrompts: [], editingRound: -1, summaryPromptBuf: '', mindmapPromptBuf: '', tableBuf: '',
    fillBuf: '', reviewSumBuf: '', getUIContext: () => ({ showAlertDialog: dialog => events.push(dialog) }),
    contentScroll: { scrollTo: value => events.push(value) }, loadActivities: () => events.push('refresh'),
    onRequestClose: () => events.push('exit')
  })
  return { view, events }
}

function panel(db) {
  const view = mount(history,
    'reload toggleExpand collapse chooseDelete removeChats clearAll deleteOne aboutToDisappear',
    { DBHelper: db, hilog: { warn() {}, error() {} }, TAG: '', DOMAIN: 0 })
  return Object.assign(view, { rows: [], expandedChatId: -1, expandedMessages: [], transcriptRequest: 0,
    listRequest: 0, deleteTarget: -1, deleting: false, closed: false })
}

test('both AI history routes share the existing details scroll and do not own a popup', () => {
  const details = config.slice(config.indexOf('  private Details()'), config.indexOf('  build()'))
  assert.match(details, /Scroll\(this\.contentScroll\)[\s\S]+if \(this\.historyOpen\)[\s\S]+AiHistoryPanel\(\)/)
  assert.match(config, /Text\('查看全部'\)[\s\S]{1,240}this\.openSection\(5\)/)
  assert.match(config, /this\.NavItem\(5, /)
  assert.match(config, /\.accessibilitySelected\(this\.sectionSelected\(index\)\)/)
  assert.doesNotMatch(config + history, /AiHistoryLauncher|@CustomDialog|new CustomDialogController/)
  assert.doesNotMatch(history, /Scroll\(|\.height\('84%'\)|\.fold\./)
})

for (const [device, width, expanded, wide] of [
  ['phone', 360, false, false], ['tablet detail', 620, false, false], ['desktop', 940, false, true],
  ['expanded fold', 680, true, true], ['narrow fold', 620, true, false]
]) test(device + ' keeps the active editor and shows history as an inline section through resizes', () => {
  const { view, events } = settings(width, expanded)
  assert.equal(view.splitPanel(), wide)
  view.openSection(4)
  view.fetchingModels = true
  const before = view.probeId
  view.openSection(5)
  assert.ok(view.probeId > before)
  assert.equal(view.fetchingModels, false)
  assert.equal(view.currentTab, 4)
  assert.equal(view.detailOpen, true)
  assert.equal(view.historyOpen, true)
  assert.equal(view.navTitle(5), '会话历史')
  assert.deepEqual([0, 1, 2, 3, 4, 5].filter(i => view.sectionSelected(i)), [5])
  view.onTabChange()
  assert.deepEqual(events, [{ xOffset: 0, yOffset: 0 }])
  view.panelWidth = 900
  assert.equal(view.sectionSelected(5), true)
  view.openSection(4)
  assert.equal(view.historyOpen, false)
  assert.equal(view.sectionSelected(4), true)
  view.openSection(5)
  view.panelWidth = 320
  view.requestClose(true)
  assert.equal(view.detailOpen, false)
  assert.equal(view.historyOpen, false)
  assert.equal(view.currentTab, 4)
  assert.equal(events.length, 1)
  view.requestClose(true)
  assert.equal(events.at(-1), 'exit')
})

test('leaving history still protects unsaved prompt text and returns to the prompt editor', () => {
  const { view, events } = settings(900)
  view.openSection(3)
  view.summaryPromptBuf = 'unsaved'
  view.openSection(5)
  view.requestClose(false)
  assert.equal(events.length, 1)
  events[0].primaryButton.action()
  assert.equal(view.historyOpen, false)
  assert.equal(view.sectionSelected(3), true)
  assert.equal(view.summaryPromptBuf, 'unsaved')
})

test('history list distinguishes load failures from an empty list and ignores late reads after leave', async () => {
  const late = Promise.withResolvers()
  let reads = 0, countQueries = 0
  const p = panel({
    async queryAiChats() {
      if (++reads === 1) throw Error('offline')
      if (reads === 2) return [{ id: 6 }]
      return late.promise
    },
    async queryAiMessageCounts() { countQueries++; return new Map([[6, 3]]) }
  })
  await p.reload()
  assert.equal(p.loadingList, false)
  assert.equal(p.listFailed, true)
  await p.reload()
  assert.equal(p.listFailed, false)
  assert.equal(p.rows[0].messageCount, 3)
  const pending = p.reload()
  p.aboutToDisappear()
  late.resolve([])
  await pending
  assert.equal(countQueries, 1)
  assert.equal(p.rows[0].chat.id, 6)
})

test('transcript retry ignores stale actions and keeps hidden plan messages out of the conversation', async () => {
  let failed = true
  const p = panel({ async queryAiMessages(id) {
    if (failed) throw Error('offline')
    return [{ kind: 'plan' }, { kind: 'summary', content: String(id) }]
  } })
  await p.toggleExpand(6)
  assert.equal(p.messagesFailed, true)
  assert.equal(p.loadingMessages, false)
  failed = false
  await p.toggleExpand(6, true)
  assert.equal(p.messagesFailed, false)
  assert.deepEqual(p.expandedMessages.map(m => m.content), ['6'])
  await p.toggleExpand(7)
  await p.toggleExpand(6, true)
  assert.equal(p.expandedChatId, 7)
  assert.deepEqual(p.expandedMessages.map(m => m.content), ['7'])
})

test('history deletion requires a separate confirmation, allows cancel and prevents repeated writes', async () => {
  const waiting = Promise.withResolvers()
  const writes = []
  const p = panel({
    deleteAiChat(id) { writes.push(id); return waiting.promise },
    clearAiChats() { writes.push('all') }, queryAiChats: () => [], queryAiMessageCounts: () => new Map()
  })
  p.chooseDelete(0)
  p.chooseDelete(-1)
  p.chooseDelete(7)
  assert.deepEqual(writes, [])
  const first = p.deleteOne(7)
  await p.deleteOne(7)
  await p.clearAll()
  assert.deepEqual(writes, [7])
  waiting.resolve()
  await first
  assert.equal(p.deleting, false)
  assert.equal(p.deleteTarget, -1)
  assert.match(history, /if \(this\.deleteTarget !== chatId\) return/)
  assert.match(history, /onClick\(\(\) => this\.chooseDelete\(row\.chat\.id\)\)/)
  assert.match(history, /onClick\(\(\) => this\.chooseDelete\(0\)\)/)
})

test('failed clear leaves rows available and a retry can finish without reopening settings', async () => {
  let fail = true
  const p = panel({
    clearAiChats() { if (fail) throw Error('busy') },
    queryAiChats: () => [], queryAiMessageCounts: () => new Map()
  })
  p.rows = [{ chat: { id: 7 } }]
  p.chooseDelete(0)
  await p.clearAll()
  assert.equal(p.deleteFailed, true)
  assert.equal(p.rows.length, 1)
  assert.equal(p.deleting, false)
  fail = false
  await p.clearAll()
  assert.equal(p.deleteFailed, false)
  assert.equal(p.deleteTarget, -1)
  assert.equal(p.rows.length, 0)
})
