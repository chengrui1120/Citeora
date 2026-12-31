'use strict'
// Run real ability and workspace lifecycle methods with a controllable HarmonyOS
// window, event hub and store. Device timing must still be measured on the device.
const { test } = require('node:test')
const assert = require('node:assert/strict')
const { readFileSync } = require('node:fs')
const { join } = require('node:path')
const { stripTypeScriptTypes } = require('node:module')
const read = p => readFileSync(join(__dirname, '../../entry/src/main', p), 'utf8').replaceAll('\r', '')
const source = name => read('ets/' + name + '.ets')
const noop = () => {}
const tick = () => new Promise(resolve => setImmediate(resolve))
const hilog = { info: noop, warn: noop, error: noop }
const load = (text, result, deps) => Function(...Object.keys(deps), stripTypeScriptTypes(
  text.replace(/^import .*$/gm, '').replace(/^export (default )?/gm, '')
) + '\nreturn ' + result)(...Object.values(deps))
const $r = id => ({ id })
const index = source('pages/Index')
function component(text, methods, env) {
  const parts = methods.split(' ').map(name => {
    const start = text.search(new RegExp('^  (?:private )?(?:async )?' + name + '\\(', 'm'))
    assert.ok(start >= 0, name)
    return text.slice(start, text.indexOf('\n  }', start) + 4)
  })
  return load('class Page {\n' + parts.join('\n') + '\n}', 'Page', env)
}
function gate() {
  let open
  const wait = new Promise(resolve => { open = resolve })
  return { open, wait }
}

function host(overrides = {}) {
  const events = [], storage = new Map(), listeners = new Map(), timers = [], intervals = new Map()
  const eventHub = {
    on: (key, f) => listeners.set(key, f),
    off: (key, f) => { if (listeners.get(key) === f) listeners.delete(key) },
    emit: key => listeners.get(key)?.()
  }
  const AppStorage = { get: key => storage.get(key), setOrCreate: (key, v) => storage.set(key, v) }
  const m = name => async () => { events.push(name) }
  const deps = {
    hilog, AppStorage, UIAbility: class {}, BibKeyService: {}, LiteratureItem: {},
    ConfigurationConstant: { ColorMode: {} }, window: { WindowStageEventType: { SHOWN: 1, ACTIVE: 2 } },
    DBHelper: { configureBibKeys: noop, init: m('db'), cleanupAllExpiredArticles: m('retention') },
    PreferencesUtil: { init: m('prefs') },
    SecretStore: { init: m('ai') }, TranslateManager: { init: m('translate') },
    StorageService: {
      recoverInterruptedSwitch: m('recover'), activatePersistedPermission: m('permission'),
      cleanupOrphanedPrivateStorage: m('orphans')
    },
    BrowserTabManager: { init: m('browser') }, TabManager: { init: m('tabs') },
    TrashService: { cleanupExpired: async () => { events.push('trash'); return { deleted: 0 } } },
    FoldMonitor: { start: win => events.push('fold:' + win.id), stop: () => events.push('unfold') },
    setInterval: f => { intervals.set(1, f); return 1 }, clearInterval: id => intervals.delete(id),
    setTimeout: f => { timers.push(f); return timers.length },
    ...overrides
  }
  const Entry = load(source('entryability/EntryAbility'), 'EntryAbility', deps)
  const a = new Entry()
  a.context = { getApplicationContext: () => ({ setColorMode: noop }), eventHub }
  a.applySavedColorMode = noop
  const stage = (id, plans = []) => {
    const pending = [], pages = []
    return {
      id, pending, pages,
      on(_, f) { this.listener = f },
      off(_, f) { if (this.listener === f) this.listener = null },
      loadContent(page, done) {
        pages.push(page)
        const step = plans.shift()
        if (step === 'throw') throw Error('bad window')
        if (step === 'pending') pending.push(done)
        else if (step === 'error') done({ code: 1300002 })
        else done()
      }
    }
  }
  const flush = () => {
    let count = 0
    while (timers.length) {
      assert.ok(++count < 10, 'unbounded page retry')
      timers.shift()()
    }
  }
  const create = (w = stage('main'), want = {}) => {
    a.onCreate(want, {})
    a.onWindowStageCreate(w)
    return w
  }
  return { a, deps, events, storage, stage, create, timers, intervals, flush, eventHub, listeners }
}

