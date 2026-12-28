const { test } = require('node:test')
const assert = require('node:assert/strict')
const fs = require('node:fs')
const path = require('node:path')
const { stripTypeScriptTypes } = require('node:module')

const source = name => fs.readFileSync(path.join(__dirname, '../../entry/src/main/ets/components', name + '.ets'), 'utf8')
const detail = source('DetailTranslation')
const extract = (src, start, end) => {
  const index = src.indexOf(start)
  const stop = src.indexOf(end, index + start.length)
  assert.ok(index >= 0 && stop > index, 'Missing method ' + start)
  return src.slice(index, stop)
}

function fixture() {
  const settings = { translateEnabled: true, translationRevision: 1 }
  const calls = []
  const deps = {
    PreferencesUtil: {
      getTranslateService: () => 'google',
      getTranslateSourceLang: () => 'auto',
      getTranslateTargetLang: () => 'zh-CN'
    },
    AppStorage: { get: key => settings[key] },
    TranslateManager: {
      translate: (raw, options) => new Promise((resolve, reject) => {
        calls.push({ raw, options, resolve, reject })
      })
    }
  }
  const model = extract(detail, 'class FieldTranslation', '@Component')
  const methods = extract(detail, '  private reset()', '  build()')
  const code = stripTypeScriptTypes(model + 'class Action {' + methods + '}')
  const [Field, Action] = Function(...Object.keys(deps), code + ';return [FieldTranslation,Action]')(...Object.values(deps))
  const title = new Field()
  const summary = new Field()
  const action = (session, sibling, source) => Object.assign(new Action(), {
    session, sibling, source, ui: { compactWindow: false }
  })
  return { settings, calls, title, summary,
    titleButton: action(title, summary, 'Title draft'),
    summaryButton: action(summary, title, 'Summary draft') }
}

test('detail actions use editable draft fields and RSS values, not stored title snapshots', () => {
  const local = source('LocalArticleDetail')
  const rss = source('ArticleDetail')
  for (const key of ['title', 'summary']) {
    assert.ok(local.includes("source: this.draft.values['" + key + "']"))
    assert.ok(rss.includes('source: this.article.' + key))
    for (const code of [local, rss]) {
      assert.ok(code.includes('session: this.' + key + 'Translation, sheet: true'))
      assert.ok(code.includes('DetailTranslationPanel({ session: this.' + key + 'Translation })'))
    }
  }
  for (const input of ['identity', 'source', 'revision']) {
    assert.ok(detail.includes("@Watch('reset') " + input + ':'))
  }
  assert.doesNotMatch(detail, /DBHelper|\.draft\.|\.article\./)
})

test('independent title/abstract results can finish in either order', async () => {
  for (const reverse of [true, false]) {
    const { title, summary, titleButton, summaryButton, calls } = fixture()
    titleButton.toggle()
    summaryButton.toggle()
    assert.deepEqual(calls.map(c => c.raw), ['Title draft', 'Summary draft'])
    assert.equal(calls[0].options.sourceLang, 'auto')
    assert.equal(calls[1].options.targetLang, 'zh-CN')
    for (const i of reverse ? [1, 0] : [0, 1]) {
      calls[i].resolve('translated ' + i)
      await Promise.resolve()
    }
    assert.equal(title.result, 'translated 0')
    assert.equal(summary.result, 'translated 1')
    titleButton.toggle()
    assert.equal(title.phase, '')
    assert.equal(summary.phase, 'done')
  }
})

test('compact window shows only latest field and rotating does not request another translation', () => {
  const { title, summary, titleButton, summaryButton, calls } = fixture()
  titleButton.toggle()
  summaryButton.toggle()
  titleButton.ui.compactWindow = summaryButton.ui.compactWindow = true
  summaryButton.onWindowClassChanged()
  titleButton.onWindowClassChanged()
  assert.equal(title.phase, '')
  assert.equal(summary.phase, 'loading')
  titleButton.toggle()
  assert.equal(summary.phase, '')
  assert.equal(calls[1].options.isCurrent(), false)
  titleButton.ui.compactWindow = false
  titleButton.onWindowClassChanged()
  assert.equal(calls.length, 3)
  assert.equal(calls[2].options.isCurrent(), true)
})

