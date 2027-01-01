'use strict'
// Run the real color policy, palette, UI watchers and ability callbacks.
// Only the platform boundary (ArkUI storage, resources and window) is simulated.
const { test } = require('node:test')
const assert = require('node:assert/strict')
const { readFileSync } = require('node:fs')
const { join } = require('node:path')
const { stripTypeScriptTypes } = require('node:module')
const read = p => readFileSync(join(__dirname, '../../entry/src/main', p), 'utf8').replaceAll('\r', '')
const source = name => read('ets/' + name + '.ets')
const load = (text, result, env) => Function(...Object.keys(env), stripTypeScriptTypes(
  text.replace(/^import .*$/gm, '').replace(/^export (default )?/gm, '')
) + '\nreturn ' + result)(...Object.values(env))
const index = source('pages/Index')
const tick = () => new Promise(resolve => setImmediate(resolve))
const noop = () => {}
const colors = ['dark', 'base'].map(mode => Object.fromEntries(
  JSON.parse(read('resources/' + mode + '/element/color.json')).color.map(c => [c.name, c.value])))
const rgb = hex => parseInt(hex.slice(-6), 16)
const foreground = p => p.statusBarContentColor

function fixture(type = 'phone', mode = 1) {
  const state = new Map(), listeners = new Map(), calls = [], pages = [], stored = []
  const config = { colorMode: mode }
  const eventHub = {
    on: (k, cb) => listeners.set(k, cb), off: (k, cb) => { if (listeners.get(k) === cb) listeners.delete(k) },
    emit: k => listeners.get(k)?.()
  }
  const context = {
    config, eventHub, resourceManager: { getColorSync: key => {
      const hex = colors[config.colorMode][key.replace('app.color.', '')]
      assert.ok(hex, key)
      return 0xff000000 | rgb(hex)
    } },
    getApplicationContext: () => ({ setColorMode: value => { if (value >= 0) config.colorMode = value } })
  }
  const watchers = new Map()
  const AppStorage = { get: key => state.get(key), setOrCreate: (key, value) => {
    if (state.get(key) === value) return
    state.set(key, value)
    watchers.get(key)?.()
  } }
  const env = {
    AppStorage, deviceInfo: { deviceType: type }, canIUse: () => true, $r: id => ({ id }),
    window: { WindowStageEventType: { SHOWN: 1, ACTIVE: 2 } },
    ConfigurationConstant: { ColorMode: { COLOR_MODE_DARK: 0, COLOR_MODE_LIGHT: 1, COLOR_MODE_NOT_SET: -1 } },
    hilog: { info: noop, warn: noop, error: noop }, UIAbility: class {}, DBHelper: { configureBibKeys: noop },
    LiteratureItem: {}, BibKeyService: {}, FoldMonitor: { start: noop, stop: noop },
    PreferencesUtil: { setColorMode: value => stored.push(value) }, I18nUtil: { getString: noop, format: noop }
  }
  const palette = load(source('utils/ThemePalette'),
    '({ applyThemeToAppStorage, resolveIsDark, SCHEME_IDS, DEFAULT_SCHEME_ID })', env)
  const StatusBar = load(source('utils/StatusBar'), 'StatusBar', env)
  const Entry = load(source('entryability/EntryAbility'), 'EntryAbility', { ...env, ...palette, StatusBar })
  const ability = Object.assign(new Entry(), { context, openLibrary: noop, activateLibraryWhenVisible: noop })
  const win = { setWindowSystemBarProperties: async props => { calls.push(props) } }
  const stage = { getMainWindowSync: () => win, on: noop, off: noop,
    loadContent(name, callback) { pages.push(name); callback() } }
  ability.onCreate({}, {})
  const parts = ['onTopSurfaceChanged', 'onLaunchVisibilityChanged', 'onStartupErrorChanged',
    'onDbInitError', 'handleThemeModeChange'].map(method => {
    const start = index.indexOf('  private ' + method + '(')
    assert.ok(start >= 0, method)
    return index.slice(start, index.indexOf('\n  }', start) + 4)
  })
  const Page = load('class Page {\n' + parts.join('\n') + '\n}', 'Page', { ...env, ...palette })
  const page = Object.assign(new Page(), {
    getUIContext: () => ({ getHostContext: () => context }), onStartupVisibilityChanged: noop, showToast: noop
  })
  const settingsSource = source('components/StorageSettingsDialog')
  const start = settingsSource.indexOf('  private applyThemeMode(')
  const Settings = load('class Settings {\n' +
    settingsSource.slice(start, settingsSource.indexOf('\n  }', start) + 4) + '\n}', 'Settings', { ...env, ...palette })
  const settings = Object.assign(new Settings(), { onThemeModeChange: mode => page.handleThemeModeChange(mode) })
  for (const [, key, watch, field] of index.matchAll(/@StorageLink\('(\w+)'\) (?:@Watch\('(\w+)'\) )?(\w+):/g)) {
    if (!['currentColorMode', 'themePageBackground', 'playLaunchSignature', 'dbInitError'].includes(key)) continue
    Object.defineProperty(page, field, { get: () => state.get(key), set: v => AppStorage.setOrCreate(key, v) })
    if (watch) watchers.set(key, () => page[watch]())
  }
  return { ability, context, state, page, settings, config, win, stage, calls, pages, palette, StatusBar, stored, listeners, watchers,
    prefs: env.PreferencesUtil, start: () => ability.onWindowStageCreate(stage), last: () => foreground(calls.at(-1)) }
}