for (const first of ['throw', 'error']) {
  test('a page ' + first + ' does not strand stores or reload a healthy workspace on resume', async () => {
    const h = host()
    const w = h.create(h.stage('pc', [first]))
    await tick()
    h.flush()
    assert.deepEqual(w.pages, ['pages/Index'])
    assert.equal(h.storage.get('prefsReady'), 1)
    assert.equal(h.storage.get('dbReady'), 0)
    assert.ok(!h.events.includes('permission'))
    h.a.onForeground()
    h.flush()
    await tick()
    assert.equal(h.storage.get('dbReady'), 1)
    assert.deepEqual(w.pages, ['pages/Index', 'pages/Index'])
    assert.equal(h.events.filter(e => e === 'fold:pc').length, 1)
    assert.ok(h.events.indexOf('recover') < h.events.indexOf('permission'))
    assert.ok(h.events.indexOf('permission') < h.events.indexOf('browser'))
    assert.ok(h.events.indexOf('browser') < h.events.indexOf('tabs'))
    h.a.onBackground()
    h.a.onForeground()
    h.a.onWindowStageCreate(w)
    h.flush()
    await tick()
    assert.equal(w.pages.length, 2)
    assert.equal(h.events.filter(e => e === 'db').length, 1)
    assert.equal(h.events.filter(e => e === 'tabs').length, 1)
    assert.ok(!h.events.includes('trash'))
  })
}

test('only one foreground retry, an independent fallback and one manual retry with a pending share', async () => {
  const h = host()
  const w = h.create(h.stage('pc', ['error', 'throw', 'ok', 'pending']),
    { action: 'ohos.want.action.sendData', parameters: { text: 'shared' } })
  h.a.onForeground()
  h.a.onBackground()
  h.flush()
  assert.equal(w.pages.length, 1)
  h.a.onForeground()
  h.flush()
  await tick()
  assert.deepEqual(w.pages, ['pages/Index', 'pages/Index', 'pages/StartupRecovery'])
  assert.equal(h.storage.get('pendingSmartImport'), '')
  h.eventHub.emit('citeora.retryStartup')
  h.eventHub.emit('citeora.retryStartup')
  assert.equal(w.pending.length, 1)
  w.pending[0]({ code: 0 })
  w.pending[0]({ code: 1 })
  h.flush()
  assert.equal(w.pages.length, 4)
  assert.equal(h.storage.get('pendingSmartImport'), 'shared')
  assert.equal(h.events.filter(e => e === 'db').length, 1)
})

test('permanently unavailable windows cannot trigger a reload loop', () => {
  const h = host()
  const w = h.create(h.stage('pc', Array(12).fill('error')))
  h.a.onForeground()
  h.flush()
  assert.deepEqual(w.pages, ['pages/Index', 'pages/Index', 'pages/StartupRecovery'])
  assert.equal(h.timers.length, 0)
  assert.ok(!h.events.includes('fold:pc'))
})

test('destroyed ability ignores late page and store results and releases subscriptions', async () => {
  const h = host()
  const hold = gate()
  h.deps.DBHelper.init = () => hold.wait
  const w = h.create(h.stage('old', ['pending']))
  h.a.onForeground()
  h.a.onWindowStageDestroy()
  h.a.onDestroy()
  hold.open()
  w.pending[0]()
  await tick()
  h.flush()
  assert.equal(h.storage.get('dbReady'), 0)
  assert.equal(h.storage.get('prefsReady'), 0)
  assert.equal(h.listeners.size, 0)
  assert.equal(h.intervals.size, 0)
  assert.equal(w.listener, null)
  assert.deepEqual(h.events, ['prefs', 'unfold'])
})

test('a replacement window wins a delayed load and retains storage, tabs and the new Want', async () => {
  const h = host()
  const old = h.create(h.stage('old', ['pending']))
  h.a.onForeground()
  await tick()
  h.a.onWindowStageDestroy()
  h.a.onNewWant({ action: 'ohos.want.action.sendData', parameters: { url: 'new' } }, {})
  h.a.onWindowStageCreate(h.stage('new'))
  old.pending[0]()
  await tick()
  assert.deepEqual(h.events.filter(e => e.startsWith('fold:')), ['fold:new'])
  assert.equal(h.storage.get('pendingSmartImport'), 'new')
  assert.equal(h.storage.get('dbReady'), 1)
  assert.equal(h.storage.get('prefsReady'), 1)
  for (const key of ['tabs', 'browser', 'db', 'prefs', 'recover', 'permission']) {
    assert.equal(h.events.filter(e => e === key).length, 1, key)
  }
})