test('source changes, item switches, dismissal and repeated selection suppress stale callbacks', async () => {
  for (const event of ['reset', 'aboutToDisappear', 'toggle']) {
    for (const fail of [false, true]) {
      const { title, titleButton, calls } = fixture()
      titleButton.toggle()
      calls[0].options.onPartial('old partial')
      titleButton[event]()
      assert.equal(title.raw, '')
      titleButton.toggle()
      calls[1].resolve('new result')
      await Promise.resolve()
      calls[0].options.onService('other')
      calls[0].options.onPartial('late text')
      if (fail) calls[0].reject(new Error('late failure'))
      else calls[0].resolve('late result')
      await Promise.resolve()
      assert.equal(title.phase, 'done')
      assert.equal(title.result, 'new result')
      assert.equal(title.service, 'google')
      assert.equal(title.error, '')
    }
  }
})

test('service switches and retries suppress earlier partials and preserve the effective provider', async () => {
  const { title, calls } = fixture()
  const old = title.run('words')
  const fresh = title.run('words', 'deeplfree')
  calls[0].options.onPartial('discard')
  calls[0].resolve('old result')
  await old
  assert.equal(title.result, '')
  calls[1].options.onPartial('partial from primary')
  calls[1].options.onService('bing')
  assert.equal(title.result, '')
  calls[1].reject(new Error('offline'))
  await fresh
  assert.equal(title.phase, 'error')
  assert.equal(title.error, 'offline')
  title.retry()
  assert.equal(calls[2].options.service, 'deeplfree')
  assert.equal(calls[2].options.force, true)
  calls[2].options.onService('bing')
  calls[2].resolve('translated by fallback')
  await Promise.resolve()
  assert.equal(title.service, 'bing')
  assert.equal(title.result, 'translated by fallback')
  calls[2].options.onPartial('late chunk')
  assert.equal(title.result, 'translated by fallback')
  title.retry()
  assert.equal(calls[3].options.service, 'bing')
  assert.equal(calls[3].options.force, true)
})

test('blank text, disabled switch and saved configuration changes are guarded before and after requests', async () => {
  for (const disabled of [true, false]) {
    const { title, titleButton, calls, settings } = fixture()
    await title.run('   ')
    settings.translateEnabled = false
    await title.run('words')
    assert.equal(calls.length, 0)
    settings.translateEnabled = true
    const task = title.run('words')
    if (disabled) settings.translateEnabled = false
    else settings.translationRevision++
    assert.equal(calls[0].options.isCurrent(), false)
    calls[0].options.onPartial('stale')
    calls[0].resolve('obsolete')
    await task
    assert.equal(title.result, '')
    if (disabled) titleButton.aboutToDisappear()
    else titleButton.reset()
    assert.equal(title.phase, '')
  }
})

test('copy writes only the final translation and hides notifications on a stale request', async () => {
  const { title, calls } = fixture()
  const text = [], messages = []
  let finish
  const pasteboard = {
    createData: (_, value) => value,
    getSystemPasteboard: () => ({ setData(data) { text.push(data); return new Promise(resolve => { finish = resolve }) } })
  }
  const fn = stripTypeScriptTypes('class Panel {' + extract(detail, '  private async copy()', '  @Builder') + '}')
  const Panel = Function('pasteboard', '$r', 'I18nUtil', fn + ';return Panel')(
    pasteboard, id => ({ id }), { getString: (_, id) => id })
  const panel = Object.assign(new Panel(), { session: title, getUIContext() {
    return { getHostContext() {}, getPromptAction: () => ({ showToast: v => messages.push(v.message) }) }
  } })
  const task = title.run('source')
  calls[0].options.onPartial('partial')
  await panel.copy()
  assert.deepEqual(text, [])
  calls[0].resolve('translation')
  await task
  const copy = panel.copy()
  title.close()
  finish()
  await copy
  assert.deepEqual(text, ['translation'])
  assert.deepEqual(messages, [])
})

test('browser selection keeps its captured heading and independent controller, closing invalidates the task', () => {
  const src = source('TranslateResultDialog')
  const code = stripTypeScriptTypes('class Dialog {' + extract(src, '  aboutToAppear()', '  build()') + '}')
  const Dialog = Function(code + ';return Dialog')()
  const { title, calls } = fixture()
  const view = Object.assign(new Dialog(), { session: title, getRawText: () => 'page', getHeadingText: () => 'article' })
  view.aboutToAppear()
  assert.equal(calls[0].raw, 'page')
  assert.equal(view.heading, 'article')
  view.aboutToDisappear()
  assert.equal(calls[0].options.isCurrent(), false)
})
