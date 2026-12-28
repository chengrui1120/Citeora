// Exercise actual ArkTS preference, service and dialog logic with local stores.
const test = require('node:test')
const assert = require('node:assert/strict')
const { readFileSync } = require('node:fs')
const { join } = require('node:path')
const { stripTypeScriptTypes } = require('node:module')
const load = path => readFileSync(join(__dirname, '../../entry/src/main/ets/', path + '.ets'), 'utf8')
const dialog = load('components/TranslateConfigDialog')
const secrets = load('services/translate/TranslateSecretStore')
const prefs = load('utils/PreferencesUtil')
const part = (text, from, to) => {
  const i = text.indexOf(from), j = text.indexOf(to, i + from.length)
  assert.ok(i >= 0 && j > i, 'Missing ' + from)
  return text.slice(i, j)
}
const build = (name, source, deps) =>
  Function(...Object.keys(deps), stripTypeScriptTypes(source) + ';return ' + name)(...Object.values(deps))
function fixture() {
  const data = new Map()
  const writes = [], events = [], probes = []
  const store = {
    hasSync: key => data.has(key), getSync: (key, fallback) => data.has(key) ? data.get(key) : fallback,
    putSync: (key, value) => data.set(key, value), deleteSync: key => data.delete(key),
    flush: async () => events.push('flush')
  }
  const PreferencesUtil = build('PreferencesUtil', 'class PreferencesUtil {' +
    part(prefs, '  static getTranslateEnabled()', '  static setTranslateEnabled(') +
    part(prefs, '  static getPdfTranslationMode()', '  static getTranslateService()') +
    part(prefs, '  static getTranslateFallbackServices()', '  /** CNKI token') + '}',
    { KEY_TRANSLATE_ENABLED: 'translateEnabled' })
  PreferencesUtil.prefs = store
  const asset = {
    Tag: { ALIAS: 1, SECRET: 2 },
    update: async (_, attr) => writes.push(JSON.parse(Buffer.from(attr.get(2)).toString()).services),
    add: async () => { throw Error('Asset unavailable') }
  }
  const TranslateSecretStore = build('TranslateSecretStore',
    secrets.slice(secrets.indexOf('const DOMAIN')).replace('export class', 'class'),
    { asset, PreferencesUtil })
  TranslateSecretStore.loaded = true
  TranslateSecretStore.serviceSecrets.set('one', 'original')
  const deps = {
    PreferencesUtil, TranslateSecretStore, Edge: { Top: 0 }, SERVICE_ENDPOINT_LABEL_KEYS: {},
    TranslateServiceRegistry: {
      hasService: id => ['one', 'two', 'three', 'four', 'deeplcustom'].includes(id),
      getServiceById: id => ({ id, requiresSecret: id !== 'four' })
    },
    TranslateManager: { clearCache: () => events.push('clear'),
      translate: (raw, opts) => new Promise((resolve, reject) => probes.push({ raw, opts, resolve, reject })) },
    AppStorage: { setOrCreate: key => events.push(key) }
  }
  const Dialog = build('Dialog', 'class Dialog {' +
    part(dialog, '  private configTargetDef()', '  @Builder') + '}', deps)
  const ui = Object.assign(new Dialog(), {
    featureEnabled: true, attached: true, saving: false, preferZh: true, probeSequence: 0, badgeRevision: 0,
    currentServiceId: 'one', configTargetId: 'one', candidates: ['two', 'three'],
    secretBufs: {}, secretDirtyIds: {}, page: 'prefs', controller: { close: () => events.push('close') },
    sourceLang: 'auto', targetLang: 'zh-CN', pdfMode: 'manual', pdfDisplay: 'auto', minLength: 8,
    words: false, delay: 800, deeplxBuf: '', deeplcustomBuf: '', libretranslateBuf: '', mtranserverBuf: '',
    mymemoryEmailBuf: '', scroller: { scrollEdge() {} }, resByName: v => v, showToast: t => events.push(t)
  })
  return { ui, secrets: TranslateSecretStore, prefs: PreferencesUtil, store, writes, asset, data, events, probes }
}