for (const [dependency, method] of [
  ['DBHelper', 'init'], ['PreferencesUtil', 'init'], ['StorageService', 'recoverInterruptedSwitch'],
  ['BrowserTabManager', 'init'], ['TabManager', 'init']
]) {
  test(dependency + ' failure remains visible and can be retried without clearing library data', async () => {
    const h = host()
    const real = h.deps[dependency][method]
    h.deps[dependency][method] = async () => { throw Error('unavailable') }
    const w = h.create()
    h.a.onForeground()
    await tick()
    assert.match(h.storage.get('dbInitError'), /unavailable/)
    assert.ok(!h.events.includes('trash'))
    if (!dependency.includes('TabManager')) {
      assert.equal(h.storage.get('dbReady'), 0)
      assert.equal(h.storage.get('prefsReady'), 0)
      assert.equal(h.events.includes('browser'), false)
    }
    h.deps[dependency][method] = real
    h.eventHub.emit('citeora.retryStartup')
    h.eventHub.emit('citeora.retryStartup')
    await tick()
    assert.equal(h.storage.get('dbInitError'), '')
    assert.equal(h.storage.get('dbReady'), 1)
    assert.equal(h.events.filter(e => e === 'tabs').length, 1)
    assert.equal(w.pages.length, 1)
    assert.equal(h.intervals.size, 1)
  })
}

test('the idle sweep waits for a visible workspace, stops between phases and cannot outlive the ability', async () => {
  const h = host()
  h.create()
  h.a.onForeground()
  await tick()
  assert.ok(!h.events.includes('trash'))
  h.eventHub.emit('citeora.workspaceVisible')
  h.eventHub.emit('citeora.workspaceVisible')
  h.a.onBackground()
  await tick()
  assert.equal(h.events.filter(e => e === 'trash').length, 1)
  assert.ok(!h.events.includes('orphans'))
  h.a.onForeground()
  await tick()
  assert.deepEqual(h.events.slice(-3), ['trash', 'orphans', 'retention'])
  h.a.onDestroy()
  assert.equal(h.intervals.size, 0)
})

function uiFixture(active = 'pdf_42') {
  const WorkspaceTab = load(source('model/WorkspaceTab'), 'WorkspaceTab', { $r })
  const log = [], frames = [], storage = new Map()
  const AppStorage = { get: key => storage.get(key), setOrCreate: (k, v) => storage.set(k, v) }
  const PreferencesUtil = {
    getWorkspaceTabs: async () => [active === 'subscriptions' ? WorkspaceTab.subscription() : WorkspaceTab.reading(),
      WorkspaceTab.pdf(42, 'Sample'), WorkspaceTab.pdf(77, 'Other')],
    getActiveTabId: () => active,
    getSelectedNodeId: () => 'col_reading',
    getExpandedIds: () => ['root_library', 'col_9'],
    getSelectedFeedId: () => 0, getLayoutNumber: (key, fallback) => key === 'leftWidth' ? 287 : fallback,
    getIsLeftOpen: () => true, isFirstLaunch: () => false, getRightPaneMode: () => 'notes',
    setSelectedNodeId: id => log.push('node:' + id), setWorkspaceTabs: noop, setActiveTabId: noop
  }
  const DBHelper = { queryActiveLiteratureIds: async ids => new Set(ids) }
  const TabManager = load(source('services/WorkspaceSessionManager'), 'WorkspaceSessionManager',
    { WorkspaceTab, DBHelper, PreferencesUtil, hilog })
  const AfterWorkspaceFrame = load(index.slice(index.indexOf('class AfterWorkspaceFrame '), index.indexOf('@Entry')),
    'AfterWorkspaceFrame', { FrameCallback: class {} })
  const ui = { postFrameCallback: frame => frames.push(frame),
    getHostContext: () => ({ eventHub: { emit: action => log.push(action) } }) }
  const Page = component(index, 'aboutToAppear onPrefsReady onDbReady connectWorkspaceWhenReady ' +
    'onActiveTabChanged ensurePdfTabMounted syncMountedPdfTabs bumpSelectedNodeVersion ' +
    'onStartupVisibilityChanged scheduleVisibleWork onPendingSmartImport finishLaunchSignature aboutToDisappear', {
    hilog, TAG: 'test', DOMAIN: 0, AppStorage, PreferencesUtil, TabManager, WorkspaceTab, AfterWorkspaceFrame,
    RssArticle: class {}, LayoutMetrics: { sidebar: n => n, minCenter: () => 410 }
  })
  const page = () => Object.assign(new Page(), {
    prefsInitialized: false, selectedFeedId: 0, feedCount: 0, contentAreaWidth: 0, rssOffsets: new Map(),
    activeTabId: 'library', activeTabType: 'library', prefsReady: 1, dbReady: 1, tabBarVersion: 0,
    tabRestored: false, isFirstLaunch: false, playLaunchSignature: true, rssInBackground: false,
    pendingSmartImport: '', importRequest: 0, refreshTimerId: -1, workspaceRestoring: false,
    autoCloudSyncTimerId: -1, helpRequestTimerId: -1, workspaceMounted: false,
    getUIContext: () => ui, cancelLocalSearch: noop, clearArticleReadTimer: noop, expireClosed: noop,
    requestInitialStorageLocation: noop, rssVisibilityChanged: noop, openLibraryImport: s => log.push('share:' + s),
    loadPdfInspector: id => log.push('pdf:' + id), loadLocalArticles: () => log.push('local'),
    restoreSelectedLocalArticle: noop, loadAggregateFeedData: () => log.push('aggregate'),
    startLibraryMaintenanceWhenReady: () => log.push('maintenance'), startRssRefreshWhenReady: () => log.push('rss'),
    scheduleAutoCloudSync: (delay, open) => log.push('cloud:' + open)
  })
  return { page, log, frames, TabManager, PreferencesUtil, storage, ui }
}