// Independent WCAG contrast calculation with real resources, including dimmed backdrops.
function channels(hex) { return hex.slice(-6).match(/../g).map(n => parseInt(n, 16)) }
function ratio(ink, values) {
  const [r, g, b] = values.map(c => c / 255).map(c => c < 0.04045 ? c / 12.92 : ((c + 0.055) / 1.055) ** 2.4)
  const y = 0.2126 * r + 0.7152 * g + 0.0722 * b
  return ink === '#000000' ? (y + 0.05) * 20 : 1.05 / (y + 0.05)
}

test('all theme pairs and launch gradients use readable black or white status content', () => {
  const { palette, state, StatusBar } = fixture()
  assert.ok(palette.SCHEME_IDS.length >= 6)
  for (const mode of [0, 1]) {
    const res = colors[mode], expected = mode ? '#000000' : '#FFFFFF'
    const launch = StatusBar.foreground(rgb(res.start_window_background))
    assert.equal(launch, expected)
    for (const surface of [res.launch_glow, res.start_window_background, res.page_background]) {
      assert.ok(ratio(launch, channels(surface)) >= 4.5, surface)
    }
    for (const id of palette.SCHEME_IDS) {
      palette.applyThemeToAppStorage(id, mode === 0)
      const page = state.get('themePageBackground')
      assert.match(page, /^#[\da-f]{6}$/i)
      const ink = StatusBar.foreground(rgb(page))
      assert.equal(ink, expected, id)
      const alpha = parseInt(res.hover_overlay.slice(1, 3), 16) / 255
      const overlay = channels(res.hover_overlay)
      let base = channels(page)
      for (let depth = 0; depth <= 3; depth++) {
        assert.ok(ratio(ink, base) >= 4.5, [id, page, depth])
        base = base.map((c, i) => c + (overlay[i] - c) * alpha)
      }
    }
  }
  for (let g = 0; g <= 255; g++) {
    const ink = StatusBar.foreground(g * 0x010101)
    assert.ok(ratio(ink, [g, g, g]) >= 4.5)
  }
})

test('a dark cold start ignores an old light palette, then tracks the restored workspace and errors', async () => {
  const f = fixture('phone', 0)
  f.state.set('themePageBackground', '#F6F7F9')
  f.start()
  assert.deepEqual(f.pages, ['pages/Index'])
  assert.deepEqual(f.calls, [{ statusBarColor: '#00000000', statusBarContentColor: '#FFFFFF',
    enableStatusBarAnimation: false }])
  f.page.playLaunchSignature = false
  await tick()
  assert.equal(f.last(), '#000000')
  f.page.dbInitError = 'library'
  await tick()
  assert.equal(f.last(), '#FFFFFF')
  f.page.dbInitError = ''
  await tick()
  assert.equal(f.last(), '#000000')
  f.ability.loadPage(f.stage, 2)
  await tick()
  assert.equal(f.last(), '#FFFFFF')
  assert.equal(f.pages.at(-1), 'pages/StartupRecovery')
  f.ability.loadPage(f.stage, 0)
  await tick()
  assert.equal(f.last(), '#000000')
  f.ability.onDestroy()
  assert.equal(f.listeners.size, 0)
})

test('a changed launch resource and unavailable native colors respect the effective app mode', async () => {
  const f = fixture('tablet', 1)
  f.start()
  assert.equal(f.last(), '#000000')
  f.config.colorMode = 0
  f.ability.onConfigurationUpdate(f.config)
  await tick()
  assert.equal(f.last(), '#FFFFFF')
  f.context.resourceManager.getColorSync = () => { throw Error('resource unavailable') }
  f.config.colorMode = 1
  f.ability.onConfigurationUpdate(f.config)
  await tick()
  assert.equal(f.last(), '#000000')
  f.page.playLaunchSignature = false
  f.page.pageBackground = '#121817'
  await tick()
  assert.equal(f.last(), '#FFFFFF')
  f.page.pageBackground = ''
  await tick()
  assert.equal(f.last(), '#000000')
})

test('switching manual and automatic modes keeps the header, icons and global setting together', async () => {
  const f = fixture('tablet', 1)
  f.state.set('activeTabType', 'pdf')
  f.state.set('deviceLayout', 'desktop')
  f.start()
  f.page.playLaunchSignature = false
  f.settings.applyThemeMode(2)
  assert.equal(f.state.get('currentColorMode'), 2)
  f.config.colorMode = 0
  f.ability.onConfigurationUpdate(f.config)
  await tick()
  assert.equal(f.last(), '#FFFFFF')
  const dark = f.page.pageBackground
  f.ability.onConfigurationUpdate({ direction: 1 })
  assert.equal(f.page.pageBackground, dark)
  f.settings.applyThemeMode(1)
  f.ability.onConfigurationUpdate({ colorMode: 0 })
  await tick()
  assert.equal(f.state.get('currentColorMode'), 1)
  assert.equal(f.last(), '#000000')
  f.settings.applyThemeMode(0)
  f.ability.onConfigurationUpdate({ colorMode: 1 })
  await tick()
  assert.equal(f.last(), '#FFFFFF')
  assert.deepEqual(f.stored, ['auto', 'light', 'dark'])
  const n = f.calls.length
  for (const id of f.palette.SCHEME_IDS) f.palette.applyThemeToAppStorage(id, true)
  await tick()
  assert.equal(f.calls.length, n, 'same foreground must not write on every palette change')
  f.ability.onBackground()
  f.ability.onForeground()
  await tick()
  assert.equal(f.calls.length, n + 1)
  assert.equal(f.pages.length, 1)
})

test('the system can report its mode before, during or after returning to automatic colors', async () => {
  for (const forced of [0, 1]) {
    for (const timing of ['callback-first', 'config-first', 'async', 'resume']) {
      const f = fixture('phone', forced)
      f.start()
      f.page.playLaunchSignature = false
      f.ability.preferencesReady = true
      const system = 1 - forced, calls = []
      f.context.getApplicationContext = () => ({ setColorMode: value => {
        calls.push(value)
        if (value >= 0) f.config.colorMode = value
        else if (timing === 'callback-first') f.ability.onConfigurationUpdate({ colorMode: system })
        else if (timing === 'config-first') f.config.colorMode = system
      } })
      f.settings.applyThemeMode(forced)
      await tick()
      f.settings.applyThemeMode(2)
      f.config.colorMode = system
      if (timing === 'async') f.ability.onConfigurationUpdate(f.config)
      if (timing === 'resume') {
        f.ability.onBackground()
        f.ability.onForeground()
      }
      await tick()
      assert.equal(f.last(), system === 0 ? '#FFFFFF' : '#000000', [forced, timing].join(' '))
      assert.equal(f.page.pageBackground, colors[system].page_background)
      assert.equal(f.state.get('currentColorMode'), 2)
      assert.deepEqual(calls, [forced, -1])
      assert.deepEqual(f.stored, [forced === 0 ? 'dark' : 'light', 'auto'])
    }
  }
})

test('a slow native write cannot block page loading, outrun a later choice or outlive its stage', async () => {
  const f = fixture()
  let finish
  f.win.setWindowSystemBarProperties = props => {
    f.calls.push(props)
    return new Promise(resolve => { finish = resolve })
  }
  f.start()
  assert.deepEqual(f.pages, ['pages/Index'])
  f.page.playLaunchSignature = false
  for (const hex of ['#121314', '#FEFEFE', '#111111']) f.page.pageBackground = hex
  assert.equal(f.calls.length, 1)
  finish()
  await tick()
  assert.deepEqual(f.calls.map(foreground), ['#000000', '#FFFFFF'])
  f.page.pageBackground = '#FFFFFF'
  const next = []
  const stage = { ...f.stage, getMainWindowSync: () => ({
    setWindowSystemBarProperties: async p => { next.push(p) }
  }) }
  f.ability.onWindowStageCreate(stage)
  finish()
  await tick()
  assert.equal(f.calls.length, 2)
  assert.deepEqual(next.map(foreground), ['#000000'])
  f.ability.onWindowStageDestroy()
  f.page.pageBackground = '#000000'
  await tick()
  assert.equal(next.length, 1)
})

test('a missing main window or rejected style never blocks the page and recovers on foreground', async () => {
  const f = fixture()
  f.stage.getMainWindowSync = () => { throw Error('not ready') }
  f.start()
  assert.deepEqual(f.pages, ['pages/Index'])
  f.stage.getMainWindowSync = () => f.win
  let writes = 0
  f.win.setWindowSystemBarProperties = async () => { if (++writes === 1) throw Error('not visible') }
  f.ability.onForeground()
  await tick()
  assert.equal(writes, 1)
  f.ability.onBackground()
  f.ability.onForeground()
  await tick()
  assert.equal(writes, 2)
  assert.equal(f.pages.length, 1)
})

test('a held signature repaints the ink on an effective palette change without starting the animation again', () => {
  const ui = source('components/LaunchSignature')
  const link = ui.match(/@StorageProp\('themeIsDark'\) @Watch\('(\w+)'\) dark: boolean = resolveIsDark\(2\)/)
  assert.ok(link)
  const begin = ui.indexOf('  private ' + link[1] + '(')
  const Signature = load('class Signature {\n' + ui.slice(begin, ui.indexOf('\n  }', begin) + 4) + '\n}', 'Signature', {})
  const frames = []
  const ink = Object.assign(new Signature(), { paint() { frames.push(this.dark) }, dark: true, holding: false })
  ink[link[1]]()
  ink.holding = true
  ink[link[1]]()
  ink.dark = false
  ink[link[1]]()
  ink.stopped = true
  ink[link[1]]()
  assert.deepEqual(frames, [true, false])
})

test('PDF annotations keep the effective shade when changing from fixed dark to automatic dark', async () => {
  const f = fixture('phone', 1)
  const reader = source('components/PdfReaderView')
  const [, key, field] = reader.match(/@StorageProp\('(\w+)'\) @Watch\('onColorModeChanged'\) (\w+):/)
  const begin = reader.indexOf('  private onColorModeChanged(')
  const Viewer = load('class Viewer {\n' + reader.slice(begin, reader.indexOf('\n  }', begin) + 4) + '\n}', 'Viewer', {})
  const commands = [], doc = read('resources/rawfile/pdfjs/pdf_viewer.html')
  let mediaChanged, renders = 0
  const window = { matchMedia: () => ({ matches: false, addEventListener: (_, callback) => { mediaChanged = callback } }) }
  const init = doc.slice(doc.indexOf('// Initialize dark mode detection'), doc.indexOf('function clamp(value, min, max)'))
  const blend = doc.slice(doc.indexOf('window.setThemeBlendMode ='), doc.indexOf('function rememberAnnotationClick('))
  Function('window', 'renderAllAnnotations', 'let isDarkTheme = false;\n' + init + '\n' + blend)(window, () => renders++)
  const viewer = Object.assign(new Viewer(), { runViewerScript(script) {
    commands.push(script)
    Function('window', script)(window)
  } })
  f.start()
  f.page.playLaunchSignature = false
  f.watchers.set(key, () => { viewer[field] = f.state.get(key); viewer.onColorModeChanged() })
  f.settings.applyThemeMode(0)
  mediaChanged({ matches: true })
  f.settings.applyThemeMode(2)
  await tick()
  assert.deepEqual(commands, ['window.setThemeBlendMode(true)'])
  assert.equal(renders, 1)
  assert.equal(f.last(), '#FFFFFF')
  mediaChanged({ matches: false })
  f.config.colorMode = 1
  f.ability.onConfigurationUpdate(f.config)
  await tick()
  assert.deepEqual(commands, ['window.setThemeBlendMode(true)', 'window.setThemeBlendMode(false)'])
  assert.equal(renders, 2)
  assert.equal(f.last(), '#000000')
})

test('a previous session and early OS callback cannot leave launch ink or icons on the previous shade', async () => {
  for (const system of [0, 1]) {
    const f = fixture('phone', system)
    f.state.set('themeIsDark', system === 1)
    f.state.set('themePageBackground', colors[1 - system].page_background)
    f.start()
    assert.equal(f.state.get('themeIsDark'), system === 0)
    assert.equal(f.last(), system === 0 ? '#FFFFFF' : '#000000')
    const saved = 1 - system
    f.context.getApplicationContext = () => ({
      setColorMode: value => f.ability.onConfigurationUpdate({ colorMode: value })
    })
    f.prefs.getColorMode = () => saved ? 'light' : 'dark'
    f.prefs.getColorScheme = () => 'A'
    f.ability.applySavedColorMode()
    f.config.colorMode = saved
    await tick()
    assert.equal(f.state.get('themeIsDark'), saved === 0)
    assert.equal(f.last(), saved === 0 ? '#FFFFFF' : '#000000')
  }
})

test('ArkWeb honors the host shade across delayed media events, annotation reloads and initial paint', async () => {
  const doc = read('resources/rawfile/pdfjs/pdf_viewer.html')
  const cut = (from, to) => {
    const start = doc.indexOf(from), end = doc.indexOf(to, start)
    assert.ok(start >= 0 && end > start)
    return doc.slice(start, end)
  }
  for (const dark of [true, false]) {
    let mediaChanged
    const win = { matchMedia: () => ({ matches: !dark, addEventListener: (_, cb) => { mediaChanged = cb } }) }
    const ui = Function('window', 'renderAllAnnotations',
      'let isDarkTheme, annotationSession, annotationsReadOnly, annotationTool, lastLegacyExport, annotations,' +
      ' indexedAnnotations, historyBaseline, undoStack, redoStack, pendingTextSelection, annotationRevision,' +
      ' originalLegacySnapshot, migratedLegacySnapshot, transferGeneration = 1, viewerMessages = {}, statusHost = {};' +
      'const clearAnnotationSelection = () => {}, legacyPositions = new Map();\n' +
      cut('// Initialize dark mode detection', 'function clamp(value, min, max)') +
      cut('window.loadAnnotations = function', 'window.exportAnnotations = function') +
      cut('window.setThemeBlendMode = function', 'function rememberAnnotationClick(') +
      cut('window.finishPdfTransfer = async function', 'if (!transferBytes || transferOffset') +
      '} finally {} }; return () => isDarkTheme')(win, noop)
    assert.equal(ui(), !dark)
    mediaChanged({ matches: dark })
    assert.equal(ui(), dark)
    win.loadAnnotations([], 1, 0, false, dark)
    assert.equal(ui(), dark)
    await win.finishPdfTransfer(1)
    assert.equal(ui(), dark)
    mediaChanged({ matches: !dark })
    assert.equal(ui(), dark)
    win.setThemeBlendMode(!dark)
    win.loadAnnotations([], 2, 0, true)
    mediaChanged({ matches: dark })
    assert.equal(ui(), !dark)
  }
})

test('the PDF transfer uses the current shade immediately and only resends a change during parsing', async () => {
  const ui = source('components/PdfReaderView')
  const first = ui.indexOf('this.annotationBridge.onDocumentReady = readyEvent')
  const end = ui.indexOf('// ArkWeb does not await page promises.', first)
  const ready = ui.indexOf('this.viewerReady = true', end)
  const done = ui.indexOf('if (this.pageRequest', ready)
  assert.ok(first > 0 && end > first && ready > end && done > ready)
  const run = Function('return async function(session, readyEvent, signal) {\n' + stripTypeScriptTypes(
    ui.slice(first, end) + '\n' + ui.slice(ready, done)) + '}')()
  for (const initial of [true, false]) for (const flip of [false, true]) {
    const seen = []
    const win = { loadAnnotations: (...args) => seen.push(args[4]), setAnnotationTool: noop,
      setSelectionColor: noop, finishPdfTransfer: noop }
    const reader = {
      isDarkMode: initial, annotationBridge: {}, highlightColor: '#000', viewerReady: false,
      async runJs(script) { Function('window', script)(win); if (flip) this.isDarkMode = !initial },
      onColorModeChanged() { assert.equal(this.viewerReady, true); seen.push(this.isDarkMode) }
    }
    await run.call(reader, { json: '[]', id: 5, revision: 2, readOnly: false }, noop, 3)
    assert.deepEqual(seen, flip ? [initial, !initial] : [initial])
  }
})

test('a delayed main window attaches without another foreground event or page reload', async () => {
  for (const signal of ['launch', 'theme', 'shown', 'active']) {
    const f = fixture()
    f.stage.getMainWindowSync = () => { throw Error('not visible yet') }
    f.start()
    f.ability.onForeground()
    assert.deepEqual(f.calls, [])
    f.stage.getMainWindowSync = () => f.win
    if (signal === 'launch') f.page.playLaunchSignature = false
    if (signal === 'theme') f.page.pageBackground = '#101010'
    if (signal === 'shown' || signal === 'active') f.ability.windowEvent(signal === 'shown' ? 1 : 2)
    await tick()
    assert.equal(f.calls.length, 1, signal)
    assert.deepEqual(f.pages, ['pages/Index'])
  }
})

test('desktop title bars stay native regardless of workspace override', async () => {
  for (const type of ['2in1', 'pc']) {
    const f = fixture(type)
    f.state.set('deviceLayout', 'phone')
    f.start()
    f.page.playLaunchSignature = false
    f.page.handleThemeModeChange(0)
    f.ability.onForeground()
    await tick()
    assert.deepEqual(f.calls, [])
    assert.deepEqual(f.pages, ['pages/Index'])
  }
})

test('registered pages and the full-width signature extend the top and lateral cutout backgrounds', () => {
  const pages = JSON.parse(read('resources/base/profile/main_pages.json')).src
  for (const path of [...pages, 'components/LaunchSignature']) {
    const ui = source(path)
    assert.match(ui, /\.width\('100%'\)\.height\('100%'\)[\s\S]*\.backgroundColor\([^\n]+\)[\s\S]*\.expandSafeArea\(\[SafeAreaType.SYSTEM, SafeAreaType.CUTOUT\],\s*\[SafeAreaEdge.TOP, SafeAreaEdge.START, SafeAreaEdge.END\]\)/, path)
  }
  const root = index.slice(index.indexOf('  build() {'), index.indexOf('  workspace() {'))
  assert.match(root, /top: this\.fold\.top, bottom: this\.fold\.bottom/)
  assert.match(root, /app\.color\.page_background/)
  const header = index.slice(index.indexOf('  workspace() {'), index.indexOf('  workspace() {') + 1800)
  assert.match(header, /WorkspaceHeader\([\s\S]*\.backgroundColor\(this\.pageBackground\)/)
  assert.doesNotMatch(header, /expandSafeArea/)
  assert.doesNotMatch(source('entryability/EntryAbility') + source('utils/StatusBar'),
    /setWindowLayoutFullScreen|setWindowSystemBarEnable|setSpecificSystemBarEnabled|navigationBarColor/)
})

test('regaining foreground retries the same shade when a previous request rejects late', async () => {
  const f = fixture('phone', 1)
  let rejectFirst, attempts = 0
  f.win.setWindowSystemBarProperties = () => {
    if (++attempts > 1) return Promise.resolve()
    return new Promise((_, reject) => { rejectFirst = reject })
  }
  f.start()
  f.ability.onBackground()
  f.ability.onForeground()
  assert.equal(attempts, 1, 'only one write can be active on this window')
  rejectFirst(Error('old window state'))
  await tick()
  assert.equal(attempts, 2)
  assert.equal(f.pages.length, 1)
})

test('landscape cutouts are reserved for controls and full-screen modal masks have no top seam', () => {
  const metadata = JSON.parse(read('module.json5').replace(/,(\s*[}\]])/g, '$1')).module.metadata
  assert.ok(metadata?.some(item => item.name === 'avoid_cutout' && item.value === 'true'))
  for (const [name, expected] of [['pages/Index', 3], ['components/CloudSyncOverlay', 1],
    ['components/TransferTaskOverlay', 1]]) {
    const ui = source(name)
    const masks = ui.split(".backgroundColor($r('app.color.hover_overlay'))").slice(1)
    assert.equal(masks.length, expected, name)
    for (const mask of masks) {
      assert.match(mask, /^\s*\.expandSafeArea\(\[SafeAreaType.SYSTEM, SafeAreaType.CUTOUT\],\s*\[SafeAreaEdge.TOP, SafeAreaEdge.START, SafeAreaEdge.END\]\)/, name)
    }
  }
})