test('PDF translation defaults are manual for new users, auto for legacy enabled users, off when requested', () => {
  const { prefs, data } = fixture()
  assert.equal(prefs.getPdfTranslationMode(), 'manual')
  data.set('translateEnabled', true)
  assert.equal(prefs.getPdfTranslationMode(), 'auto')
  data.set('pdfTranslationMode', 'off')
  assert.equal(prefs.getPdfTranslationMode(), 'off')
  data.set('pdfTranslationMode', 'garbage')
  assert.equal(prefs.getPdfTranslationMode(), 'manual')
  data.set('pdfTranslationDisplay', 'missing')
  data.set('pdfTranslationDelay', -1)
  data.set('pdfTranslationMinLength', 0)
  assert.deepEqual([prefs.getPdfTranslationDisplay(), prefs.getPdfTranslationDelay(),
    prefs.getPdfTranslationMinLength(), prefs.getPdfTranslationWords()], ['auto', 800, 8, false])
})

test('reorder, promote, deactivate and reject overflow without losing another service', () => {
  const { ui } = fixture()
  assert.deepEqual(ui.sanitizeCandidates(['one', 'two', 'two', 'unknown', 'three', 'four']), ['two', 'three'])
  ui.setRole('four', 1)
  assert.deepEqual(ui.candidates, ['two', 'three'])
  ui.setRole('three', 1)
  assert.deepEqual(ui.candidates, ['three', 'two'])
  ui.setRole('two', 0)
  assert.deepEqual([ui.currentServiceId, ...ui.candidates], ['two', 'three', 'one'])
  ui.setRole('three', 3)
  ui.setRole('four', 2)
  assert.deepEqual([ui.currentServiceId, ...ui.candidates], ['two', 'one', 'four'])
  ui.setRole('two', 3)
  assert.equal(ui.currentServiceId, 'two')
})

test('only one rail selection, even after opening an inactive service from the catalogue', () => {
  const { ui } = fixture()
  ui.openPage('service', 'four')
  assert.equal(ui.railActive('services', ''), true)
  assert.equal(ui.railActive('prefs', ''), false)
  ui.openPage('service', 'two')
  assert.equal(ui.railActive('services', ''), false)
  assert.equal(ui.railActive('service', 'two'), true)
  assert.equal(ui.railActive('service', 'one'), false)
  for (const w of [320, 460, 600, 711, 712, 768, 1024, 1440, 360]) {
    ui.availableWidth = w
    assert.equal(ui.wide(), w >= 712)
    assert.equal(ui.configTargetId, 'two')
  }
})

test('switching service restores its own edited key and never publishes unsaved drafts', () => {
  const { ui, secrets, events } = fixture()
  ui.secretBufs.two = 'pending'
  ui.secretDirtyIds.two = true
  ui.openPage('service', 'one')
  assert.equal(ui.secretText, 'original')
  ui.openPage('service', 'two')
  assert.equal(ui.secretText, 'pending')
  ui.openPage('service', 'three')
  assert.equal(ui.secretText, '')
  assert.equal(secrets.getSecret('two'), '')
  assert.deepEqual(events, [])
})

test('test translation uses only the edited service and ignores a late success after switching', async () => {
  const { ui, probes, events, writes } = fixture()
  ui.secretDirtyIds.deeplcustom = true
  ui.secretBufs.deeplcustom = 'draft'
  ui.deeplcustomBuf = 'https://example.invalid/translate'
  ui.openPage('service', 'deeplcustom')
  const pending = ui.testService()
  assert.equal(probes[0].opts.probe, true)
  assert.equal(probes[0].opts.service, 'deeplcustom')
  assert.equal(probes[0].opts.secretOverride, 'draft')
  assert.equal(probes[0].opts.endpointOverride, ui.deeplcustomBuf)
  assert.equal(probes[0].opts.isCurrent(), true)
  ui.openPage('service', 'one')
  assert.equal(probes[0].opts.isCurrent(), false)
  probes[0].resolve('stale')
  await pending
  assert.equal(ui.testOutput, '')
  assert.deepEqual(events, [])
  assert.deepEqual(writes, [])
})

test('single probe at a time, redacted error and successful retry', async () => {
  const { ui, probes } = fixture()
  const pending = ui.testService()
  await ui.testService()
  assert.equal(probes.length, 1)
  probes[0].reject(new Error('401 original'))
  await pending
  assert.ok(ui.testError)
  assert.doesNotMatch(ui.testError, /original/)
  const retry = ui.testService()
  probes[1].resolve('上下文有助于消除歧义。')
  await retry
  assert.equal(ui.testError, '')
  assert.equal(ui.testOutput, '上下文有助于消除歧义。')
})