for (const order of ['page first', 'stores first', 'session first', 'db last', 'preferences last']) {
  test('restores the active PDF, layout and context once with ' + order, async () => {
    const f = uiFixture(), p = f.page()
    if (order === 'page first' || order === 'preferences last') p.prefsReady = 0
    if (order === 'page first' || order === 'db last') p.dbReady = 0
    if (order.endsWith('last') || order === 'session first') await f.TabManager.init()
    p.aboutToAppear()
    if (order !== 'session first') assert.equal(p.tabRestored, false)
    p.prefsReady = 1
    p.onPrefsReady()
    if (!p.dbReady) assert.equal(p.tabRestored, false)
    p.dbReady = 1
    p.onDbReady()
    await f.TabManager.init()
    p.onDbReady()
    p.onPrefsReady()
    assert.equal(p.tabRestored, true)
    assert.equal(p.activeTabId, 'pdf_42')
    assert.equal(p.activeTabType, 'pdf')
    assert.deepEqual(p.mountedPdfTabs.map(t => t.id), ['pdf_42'])
    assert.deepEqual(f.TabManager.getTabs().map(t => t.id), ['col_reading', 'pdf_42', 'pdf_77'])
    assert.deepEqual(f.log, ['pdf:42', 'node:col_reading'])
    assert.equal(p.leftWidth, 287)
    assert.equal(p.rightPaneMode, 'notes')
    assert.equal(f.storage.get('selectedNodeVersion'), 1)
  })
}

test('a late sidebar restores expansion and the context selected by the active tab', () => {
  const f = uiFixture()
  const Tree = component(source('components/CollectionTree'),
    'aboutToAppear onPrefsReady onSelectedNodeVersionChanged rebuildExpandedIdSet', {
      hilog, DOMAIN: 0, TAG: '', ROOT_MY_LIBRARY: 'root_library', ROOT_SUBSCRIPTIONS: 'root_subscriptions',
      ROOT_WEBSITES: 'root_websites', PreferencesUtil: f.PreferencesUtil
    })
  const tree = Object.assign(new Tree(), { prefsReady: 1, selectedNodeVersion: 1, expandedIdSet: new Set(),
    isFeedNode: () => false, loadFeeds: noop, loadCollections: noop, loadWebsites: noop, rebuildVisibleNodes: noop })
  tree.aboutToAppear()
  assert.deepEqual(tree.expandedIds, ['root_library', 'col_9'])
  assert.equal(tree.selectedId, 'col_reading')
})

test('an aggregate subscription restore cannot depend on the not-yet-mounted sidebar feed count', async () => {
  const f = uiFixture('subscriptions'), p = f.page()
  p.aboutToAppear()
  await f.TabManager.init()
  assert.equal(p.feedCount, 0)
  assert.equal(p.tabRestored, true)
  assert.deepEqual(f.log, ['node:root_subscriptions', 'aggregate'])
})

test('replacing a restored page does not consume undo or detach the newer session listener', async () => {
  const f = uiFixture(), old = f.page(), current = f.page()
  old.aboutToAppear()
  await f.TabManager.init()
  const revision = f.TabManager.revision
  f.TabManager.closed = ['held']
  current.aboutToAppear()
  assert.equal(current.activeTabId, 'pdf_42')
  assert.deepEqual(f.TabManager.closed, ['held'])
  assert.equal(f.TabManager.revision, revision)
  old.aboutToDisappear()
  f.TabManager.activeTabId = 'pdf_77'
  f.TabManager.notifyActiveChanged()
  assert.equal(old.activeTabId, 'pdf_42')
  assert.equal(current.activeTabId, 'pdf_77')
  current.aboutToDisappear()
  assert.equal(f.TabManager.onActiveTabChangedCallback, null)
})

