'use strict'
// Node 22.13+ runs the ArkTS rule methods, production generator and area-change
// callbacks. Native ArkUI measurement still needs a device or emulator.
const test = require('node:test')
const assert = require('node:assert/strict')
const { readFileSync } = require('node:fs')
const { join } = require('node:path')
const { stripTypeScriptTypes } = require('node:module')

const source = file => readFileSync(join(__dirname, '../../entry/src/main/ets', file + '.ets'), 'utf8')
const body = name => source(name).replace(/^import .*|^export \{.*|^@Observed|^export /gm, '')
const rules = source('components/BibKeyRules')
const dialog = source('components/CitationExportDialog')
const logic = rules.slice(rules.indexOf('const PRESETS'), rules.indexOf('@Component')) +
  'class Rules {\n' + rules.slice(rules.indexOf('  aboutToAppear()'), rules.indexOf('  @Builder')) + '}'
const make = Function('PreferencesUtil', 'JournalAbbrevService', 'canIUse', '$r',
  stripTypeScriptTypes(['const ReadStatus = { Unread: 0 }', body('model/LiteratureItem'),
    body('utils/AuthorName'), body('services/BibKeyService'), logic].join('\n')) + '\nreturn Rules')

function editor() {
  let stored = ''
  const Rules = make({
    getBibKeyRule: () => stored,
    setBibKeyRule: async value => { stored = value }
  }, { resolve: name => name }, () => false, id => ({ id }))
  const view = new Rules()
  view.aboutToAppear()
  return view
}

function resize(source) {
  const fn = source.match(/\.onAreaChange\(\(_old: Area, area: Area\) => \{([\s\S]*?)\n    \}\)/)
  assert.ok(fn)
  return Function('area', stripTypeScriptTypes(fn[1]))
}

test('Both dialogs switch at their measured inner size and preserve drafts across folds', () => {
  for (const source of [dialog, rules]) {
    const view = editor()
    view.edit('key:{author}{year}')
    const change = resize(source)
    for (const [width, height, sheet, wide, tall] of [
      [320, 650, true, false, true], [900, 351, false, true, false],
      [679, 620, false, false, true], [680, 420, false, true, true],
      [960, 660, false, true, true], [590, 419, true, false, false]
    ]) {
      change.call(view, { width, height })
      assert.deepEqual([view.sheet, view.wide, view.tall], [sheet, wide, tall])
      assert.equal(view.preview(), 'key:Smith2024')
      assert.equal(view.changed(), true)
    }
  }
})

test('Switching separators changes every simple boundary, retains literals and persists the new template', async () => {
  const view = editor()
  view.edit('ref-{author}{year}{title}:v2')
  for (const [index, expected] of [[2, 'ref-Smith_2024_Dynamics:v2'], [1, 'ref-Smith-2024-Dynamics:v2'],
    [0, 'ref-Smith2024Dynamics:v2']]) {
    view.changeSeparator(index)
    assert.equal(view.separator(), index)
    assert.equal(view.preview(), expected)
  }
  view.edit('ref:{author}-key-{year}_{title}')
  assert.equal(view.separator(), 3)
  view.changeSeparator(1)
  assert.equal(view.preview(), 'ref:Smith-key-2024-Dynamics')
  await view.save()
  view.edit('{yy}')
  view.aboutToAppear()
  assert.equal(view.preview(), 'ref:Smith-key-2024-Dynamics')
})

test('Separator selection does not damage invalid, single-token or literal-only boundaries', () => {
  const view = editor()
  for (const draft of ['', '{title}', '{author}{unknown}', '{year}:{author}', '{year}--{id}', '{yy}{']) {
    view.edit(draft)
    view.changeSeparator(2)
    assert.equal(view.template, draft)
  }
})

test('Every preset can be chosen on a phone, all sample cards use the active rule and preserve custom edits', () => {
  const view = editor()
  view.wide = false
  view.edit('{author}_{yy}')
  for (const index of [1, 2, 4, 0, 3]) {
    view.choose(index)
    assert.equal(view.preset, index)
    assert.equal(view.preview(), view.preview(index))
  }
  view.changeSeparator(1)
  view.casing = 1
  assert.deepEqual([0, 1, 2].map(n => view.preview(-1, n)),
    ['smith-2024-dynamics', 'vaswani-2017-attention', 'he-2016-deep'])
  view.choose(4)
  view.choose(-1)
  assert.equal(view.template, '{author}-{year}-{title}')
})

test('The two menu groups still expose every export format and map all three shortcuts to their real indices', () => {
  const fields = dialog.slice(dialog.indexOf('  formats: string[]'), dialog.indexOf('  onClose:'))
  const model = Function(stripTypeScriptTypes('class Formats {\n' + fields + '\n}') + '\nreturn new Formats()')()
  assert.deepEqual([...model.dataFormatIndices, ...model.citationFormatIndices].sort((a, b) => a - b),
    Array.from({ length: 22 }, (_, i) => i))
  assert.deepEqual([0, 9, 16].map(i => model.formats[i]), ['BibTeX', 'RIS', 'Plain Text'])
  assert.match(dialog, /ForEach\(this\.dataFormatIndices,/)
  assert.match(dialog, /ForEach\(this\.citationFormatIndices,/)
})

test('Manual key drafts only update the displayed BibTeX header during a guarded edit', () => {
  const method = dialog.slice(dialog.indexOf('  private previewWithDraft()'), dialog.indexOf('  private linePrefix('))
  const View = Function(stripTypeScriptTypes(body('model/LiteratureItem') + '\nclass View {\n' + method +
    '\n}') + '\nreturn View')()
  const committed = '@article{Old,\n  title = {Old, the title}\n}'
  const view = Object.assign(new View(), { selectedIndex: 0, previewText: committed,
    draftKey: ' My-Key ', citationGuard: true })
  assert.equal(view.previewWithDraft(), '@article{My-Key,\n  title = {Old, the title}\n}')
  assert.equal(view.previewText, committed)
  view.draftKey = 'bad key'
  assert.equal(view.previewWithDraft(), committed)
  view.draftKey = 'New'
  view.citationGuard = false
  assert.equal(view.previewWithDraft(), committed)
  view.citationGuard = true
  view.selectedIndex = 9
  assert.equal(view.previewWithDraft(), committed)
})