test('one commit for multiple edits, unchanged keys retained, one cache invalidation after flush', async () => {
  const { ui, data, events, prefs, secrets, writes } = fixture()
  ui.pdfMode = 'auto'
  ui.pdfDisplay = 'side'
  ui.delay = 1200
  ui.words = true
  ui.minLength = 4
  ui.secretBufs = { two: 'edited2', three: 'edited3' }
  ui.secretDirtyIds = { two: true, three: true }
  await Promise.all([ui.save(), ui.save()])
  assert.equal(secrets.getSecret('two'), 'edited2')
  assert.deepEqual(writes, [{ one: 'original', two: 'edited2', three: 'edited3' }])
  assert.equal(data.get('translateEnabled'), true)
  assert.deepEqual(prefs.getTranslateFallbackServiceIds(), ['two', 'three'])
  assert.deepEqual([prefs.getPdfTranslationDisplay(), prefs.getPdfTranslationDelay(),
    prefs.getPdfTranslationMinLength(), prefs.getPdfTranslationWords()], ['side', 1200, 4, true])
  assert.deepEqual(events, ['flush', 'clear', 'translateEnabled', 'translationRevision', 'translate_config_saved', 'close'])
})

test('malformed saved fallback lists and duplicate ids are safely handled', () => {
  const { prefs, data } = fixture()
  for (const invalid of ['{}', 'null', '0', '"not an array"', '{']) {
    data.set('translateFallbackServices', invalid)
    assert.deepEqual(prefs.getTranslateFallbackServiceIds(), [])
  }
  data.set('translateFallbackServices', '[null, "", "two", 0, " two ", "three"]')
  assert.deepEqual(prefs.getTranslateFallbackServiceIds(), ['two', 'three'])
})

test('service priority choices reflect available slots and avoid impossible selections', () => {
  const { ui } = fixture()
  ui.openPage('service', 'four')
  assert.deepEqual(ui.roleChoices(), [0, 3])
  ui.setRole('two', 3)
  assert.deepEqual(ui.roleChoices(), [0, 1, 2, 3])
  ui.setRole('three', 3)
  assert.deepEqual(ui.roleChoices(), [0, 1, 3])
})

test('closing an unsaved dialog asks before discarding changes and never writes on close', () => {
  const { ui, events, data } = fixture()
  ui.loadedDraft = JSON.stringify(ui.draft())
  ui.featureEnabled = false
  let options
  ui.getUIContext = () => ({ showAlertDialog: o => { options = o } })
  ui.requestClose(false)
  options.primaryButton.action()
  assert.deepEqual(events, [])
  options.secondaryButton.action()
  assert.deepEqual(events, ['close'])
  assert.equal(data.size, 0)
})

test('editing input during a probe invalidates later requests and ignores its failed response', async () => {
  const { ui, probes } = fixture()
  const pending = ui.testService()
  ui.invalidateProbe()
  assert.equal(probes[0].opts.isCurrent(), false)
  probes[0].reject(Error('stale'))
  await pending
  assert.equal(ui.testing, false)
  assert.equal(ui.testError, '')
})

for (const failure of ['flush', 'put', 'asset']) {
  test(failure + ' failure keeps settings and edits, never reports saved or closes', async () => {
    const { ui, data, events, store, secrets, asset, writes } = fixture()
    ui.secretBufs = { one: 'changed' }
    ui.secretDirtyIds = { one: true }
    data.set('translateService', 'before')
    if (failure === 'flush') {
      let first = true
      store.flush = async () => { if (first) { first = false; throw Error('failed') } }
    } else if (failure === 'put') {
      store.putSync = (key, value) => {
        if (key === 'translateSourceLang') throw Error('failed')
        data.set(key, value)
      }
    } else asset.update = async () => { throw Error('failed') }
    await ui.save()
    assert.deepEqual([...data], [['translateService', 'before']])
    assert.equal(secrets.getSecret('one'), 'original')
    assert.deepEqual(failure === 'asset' ? writes : writes.at(-1), failure === 'asset' ? [] : { one: 'original' })
    assert.equal(ui.secretBufs.one, 'changed')
    assert.equal(ui.saving, false)
    assert.equal(events.includes('translate_config_saved'), false)
    assert.equal(events.includes('translateEnabled'), false)
    assert.equal(events.includes('close'), false)
  })
}