test('a share is delivered once after the foreground frame and the three background tasks run once', async () => {
  const f = uiFixture(), p = f.page()
  p.pendingSmartImport = 'paper'
  p.onPendingSmartImport()
  p.aboutToAppear()
  await f.TabManager.init()
  p.workspaceMounted = true
  p.scheduleVisibleWork()
  assert.equal(f.frames.length, 0)
  p.rssInBackground = true
  p.finishLaunchSignature()
  p.onStartupVisibilityChanged()
  assert.equal(f.frames.length, 0)
  assert.equal(p.pendingSmartImport, 'paper')
  p.rssInBackground = false
  p.onStartupVisibilityChanged()
  p.onStartupVisibilityChanged()
  assert.equal(f.frames.length, 1)
  p.rssInBackground = true
  f.frames.shift().onIdle(100)
  assert.equal(p.pendingSmartImport, 'paper')
  p.rssInBackground = false
  p.onStartupVisibilityChanged()
  f.frames.shift().onIdle(100)
  p.onStartupVisibilityChanged()
  f.frames.shift()?.onIdle(100)
  assert.deepEqual(f.log.slice(2), ['share:paper', 'citeora.workspaceVisible', 'maintenance', 'rss', 'cloud:true'])
  assert.equal(p.pendingSmartImport, '')
})

test('a pending frame cannot start background work on a disposed page', async () => {
  const f = uiFixture(), p = f.page()
  p.aboutToAppear()
  await f.TabManager.init()
  p.workspaceMounted = true
  p.playLaunchSignature = false
  p.scheduleVisibleWork()
  p.aboutToDisappear()
  f.frames.shift().onIdle(100)
  assert.deepEqual(f.log, ['pdf:42', 'node:col_reading'])
})

test('the recovery page is registered and the retry UI has all three resource variants', () => {
  const pages = JSON.parse(read('resources/base/profile/main_pages.json')).src
  assert.equal(pages[0], 'pages/Index')
  assert.ok(pages.includes('pages/StartupRecovery'))
  const recovery = source('pages/StartupRecovery') + source('components/StartupFailure')
  assert.match(recovery, /emit\('citeora.retryStartup'\)/)
  assert.doesNotMatch(recovery, /DBHelper|CloudSync|StorageService|WorkspaceSessionManager/)
  for (const locale of ['base', 'zh_CN', 'en_US']) {
    const strings = JSON.parse(read('resources/' + locale + '/element/string.json')).string
    for (const key of ['startup_window_failed','startup_library_failed','startup_session_failed','startup_retry_hint','btn_retry']) {
      assert.equal(strings.filter(x => x.name === key && x.value).length, 1, locale + ' ' + key)
    }
  }
})

test('a warm ability with a previous session can recover after the browser failed its first restore', async () => {
  const f = uiFixture(), page = f.page()
  await f.TabManager.init()
  page.dbReady = page.prefsReady = 0
  page.onDbInitError = component(index, 'onDbInitError', {}).prototype.onDbInitError
  const h = host({ TabManager: f.TabManager })
  const watchers = { prefsReady: 'onPrefsReady', dbReady: 'onDbReady',
    workspaceRestoring: 'connectWorkspaceWhenReady', dbInitError: 'onDbInitError' }
  h.deps.AppStorage.setOrCreate = (key, value) => {
    h.storage.set(key, value)
    if (!watchers[key] || page[key] === value) return
    page[key] = value
    page[watchers[key]]()
  }
  h.deps.BrowserTabManager.init = async () => { throw Error('browser failed') }
  h.create()
  page.aboutToAppear()
  h.a.onForeground()
  await tick()
  assert.equal(page.dbInitError, 'browser failed')
  assert.equal(page.tabRestored, false)
  h.deps.BrowserTabManager.init = async () => {}
  h.eventHub.emit('citeora.retryStartup')
  await tick()
  assert.equal(page.dbInitError, '')
  assert.equal(page.tabRestored, true)
  assert.equal(page.activeTabId, 'pdf_42')
  assert.deepEqual(f.log, ['pdf:42', 'node:col_reading'])
})

test('a delayed grant from the previous foreground must not invalidate a successful grant on resume', async () => {
  const h = host(), pause = gate()
  let calls = 0
  h.deps.StorageService.activatePersistedPermission = async () => {
    if (++calls === 1) {
      await pause.wait
      throw Error('background grant expired')
    }
    return true
  }
  h.create()
  h.a.onForeground()
  await tick()
  h.a.onBackground()
  h.a.onForeground()
  pause.open()
  await tick()
  assert.equal(calls, 2)
  assert.equal(h.storage.get('dbReady'), 1)
  assert.equal(h.storage.get('storageInitError'), '')
  assert.equal(h.events.filter(e => e === 'tabs').length, 1)
})

