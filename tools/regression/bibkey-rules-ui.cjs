'use strict'
const { test } = require('node:test')
const assert = require('node:assert/strict')
const { readFileSync } = require('node:fs')
const { join } = require('node:path')
const { stripTypeScriptTypes } = require('node:module')

const source = name => readFileSync(join(__dirname, '../../entry/src/main/ets', name + '.ets'), 'utf8')
const body = name => source(name).replace(/^import .*|^export \{.*|^@Observed|^export /gm, '')
const text = source('components/BibKeyRules')
const logic = text.slice(text.indexOf('const PRESETS'), text.indexOf('@Component')) +
  'class Rules {\n' + text.slice(text.indexOf('  aboutToAppear()'), text.indexOf('  @Builder')) + '}'
const create = Function('PreferencesUtil', 'DBHelper', '$r', 'I18nUtil', 'JournalAbbrevService', 'UIUtils',
  'canIUse', 'TextInputController',
  stripTypeScriptTypes(['const ReadStatus = { Unread: 0 }', body('model/LiteratureItem'), body('utils/AuthorName'),
    body('services/BibKeyService'), logic].join('\n')) + '\nreturn { Rules, BibKeyRule }')

function fixture(nativeCaret = true) {
  const state = { raw: '', count: 4, choice: 0, closed: 0, writes: 0, updates: 0, toasts: [], dialogs: [] }
  const { Rules, BibKeyRule } = create({
    getBibKeyRule() { return state.raw },
    async setBibKeyRule(value) {
      state.writes++
      if (state.fail) throw new Error('Could not persist')
      state.raw = value
    }
  }, {
    async regenerateBibKeys() {
      state.updates++
      if (state.fail) throw new Error('Could not commit')
      return state.count
    }
  }, id => ({ id }), { format: (_ctx, id, count) => id + ':' + count }, { resolve: () => 'Nature' },
  { flushUIUpdates() { state.length = ui.template.length } }, () => nativeCaret,
  class Controller { caretPosition(pos) { state.caret = Math.min(pos, state.length) } })
  const prompt = {
    showToast({ message }) {
      if (state.noToast) throw new Error('unavailable')
      state.toasts.push(message.id || message)
    },
    async showDialog(options) {
      state.dialogs.push(options)
      if (state.choice === -1) throw new Error('Dismissed')
      return { index: state.choice }
    }
  }
  const ui = Object.assign(new Rules(), {
    busy: false, wide: false, localDataVersion: 5, bibKeyVersion: 7,
    getUIContext: () => ({ getHostContext: () => ({}), getPromptAction: () => prompt }),
    onClose() { state.closed++ }
  })
  ui.aboutToAppear()
  return { ui, state, BibKeyRule }
}

test('BibKey editor uses the same generator for all presets, preview and custom changes', () => {
  const { ui } = fixture()
  assert.equal(ui.changed(), false)
  ui.wide = true
  const samples = ['Smith2024', 'Smith_2024', 'Smith24', 'Smith2024Dynamics', 'SmithJones2024']
  samples.forEach((expected, index) => {
    ui.choose(index)
    assert.equal(ui.visiblePreset(), index)
    assert.equal(ui.preview(), expected)
    assert.equal(ui.preview(index), expected)
  })
  ui.wide = false
  assert.equal(ui.visiblePreset(), -1)
  assert.equal(ui.preview(), 'SmithJones2024')
  ui.choose(0)
  ui.choose(-1)
  assert.equal(ui.preview(), 'SmithJones2024')
  ui.casing = 2
  assert.equal(ui.preview(), 'SMITHJONES2024')
  ui.wide = true
  assert.equal(ui.template, '{author}{author2}{year}')
})

test('A missing native controller or notification surface cannot undo an insertion or report a false failure', async () => {
  const { ui, state } = fixture(false)
  state.noToast = true
  state.choice = 1
  ui.insert('{title}')
  ui.insert('{page}')
  assert.equal(ui.preview(), 'Smith2024Dynamics34')
  await ui.save()
  assert.equal(ui.notice.id, 'app.string.bibkey_rule_saved')
  assert.equal(ui.changed(), false)
  await ui.regenerate()
  assert.equal(ui.notice, 'app.string.bibkey_rule_updated:4')
  assert.equal(state.updates, 1)
})

test('BibKey variable chips insert at the caret, replace selection and retain custom drafts', () => {
  const { ui, state } = fixture()
  ui.start = ui.end = 8
  ui.insert('{author2}')
  assert.equal(state.caret, 17)
  assert.equal(ui.preview(), 'SmithJones2024')
  ui.start = 17
  ui.end = 8
  ui.insert('{author3}')
  ui.insert('{page}')
  assert.equal(state.caret, 23)
  assert.equal(ui.preview(), 'SmithBrown342024')
  ui.choose(3)
  ui.choose(-1)
  assert.equal(ui.preview(), 'SmithBrown342024')
  for (const field of ['author', 'author2', 'author3', 'initials', 'year', 'yy', 'title', 'title2',
    'journal', 'volume', 'page', 'id']) {
    const token = '{' + field + '}'
    assert.ok(text.includes("this.insert('" + token + "')") || text.includes(", '" + token + "')"), field)
    ui.edit(token)
    assert.ok(ui.preview() && !ui.preview().startsWith('cite'), field)
  }
})

test('Custom editing starts from the active choice and preserves a blank draft across layout switches', () => {
  const { ui } = fixture()
  ui.choose(3)
  ui.choose(-1)
  assert.equal(ui.preview(), 'Smith2024Dynamics')
  ui.edit('')
  ui.choose(0)
  ui.wide = true
  ui.choose(-1)
  assert.equal(ui.template, '')
  assert.equal(ui.changed(), true)
  ui.edit('{year}')
  ui.start = ui.end = 6
  ui.insert('{author}')
  assert.equal(ui.preview(), '2024Smith')
})

test('Invalid drafts and failed saves never apply. Save persists all options once without updating any items', async () => {
  const { ui, state, BibKeyRule } = fixture()
  for (const draft of ['', '{typo}', '{year', '{year}' + 'x'.repeat(123)]) {
    ui.edit(draft)
    await ui.save()
    await ui.regenerate()
  }
  assert.equal(state.writes, 0)
  assert.equal(state.dialogs.length, 0)
  ui.edit('{initials}-{yy}')
  Object.assign(ui, { pinyin: false, fullName: true, suffix: 2, casing: 1 })
  state.fail = true
  await ui.save()
  assert.equal(ui.changed(), true)
  assert.equal(state.toasts.at(-1), 'app.string.bibkey_rule_save_failed')
  state.fail = false
  await Promise.all([ui.save(), ui.save()])
  assert.equal(state.writes, 2)
  assert.equal(state.updates, 0)
  assert.equal(ui.changed(), false)
  ui.loadRule(new BibKeyRule())
  assert.equal(ui.preview(), 'Smith2024')
  assert.equal(ui.changed(), true)
  ui.aboutToAppear()
  assert.equal(ui.preview(), 'sjb-24')
  assert.deepEqual([ui.pinyin, ui.fullName, ui.suffix], [false, true, 2])
})

test('Regenerating BibKeys requires confirmation, prevents double submit and signals committed changes', async () => {
  const { ui, state } = fixture()
  for (const choice of [0, -1]) {
    state.choice = choice
    await ui.regenerate()
    assert.equal(ui.busy, false)
  }
  assert.equal(state.updates, 0)
  assert.equal(state.dialogs[0].message.id, 'app.string.bibkey_rule_update_warning')
  state.choice = 1
  state.fail = true
  await ui.regenerate()
  assert.equal(state.toasts.at(-1), 'app.string.bibkey_rule_update_failed')
  assert.deepEqual([ui.localDataVersion, ui.bibKeyVersion], [5, 7])
  state.fail = false
  await Promise.all([ui.regenerate(), ui.regenerate(), ui.close(), ui.save()])
  assert.deepEqual([state.updates, state.closed, state.writes], [2, 0, 0])
  assert.deepEqual([ui.localDataVersion, ui.bibKeyVersion], [6, 8])
  assert.equal(state.toasts.at(-1), 'app.string.bibkey_rule_updated:4')
})

test('Both back actions protect unsaved changes and do not write preferences', async () => {
  const { ui, state } = fixture()
  assert.match(text, /@StorageProp\('bibRulesBack'\) @Watch\('onBackRequest'\)/)
  ui.choose(3)
  ui.onBackRequest()
  await new Promise(resolve => setImmediate(resolve))
  assert.equal(state.closed, 0)
  assert.equal(state.dialogs[0].message.id, 'app.string.bibkey_rule_unsaved')
  state.choice = 1
  await ui.close()
  assert.equal(state.closed, 1)
  assert.equal(state.writes, 0)
  ui.aboutToAppear()
  await ui.close()
  assert.equal(state.dialogs.length, 2)
  assert.equal(state.closed, 2)
})
