'use strict'
// Exercise the settings window as a whole, including editor ownership when
// ArkUI delivers the previous editor's disappearance after the next mount.
const { test } = require('node:test')
const assert = require('node:assert/strict')
const { readFileSync } = require('node:fs')
const { join } = require('node:path')
const { stripTypeScriptTypes } = require('node:module')
const src = file => readFileSync(join(__dirname, '../../entry/src/main/ets', file + '.ets'), 'utf8').replaceAll('\r', '')
const settings = src('components/StorageSettingsDialog')
const index = src('pages/Index')
function panel(text, names, deps = {}) {
  const methods = names.split(' ').map(name => {
    const begin = text.search(new RegExp('^  (?:private )?' + name + '\\(', 'm'))
    assert.ok(begin >= 0, name)
    return text.slice(begin, text.indexOf('\n  }', begin) + 4)
  })
  const code = 'class Panel {\n' + methods.join('\n') + '\n}'
  return Function(...Object.keys(deps), stripTypeScriptTypes(code) + ';return new Panel()')(...Object.values(deps))
}
function session(width, initial = -1) {
  const view = Object.assign(panel(index, 'openSettings closeSettings'), { showSettings: false })
  view.openSettings(initial)
  const page = panel(settings, 'aboutToAppear aboutToDisappear retainSection dualPane currentSection back ' +
    'selectSection checkLeave bindEditor navigate requestExit serviceFinished directoryWidth', {
    Edge: { Top: 0 }, AppStorage: { get: () => 'default' }, PreferencesUtil: { getAppLanguage: () => 'zh' },
    resolveIsDark: () => false, bundleManager: { BundleFlag: {}, getBundleInfoForSelf: async () => ({}) }
  })
  Object.assign(page, {
    windowWidth: width, sectionIndex: -1, sectionScroll: { scrollEdge() {} },
    openStorage: view.storageEntry, openCloud: view.showCloudSync, updateStorageFolderName() {},
    onSectionChange: section => {
      view.showCloudSync = section === 5
      view.storageEntry = section === 1
    },
    registerNavigation: fn => { view.settingsNavigation = fn },
    onRequestClose: () => { view.closeSettings(); page.aboutToDisappear() }
  })
  page.aboutToAppear()
  return { view, page }
}

test('service categories mount real editors, with one shared window and no intermediate launchers', () => {
  const body = settings.slice(settings.indexOf('  private SettingsContent()'), settings.indexOf('  private settingsBody()'))
  for (const [id, name] of [[3, 'TranslateConfigDialog'], [4, 'AiConfigDialog'], [5, 'CloudSyncDialog']]) {
    const route = body.slice(body.indexOf('this.currentSection() === ' + id)).split('} else')[0]
    assert.ok(route.includes(name + '({'))
    assert.ok(route.includes('this.bindEditor(' + id + ', handler)'))
    assert.ok(route.includes('this.serviceFinished(' + id + ')'))
    assert.ok(route.includes('parentBack: !this.dualPane()'))
    assert.doesNotMatch(route, /IconRow|Controller\.open\(|Scroll\(/)
  }
  assert.doesNotMatch(settings, /(?:translate|ai)ConfigController|onOpenCloudSync|CloudSyncSection\(/)
  assert.doesNotMatch(index, /\bCloudSyncDialog\(/)
  assert.match(settings, /CloudSyncDialog\(\{\s+embedded: true[\s\S]+?onRestored: \(\): void => this\.onRestored\(\)/)
  assert.match(index, /StorageSettingsDialog\(\{[\s\S]+?onRestored: \(\) => \{ this\.localDataVersion\+\+ \}/)
  assert.match(index, /onSettings: \(\) => this\.openSettings\(5\)/)
  assert.equal((index.match(/onMinimize: \(\) => \{ this\.settingsNavigation\?\.\(null\) \}/g) ?? []).length, 2)
  assert.match(settings, /AppearanceOptions\(\)\s+SidebarOrderSettings\(\)/)
  assert.match(settings, /onClick\(\(\) => this\.requestExit\(\)\)/)
  assert.match(settings, /onClick\(\(\) => this\.navigate\(index\)\)/)
})

for (const width of [320, 600, 679, 680, 760, 1024, 1440]) {
  test('service navigation and settings return path at ' + width + 'vp', () => {
    const { page, view } = session(width)
    assert.equal(page.currentSection(), width < 680 ? -1 : 0)
    if (width >= 680) assert.equal(page.directoryWidth(), width >= 900 ? 220 : 192)
    for (const section of [3, 4, 5]) {
      page.navigate(section)
      assert.equal(page.currentSection(), section)
      let child = true
      page.bindEditor(section, (back, done) => {
        assert.equal(back, true)
        if (child) child = false
        else done()
      })
      page.back()
      assert.equal(page.currentSection(), section)
      assert.equal(view.showSettings, true)
      assert.equal(view.showCloudSync, section === 5)
      page.windowWidth = 390
      page.retainSection()
      page.back()
      assert.equal(page.currentSection(), -1)
      assert.equal(view.showCloudSync, false)
      page.windowWidth = width
      page.retainSection()
    }
    page.back()
    assert.equal(view.showSettings, false)
    assert.equal(view.settingsNavigation, null)
  })
}

test('switch, outside close, minimize and delayed confirmation respect the active editor', () => {
  const { page, view } = session(1240, 5)
  const decisions = []
  assert.equal(page.currentSection(), 5)
  page.bindEditor(5, (back, finish) => decisions.push({ back, finish }))
  view.openSettings(5)
  assert.equal(decisions.length, 0)
  view.openSettings(1)
  assert.equal(page.currentSection(), 5)
  assert.equal(view.storageEntry, false)
  page.back()
  assert.deepEqual(decisions.map(v => v.back), [false, true])
  decisions[0].finish()
  assert.equal(page.currentSection(), 1)
  assert.equal(view.showCloudSync, false)
  page.navigate(4)
  page.bindEditor(4, (back, finish) => decisions.push({ back, finish }))
  page.bindEditor(5, null)
  decisions[1].finish()
  page.serviceFinished(5)
  assert.equal(page.currentSection(), 4)
  assert.equal(view.showSettings, true)
  view.settingsNavigation(null)
  assert.equal(decisions[2].back, false)
  assert.equal(view.showSettings, true)
  decisions[2].finish()
  assert.equal(view.showSettings, false)
})

test('cloud and storage shortcuts open their target and preserve the rest of the settings directory', () => {
  for (const w of [360, 1024]) {
    const { page, view } = session(w, 5)
    assert.equal(page.currentSection(), 5)
    page.serviceFinished(5)
    assert.equal(view.showSettings, w < 680)
    assert.equal(view.showCloudSync, false)
    if (w < 680) assert.equal(page.currentSection(), -1)
    const storage = session(w, 1)
    assert.equal(storage.page.currentSection(), 1)
    storage.page.navigate(3)
    storage.page.serviceFinished(3)
    assert.equal(storage.page.currentSection(), w < 680 ? -1 : 3)
    storage.page.navigate(6)
    storage.page.backupOpen = true
    storage.page.backupBack = 0
    storage.page.back()
    assert.equal(storage.page.backupBack, 1)
    assert.equal(storage.page.currentSection(), 6)
  }
})