test('a share dialog failure preserves the payload and does not cancel maintenance or startup sync', async () => {
  const f = uiFixture(), p = f.page()
  p.aboutToAppear()
  await f.TabManager.init()
  p.playLaunchSignature = false
  p.workspaceMounted = true
  p.pendingSmartImport = 'one'
  p.showToast = noop
  p.openLibraryImport = () => { throw Error('window detached') }
  p.scheduleVisibleWork()
  f.frames.shift().onIdle(100)
  assert.equal(p.pendingSmartImport, 'one')
  assert.deepEqual(f.log.slice(-4), ['citeora.workspaceVisible', 'maintenance', 'rss', 'cloud:true'])
  p.openLibraryImport = s => f.log.push(s)
  p.onStartupVisibilityChanged()
  f.frames.shift().onIdle(100)
  assert.equal(p.pendingSmartImport, '')
  assert.equal(f.log.at(-1), 'one')
})

test('two overlapping abilities cannot migrate or reset the shared database at the same time', async () => {
  const h = host(), wait = gate()
  let opens = 0, busy = 0, peak = 0
  h.deps.DBHelper.init = async () => {
    peak = Math.max(peak, ++busy)
    try {
      if (++opens === 1) {
        await wait.wait
        throw Error('previous context gone')
      }
    } finally { busy-- }
  }
  h.create()
  h.a.onForeground()
  await tick()
  h.a.onDestroy()
  const next = new h.a.constructor()
  next.context = h.a.context
  next.applySavedColorMode = noop
  next.onCreate({}, {})
  next.onWindowStageCreate(h.stage('replacement'))
  next.onForeground()
  await tick()
  wait.open()
  await tick()
  assert.equal(peak, 1)
  assert.equal(opens, 2)
  assert.equal(h.storage.get('dbInitError'), '')
  assert.equal(h.storage.get('dbReady'), 1)
  assert.equal(h.events.filter(e => e === 'recover').length, 1)
  next.onDestroy()
})

test('a retired session blocked on PDF validation cannot publish to a replacement session', async () => {
  const WorkspaceTab = load(source('model/WorkspaceTab'), 'WorkspaceTab', { $r })
  let current = 42
  const wait = gate(), started = gate(), changes = []
  const PreferencesUtil = {
    getWorkspaceTabs: async () => [WorkspaceTab.reading(), WorkspaceTab.pdf(current, 'P')],
    getActiveTabId: () => 'pdf_' + current, getSelectedNodeId: () => 'col_reading'
  }
  const DBHelper = { queryActiveLiteratureIds: async ids => {
    if (ids.includes(42)) {
      started.open()
      await wait.wait
    }
    return new Set(ids)
  } }
  const S = load(source('services/WorkspaceSessionManager'), 'WorkspaceSessionManager',
    { WorkspaceTab, PreferencesUtil, DBHelper, hilog })
  S.setCallbacks(noop, () => changes.push(S.getActiveTabId()))
  const previous = S.init(() => current === 42)
  await started.wait
  current = 7
  await S.init(() => true)
  wait.open()
  await previous
  assert.deepEqual(changes, ['pdf_7'])
  assert.equal(S.getActiveTabId(), 'pdf_7')
  assert.deepEqual(S.getTabs().map(t => t.id), ['col_reading', 'pdf_7'])
})

test('an old browser view cannot release the replacement view callbacks', () => {
  const BrowserTabManager = load(source('services/BrowserTabManager'), 'BrowserTabManager', { hilog })
  BrowserTabManager.tabs = [{ id: 'bt_1' }]
  const View = component(source('components/BrowserView'), 'aboutToAppear aboutToDisappear',
    { BrowserTabManager, hilog, DOMAIN: 0, TAG: 'browser' })
  const create = () => Object.assign(new View(), {
    tabs: [], renderedTabs: [], refreshFromManager() { this.n++ }, n: 0
  })
  const old = create(), next = create()
  old.aboutToAppear()
  next.aboutToAppear()
  old.aboutToDisappear()
  BrowserTabManager.notifyActiveChanged()
  assert.equal(old.n, 1)
  assert.equal(next.n, 2)
  next.aboutToDisappear()
  assert.equal(BrowserTabManager.onTabsChangedCallback, null)
})

test('a website query finishing after the sidebar unmounted cannot repopulate it', async () => {
  const wait = gate()
  const Tree = component(source('components/CollectionTree'), 'loadWebsites aboutToDisappear',
    { DBHelper: { queryAllWebsites: async () => { await wait.wait; return [{id: 4}] } }, hilog, DOMAIN: 0, TAG: '' })
  let painted = 0
  const view = Object.assign(new Tree(), { websites: [], websiteLoadToken: 0, disposed: false,
    cancelDrag: noop, rebuildVisibleNodes: () => painted++ })
  const request = view.loadWebsites()
  view.aboutToDisappear()
  wait.open()
  await request
  assert.equal(painted, 0)
  assert.deepEqual(view.websites, [])
})

test('disposing the page while probing cannot start a stale automatic upload or maintenance pass', async () => {
  const wait = gate(), actions = []
  const env = {
    PreferencesUtil: { isCloudSyncConfigured: () => true, cloudTargetPrefix: () => 'local', getCloudPushBlockedUntil: () => 0,
      getLastLibraryMaintenance: () => 0, setLastLibraryMaintenanceAndWait: noop },
    DBHelper: { hasPendingCloudSyncEvents: async () => { await wait.wait; return true } },
    CloudSyncService: { isSyncInProgress: () => false, uploadArchive: async () => {
      actions.push('uploaded'); return { success: true, moreDownloads: true }
    }, cancelDeferredPullRetry: noop },
    StorageService: { syncLibraryStructure: async () => { actions.push('structure'); return true } },
    MigrationService: { needsMigration: async () => { await wait.wait; return false },
      integrityCheck: async () => { actions.push('integrity'); return [] } },
    AppStorage: { get: k => k === 'abilityContext' ? {} : false, setOrCreate: noop },
    setTimeout: () => { actions.push('scheduled');return 1 }, hilog, DOMAIN: 0, TAG: ''
  }
  const Page = component(index, 'runAutoCloudSync scheduleAutoCloudSync runLibraryMaintenance aboutToDisappear', env)
  const p = Object.assign(new Page(), { dbReady: 1, prefsReady: 1, autoCloudSyncTimerId: -1, refreshTimerId: -1,
    helpRequestTimerId: -1, initialStorageTimerId: -1, expireClosed: noop, cancelLocalSearch: noop, clearArticleReadTimer: noop })
  const pass = p.runAutoCloudSync(true)
  const maintenance = p.runLibraryMaintenance()
  p.aboutToDisappear()
  wait.open()
  await Promise.all([pass, maintenance])
  assert.deepEqual(actions, [])
})

test('a short or stalled idle budget cannot suppress startup tasks or duplicate a late frame', async t => {
  t.mock.timers.enable({ apis: ['setTimeout'] })
  const f = uiFixture(), p = f.page()
  p.aboutToAppear()
  await f.TabManager.init()
  p.playLaunchSignature = false
  p.workspaceMounted = true
  p.scheduleVisibleWork()
  assert.equal(f.log.includes('rss'), false)
  t.mock.timers.tick(700)
  assert.deepEqual(f.log.slice(-4), ['citeora.workspaceVisible', 'maintenance', 'rss', 'cloud:true'])
  f.frames.shift().onIdle(0)
  assert.equal(f.log.filter(e => e === 'maintenance').length, 1)
})

test('an external share waits for the first storage choice without obscuring the prompt', async () => {
  const f = uiFixture(), p = f.page()
  p.aboutToAppear()
  await f.TabManager.init()
  p.workspaceMounted = true
  p.showInitialStorage = true
  p.pendingSmartImport = 'initial'
  p.finishLaunchSignature()
  assert.equal(p.pendingSmartImport, 'initial')
  p.showInitialStorage = false
  p.scheduleVisibleWork()
  f.frames.shift().onIdle(100)
  assert.equal(p.pendingSmartImport, '')
  assert.equal(f.log.filter(v => v === 'share:initial').length, 1)
})

test('restoring saved browser tabs never writes a blank fallback to preferences', async () => {
  const saved = []
  const BrowserTab = load(source('model/BrowserTab'), 'BrowserTab', {})
  const PreferencesUtil = {
    getBrowserTabs: async () => [], getBrowserActiveTabId: () => 'old',
    setBrowserTabs: tabs => saved.push(tabs), setBrowserActiveTabId: id => saved.push(id)
  }
  const Browser = load(source('services/BrowserTabManager'), 'BrowserTabManager', { hilog, BrowserTab, PreferencesUtil })
  await Browser.init()
  assert.equal(Browser.getTabs().length, 1)
  assert.deepEqual(saved, [])
})

test('invalid old preference rows cannot hide valid PDF tabs or block browser startup', async () => {
  const WorkspaceTab = load(source('model/WorkspaceTab'), 'WorkspaceTab', { $r })
  const BrowserTab = load(source('model/BrowserTab'), 'BrowserTab', {})
  const Pref = load(source('utils/PreferencesUtil'), 'PreferencesUtil', { WorkspaceTab, BrowserTab, hilog })
  const rows = {
    workspaceTabs: [null, { type: 'collection', id: 1 }, { type: 'library', id: 'col_reading' },
      { type: 'pdf', id: 'pdf_6', articleId: 6, label: 'Paper' }],
    browser_tabs: [{ id: [7], url: 'https://invalid.example/' }, null, { id: 'bt_8', url: 'https://valid.example/' }]
  }
  Pref.prefs = { getSync: key => JSON.stringify(rows[key]) }
  assert.deepEqual((await Pref.getWorkspaceTabs()).map(x => x.id), ['col_reading', 'pdf_6'])
  assert.deepEqual((await Pref.getBrowserTabs()).map(x => x.id), ['bt_8'])
})

test('the citation dictionary works from the actual ability context and loads only on demand', () => {
  const reads = []
  const context = { resourceManager: { getRawFileContentSync(file) {
    reads.push(file)
    return read('resources/rawfile/' + file)
  } } }
  const journal = load(source('services/JournalAbbrevService'), 'JournalAbbrevService', {
    hilog, AppStorage: { get: key => key === 'abilityContext' ? context : undefined },
    util: { TextDecoder: { create: () => ({ decodeToString: text => text }) } }
  })
  assert.deepEqual(reads, [])
  const entries = JSON.parse(read('resources/rawfile/journal_abbreviations.json')).abbreviations
  const name = Object.keys(entries).find(title => entries[title] && entries[title] !== title)
  assert.equal(journal.lookup(name), entries[name])
  assert.equal(journal.lookup(name), entries[name])
  assert.deepEqual(reads, ['journal_abbreviations.json'])
})

for (const stopAt of ['read', 'persist', 'full']) {
  for (const newGrant of [true, false]) {
    test('stale ' + stopAt + ' permission cannot replace new grant=' + newGrant, async () => {
      const pause = gate(), started = gate()
      let old = true, probes = 0
      const grant = async stage => {
        if (old && stage === stopAt) {
          started.open()
          await pause.wait
          if (newGrant) throw Error('stale denial')
        } else if (!old && stage === 'read' && !newGrant) throw Error('current denial')
      }
      // Run the real permission flow. Only device grant and file APIs are mocked.
      const code = source('services/StorageService')
      const start = code.indexOf('  static async activatePersistedPermission(')
      assert.ok(start > 0)
      const permission = code.slice(start, code.indexOf('\n  }', start) + 4)
      const StorageService = load('class StorageService {\n' + permission + '\n}', 'StorageService', {
        hilog, DOMAIN: 0, TAG: 'test', canIUse: () => true,
        PreferencesUtil: { getStorageUri: () => 'file://test/root', getStorageNoPersist: () => false },
        fileShare: {
          OperationMode: { READ_MODE: 1, WRITE_MODE: 2, CREATE_MODE: 4, DELETE_MODE: 8 },
          activatePermission: ([p]) => grant(p.operationMode === 3 ? 'read' : 'full'),
          persistPermission: () => grant('persist')
        }
      })
      StorageService.isExternalStorage = () => true
      StorageService.recoverInterruptedSwitch = async () => {}
      StorageService.checkExternalStorageHealth = () => {
        probes++
        StorageService.externalPermissionHealthy = true
        return true
      }
      const h = host({ StorageService })
      h.create()
      h.a.onForeground()
      await started.wait
      h.a.onDestroy()
      old = false
      const b = new h.a.constructor()
      b.context = h.a.context
      b.applySavedColorMode = noop
      b.onCreate({}, {})
      b.onWindowStageCreate(h.stage('new'))
      b.onForeground()
      await tick()
      assert.equal(h.storage.get('dbReady'), 1)
      assert.equal(StorageService.externalPermissionHealthy, newGrant)
      pause.open()
      await tick()
      assert.equal(StorageService.externalPermissionHealthy, newGrant)
      assert.equal(h.storage.get('storageInitError'), newGrant ? '' : 'current denial')
      assert.equal(probes, newGrant ? 1 : 0)
      assert.equal(h.events.filter(x => x === 'tabs').length, 1)
      b.onDestroy()
    })
  }
}

test('a non-text share field cannot crash a cold start or hide a usable URL', async () => {
  const h = host()
  h.create(h.stage('share'), { action: 'ohos.want.action.sendData',
    parameters: { content: ['invalid'], url: 'https://example.org/paper' } })
  h.a.onForeground()
  await tick()
  assert.equal(h.storage.get('pendingSmartImport'), 'https://example.org/paper')
  assert.equal(h.storage.get('dbReady'), 1)
  h.a.onNewWant({ action: 'ohos.want.action.sendData', parameters: { text: { length: 8 } }, uri: 'file://doc' }, {})
  assert.equal(h.storage.get('pendingSmartImport'), 'file://doc')
  h.a.onDestroy()
})
