'use strict'
// Exercise the production FileSync callback, receipt and presentation code.
// Never write a file or request a live cloud sync to simulate a device stop.
const { test } = require('node:test')
const assert = require('node:assert/strict')
const { readFileSync } = require('node:fs')
const { join } = require('node:path')
const { stripTypeScriptTypes: strip } = require('node:module')
const read = name => readFileSync(join(__dirname, '../../entry/src/main/ets', name + '.ets'), 'utf8')
const moduleSource = name => strip(read(name).replace(/^import [\s\S]*? from '[^'\r\n]+'\s*$/gm, '')
  .replace(/^export /gm, ''))
const feedback = Function(moduleSource('model/CloudSyncFailure') + '\nreturn CloudSyncFeedback')()
const service = moduleSource('services/CloudSyncService')
const overlay = read('components/CloudSyncOverlay')
const dialog = read('components/CloudSyncDialog')
const progress = Function(strip(overlay.slice(overlay.indexOf('class SyncProgress'), overlay.indexOf('@Component'))) +
  '\nreturn SyncProgress')()
function method(src, name) {
  const start = src.indexOf('private ' + name + '(')
  assert.ok(start >= 0, name)
  return src.slice(start, src.indexOf('\n  }', start) + 4)
}
const noop = () => {}
const done = { state: 4, error: 0 }
const hot = { state: 5, error: 7 }
const context = { cacheDir: '/cache' }

function fixture() {
  const f = { events: [hot], starts: 0, off: 0, commits: [], logs: [], zh: true, values: new Map([['cloudTaskSnapshot', {}]]) }
  class FileSync {
    on(_name, cb) { this.handler = cb }
    off() { f.off++ }
    async start() {
      f.starts++
      f.handler = this.handler
      for (const event of f.rounds?.shift() || f.events) this.handler(event)
    }
  }
  const env = {
    cloudSync: { FileSync, SyncState: { UPLOADING: 0, UPLOAD_FAILED: 1, DOWNLOADING: 2, DOWNLOAD_FAILED: 3, COMPLETED: 4, STOPPED: 5 } },
    AppStorage: { has: k => f.values.has(k), get: k => f.values.get(k), setOrCreate: (k, v) => f.values.set(k, v) },
    PreferencesUtil: {
      getCloudProvider: () => 'huawei', cloudTargetPrefix: () => 'device|', isAppLanguageZh: () => f.zh,
      setCloudPushedSha: noop, setCloudRemoteEtag: noop, setCloudLastForcedPullAt: noop,
      setCloudConnectedFlag: noop, setCloudLastSync: noop, setCloudLastSuccess: noop, setCloudLastPushAt: noop,
      appendCloudActivityLog: record => f.logs.push(JSON.parse(record))
    },
    CloudSyncFeedback: feedback, SyncProgress: progress, WebDavClient: class { static isStrongEtag() { return false } },
    HuaweiCloudClient: class {}, WebDavResponse: class { headers = {} }, LibraryTransferService: {},
    fs: { stat: async () => ({ size: 10, isFile: () => true }) },
    setTimeout: (cb, ms) => setTimeout(cb, ms === 5000 ? 0 : ms),
    hilog: { warn: noop, info: noop, error: noop }, $r: id => ({ id }),
    I18nUtil: { getString: (_, id) => id, format: (_, _id, a, b) => a + ' + ' + b },
    DBHelper: { completeCloudSyncEventsCreatedBefore: at => f.commits.push(at) }
  }
  const run = source => Function(...Object.keys(env), source)(...Object.values(env))
  f.sync = run(service + '\nreturn CloudSyncService')
  f.env = env
  f.recheck = Function('CloudSyncService', 'PreferencesUtil',
    strip('class Settings {\n' + method(dialog, 'recheckReceipt') + '\n}') + '\nreturn new Settings()')(
    f.sync, env.PreferencesUtil)
  Object.assign(f.sync, { clientFromConfig: () => ({}), zipHead: () => 'v1', mountedDigest: () => 'bytes',
    deviceName: () => 'test', removeItemZipStagingDirs: noop, removeTreeSafe: noop, syncProviderTransport: noop })
  f.latest = () => f.values.get('cloudTaskSnapshot')
  f.panel = run(strip('class View {\n' + ['titleText', 'showResult', 'confirmed', 'retryLabel', 'textFor', 'stepStatus']
    .map(n => method(overlay, n)).join('\n') + '\n' + method(dialog, 'formatActivityEntry') + '\n}') + '\nreturn new View()')
  Object.assign(f.panel, { label: r => r.id, getUIContext: () => ({ getHostContext: noop }) })
  f.check = async () => {
    await f.sync.checkPublication(f.latest())
    f.panel.task = f.latest()
    return f.latest()
  }
  f.sync.beginTask('manual')
  f.task = f.sync.activeTask
  f.stage = () => {
    const snapshot = { cloudItemCount: 323, cloudCollectionCount: 39, cloudTagCount: 1308, cloudMarkCount: 1,
      annotationRevisions: new Map(), contentSha: 'sha' }
    const sync = f.sync
    sync.pendingPublication = { target: f.task.target, started: 123, snapshot, tag: 'v1', digest: 'bytes',
      attachmentsComplete: !f.task.files.length }
    Object.assign(f.task, { merged: 323, pdfs: 346, canCheck: true })
    sync.publication(snapshot, 'unconfirmed')
    sync.phase('verify')
    sync.finishTask({ success: false, deferred: false, message: 'pending' })
    f.panel.task = f.latest()
  }
  return f
}

function sender() {
  const f = fixture()
  const response = { ok: true, headers: { etag: 'v1' }, body: new ArrayBuffer(10) }
  f.puts = 0
  f.rounds = [[done], [hot]]
  Object.assign(f.env.PreferencesUtil, {
    getCloudRemoteDir: () => '', getCloudRemoteEtag: () => '', getCloudPushBlockedUntil: () => 0,
    getCloudLastSuccessAt: () => 0, getCloudPushedSha: () => 'previous', isCloudSyncConfigured: () => false,
    getCloudPdfPulledTotal: () => 0, addCloudPdfPulledTotal: noop
  })
  Object.assign(f.env.LibraryTransferService, {
    importLibraryFile: async () => ({ success: true, imported: 0, merged: 323, attachments: 0, contentSha: 'remote' }),
    exportLibraryFile: async () => ({ success: true, contentSha: 'remote', cloudItemCount: 323,
      cloudMarkCount: 1, cloudTagCount: 1308, cloudCollectionCount: 39, annotationRevisions: new Map() })
  })
  Object.assign(f.env.DBHelper, { promoteAllReadSnapshots: noop, queryAllLiteratureItems: () => [],
    queryLiteratureItemsWithoutPdf: () => [] })
  Object.assign(f.sync, {
    clientFromConfig: () => ({ head: () => response }), ensureRemoteFolder: noop, ensureDirectory: noop,
    clearCloudConflictFlags: noop, pullArchiveWithFallback: async () => response, bufferDigest: () => 'bytes',
    putGuarded: () => { f.puts++; return response }, readAllBytes: () => response.body, isHuaweiSyncSwitchBlocked: () => false,
    downloadArchiveTo: () => true, uploadItemZips: () => 0,
    downloadItemZips: () => { f.sync.activeTask.pdfs = 346; return 346 }
  })
  return f
}

test('Full receive path shows the original thermal error in settings and the result, then only rechecks the receipt', async () => {
  const f = sender()
  const result = await f.sync.uploadArchive(context, noop)
  const receipt = f.latest()
  assert.equal(result.success, false)
  assert.match(result.message, /温度过高.*已下载 346 个 PDF.*检查确认/)
  assert.equal(receipt.message, result.message)
  assert.equal(receipt.canCheck, true)
  assert.equal(f.puts, 0)
  assert.deepEqual(f.commits, [])
  f.events = [done]
  const confirmed = await f.check()
  assert.equal(confirmed.success, true, confirmed.message)
  assert.equal(progress.confirmed(confirmed), 1671)
  assert.equal(confirmed.pdfs, 346)
  assert.equal(confirmed.merged, 323)
  assert.equal(f.puts, 0)
  assert.equal(f.starts, 3)
})

test('Fresh device with a stopped probe and no delivered archive explains the hold and never publishes', async () => {
  const f = sender()
  f.rounds = [[hot]]
  f.env.PreferencesUtil.getCloudPushedSha = () => ''
  f.sync.clientFromConfig = () => ({ head: () => null })
  f.sync.pullArchiveWithFallback = () => null
  f.sync.downloadItemZips = () => 0
  const result = await f.sync.uploadArchive(context, noop)
  assert.equal(result.deferred, true, result.message)
  assert.match(result.message, /设备温度过高.*重新同步.*已暂停上传/)
  assert.equal(f.latest().fileSyncFailure.step, 'prepare')
  assert.equal(f.puts, 0)
  assert.deepEqual(f.commits, [])
})

test('Settings check action opens only the same pending receipt and respects busy, draft and target changes', () => {
  const f = fixture()
  f.stage()
  const calls = []
  f.sync.checkPublication = t => calls.push(t)
  const ui = Object.assign(f.recheck, { task: f.latest(), hasDraft: () => ui.draft, taskOpen: false })
  for (const state of [{ draft: true }, { busyKind: 'syncing' }, { task: { ...f.latest(), target: 'another' } },
    { task: { ...f.latest(), canCheck: false } }, { task: { ...f.latest(), ended: 0 } }]) {
    Object.assign(ui, { task: f.latest(), draft: false, busyKind: '' }, state)
    ui.recheckReceipt()
    assert.equal(ui.taskOpen, false)
  }
  assert.deepEqual(calls, [])
  ui.task = f.latest()
  ui.recheckReceipt()
  assert.equal(ui.taskOpen, true)
  assert.deepEqual(calls, [f.latest()])
})

for (const [error, zh, en] of [[1, '网络不可用', 'Network unavailable'], [2, 'Wi-Fi 不可用', 'Wi-Fi unavailable'],
  [3, '低于 10%', 'below 10%'], [4, '低于 15%', 'below 15%'], [5, '华为云空间不足', 'Cloud storage'],
  [6, '本机存储空间不足', 'Device storage'], [7, '设备温度过高', 'temperature too high'], [8, '云服务暂时不可用', 'temporarily unavailable']]) {
  test('FileSync error ' + error + ' gives a specific reason and the available action in both languages', async () => {
    const f = fixture()
    f.stage()
    f.events = [{ state: 0, error: 0 }, { state: 2, error: 0 }, { state: 5, error }, done]
    for (const chinese of [true, false]) {
      f.zh = chinese
      const t = await f.check()
      const expected = chinese ? zh : en
      assert.ok(t.message.includes(expected), t.message)
      assert.ok(f.panel.titleText().includes(expected))
      assert.ok(t.message.includes(f.panel.retryLabel()))
      assert.match(t.message, /346/)
      assert.deepEqual(t.fileSyncFailure, { state: 5, error, step: 'verify' })
      assert.equal(t.success, false)
      assert.equal(t.canCheck, true)
      assert.equal(f.panel.showResult(), true)
      assert.equal(progress.confirmed(t), 0)
      assert.deepEqual(f.commits, [])
    }
    assert.equal(f.off, 2)
  })
}

for (const [state, name] of [[1, '文件上传失败'], [3, '文件下载失败'], [5, '系统已暂停文件同步']]) {
  test('Terminal state ' + state + ' does not invent a root cause for unknown or missing error codes', async () => {
    const f = fixture()
    f.stage()
    for (const error of [0, 987, undefined]) {
      f.events = [{ state, error }]
      const t = await f.check()
      assert.ok(t.message.startsWith(name))
      assert.match(t.message, /未提供具体原因/)
      assert.doesNotMatch(t.message, /温度|空间不足|电量|state=|error=/)
    }
  })
}

test('A thermal stop and multiple rechecks retain the original totals but only acknowledge the original cutoff once', async () => {
  const f = fixture()
  Object.assign(f.task, { uploadedZips: 5, queuedZips: 5, pdfConfirmed: 6, pdfChecked: 6, arranged: 3, imported: 9 })
  f.stage()
  const stopped = await f.check()
  assert.match(stopped.message, /温度过高.*已下载 346 个 PDF.*降温.*检查确认/)
  const again = await f.check()
  f.events = [done, hot]
  const success = await f.check()
  for (const t of [stopped, again, success]) {
    assert.deepEqual([t.uploadedZips, t.queuedZips, t.pdfConfirmed, t.pdfChecked, t.imported, t.merged, t.pdfs, t.arranged],
      [5, 5, 6, 6, 9, 323, 346, 3])
  }
  assert.equal(success.success, true)
  assert.equal(success.canCheck, false)
  assert.equal(success.fileSyncFailure, null)
  assert.equal(progress.confirmed(success), 1677)
  assert.deepEqual(f.commits, [123])
  assert.deepEqual(f.logs.map(x => x.pdfs), [346, 0, 0, 0])
  assert.deepEqual(f.logs.map(x => x.merged), [323, 0, 0, 0])
  assert.equal(f.logs.at(-1).fileSyncFailure, undefined)
  assert.doesNotMatch(success.message, /温度/)
})

test('Recheck after a cooling stop still rejects a changed archive without reusing a stale error', async () => {
  const f = fixture()
  f.stage()
  await f.check()
  f.events = [done]
  f.sync.mountedDigest = () => 'changed'
  const t = await f.check()
  assert.equal(t.canCheck, false)
  assert.equal(t.fileSyncFailure, null)
  assert.equal(t.success, false)
  assert.match(t.message, /核验.*重新同步/)
  assert.doesNotMatch(t.message, /温度/)
  assert.deepEqual(f.commits, [])
})

test('An automatic sync cannot take an open, checkable receipt away from the user', async () => {
  const f = fixture()
  f.stage()
  f.values.set('cloudTaskOpen', true)
  const current = f.latest()
  const result = await f.sync.uploadArchive(context, noop, false)
  assert.equal(result.deferred, true)
  assert.equal(f.latest(), current)
  assert.equal(f.starts, 0)
  f.events = [done]
  assert.equal((await f.check()).success, true)
})

test('Unavailable language settings cannot prevent a stop receipt or keep the sync lock held', async () => {
  const f = fixture()
  f.stage()
  f.env.PreferencesUtil.isAppLanguageZh = () => { throw Error('settings closed') }
  const t = await f.check()
  assert.equal(t.canCheck, true)
  assert.equal(f.sync.isSyncInProgress(), false)
  assert.match(t.message, /设备温度过高.*检查确认/)
  assert.equal(t.pdfs, 346)
  f.events = [done]
  assert.equal((await f.check()).success, true)
  assert.deepEqual(f.commits, [123])
})

test('A timed-out round ignores a late stop and does not contaminate a new task', async () => {
  const f = fixture()
  f.events = []
  assert.equal(await f.sync.waitForFileSyncRound(5, f.task), 'timeout')
  f.sync.beginTask('manual')
  f.handler(hot)
  assert.equal(f.task.fileSyncFailure, null)
  assert.equal(f.sync.activeTask.fileSyncFailure, null)
  assert.equal(f.off, 1)
})

test('Initial transport recovery drops the old stop before an unrelated problem in a later phase', async () => {
  const f = fixture()
  assert.equal(await f.sync.waitForFileSyncCompleted(500, f.task), false)
  assert.equal(f.task.fileSyncFailure.step, 'prepare')
  f.sync.phase('pull')
  f.sync.finishTask({ success: false, message: 'version changed' })
  assert.equal(f.latest().fileSyncFailure, null)
  assert.equal(f.latest().message, 'version changed')
})

test('Successful catalog confirmation keeps an unresolved package reason and offers package retry', async () => {
  const f = fixture()
  f.sync.phase('zipVerify')
  await f.sync.waitForFileSyncRound(500, f.task)
  f.sync.fileIssue(3, 'hidden-paper.pdf', 1)
  f.stage()
  f.events = [done]
  const t = await f.check()
  assert.equal(t.publication, 'confirmed')
  assert.equal(t.deferred, true)
  assert.equal(t.fileSyncFailure.step, 'zipVerify')
  assert.match(t.message, /温度过高.*重试失败项/)
  assert.ok(t.message.includes(f.panel.retryLabel()))
  assert.deepEqual(f.commits, [])
  assert.doesNotMatch(JSON.stringify(f.logs), /hidden-paper|device\||\.pdf|温度/)
})

test('A device-level stop suspends bulk retries without dropping an unattempted file', async () => {
  const f = fixture()
  for (let i = 1; i <= 7; i++) f.sync.fileIssue(i, 'private-' + i, 1)
  f.task.publication = 'confirmed'
  f.sync.finishTask({ success: false, message: '' })
  f.sync.uploadItemZips = async (_ctx, _client, _count, id) => {
    f.sync.phase('zipVerify')
    await f.sync.waitForFileSyncRound(500, f.sync.activeTask)
    f.sync.fileIssue(id, 'private-' + id, 1)
    throw Error('package pending')
  }
  await f.sync.retryAttachment(context, f.latest())
  const t = f.latest()
  assert.equal(f.starts, 1)
  assert.equal(t.pdfChecked, 7)
  assert.deepEqual(t.files.map(x => x.itemId).sort(), [1, 2, 3, 4, 5, 6, 7])
  assert.match(t.message, /设备温度过高/)
  assert.doesNotMatch(JSON.stringify(f.logs), /private-/)
})

test('History describes the failed phase and can change language without storing free-form data', async () => {
  const f = fixture()
  f.stage()
  await f.check()
  const log = f.logs.at(-1)
  const entry = '1700000000000|' + JSON.stringify(log)
  assert.match(f.panel.formatActivityEntry(entry), /检查确认.*\n确认同步结果 · 设备温度过高/)
  assert.doesNotMatch(f.panel.formatActivityEntry(entry), /0 \+ 0|PDF 0/)
  f.zh = false
  assert.match(f.panel.formatActivityEntry(entry), /Confirm sync · Device temperature too high/)
  assert.match(f.panel.formatActivityEntry('1700000000000|legacy'), /legacy/)
  assert.doesNotMatch(entry, /hidden|bytes|device\||temperature|温度|message/)
})

test('Recovery advice is visible before the receipt grid and codes stay in expanded details', () => {
  const receipt = overlay.slice(overlay.indexOf('private receiptPanel()'), overlay.indexOf('private issueRow('))
  assert.ok(receipt.indexOf('Text(this.task.message)') > 0)
  assert.ok(receipt.indexOf('Text(this.task.message)') < receipt.indexOf('this.receiptRow('))
  assert.match(receipt, /本机已下载 PDF/)
  assert.match(receipt, /if \(this.task.pdfChecked > 0\)/)
  assert.doesNotMatch(receipt, /state=|error=/)
  assert.match(overlay, /state=' \+ this.task.fileSyncFailure.state \+ ' · error='/)
  assert.match(dialog, /this.task.fileSyncFailure && !this.statusText && !this.busyKind/)
})

for (const kind of ['queued', 'no-PDF', 'alternate', 'recheck']) {
  test('Huawei background requests remain separate from confirmed files and catalog writes: ' + kind, async () => {
    const f = fixture()
    const client = new f.env.HuaweiCloudClient()
    f.env.DBHelper.queryLiteratureItemsWithoutPdf = () => [{ id: 1, title: 'private' }]
    Object.assign(f.sync, {
      dbRemotePath: k => k, ensureDirectory: noop, identityKeyFor: () => 'key',
      fetchItemZip: async (_ctx, _client, _item, _key, _local, _transfer, queue) => {
        if (kind !== 'no-PDF') queue.push('private-path')
        return kind === 'alternate' ? { success: true, attachments: 2 } : null
      },
      queueCloudFileDownloads: (_ctx, _client, queue) => queue.length,
      notifyPulledPdfs: count => { f.task.pdfs += count }
    })
    await f.sync.downloadItemZips(context, client, 50)
    let t
    if (kind === 'recheck') {
      f.stage()
      f.events = [done]
      t = await f.check()
      assert.equal(t.pdfs, 346)
    } else {
      f.task.publication = 'confirmed'
      f.sync.phase('verify')
      const receipt = { success: true, deferred: false, message: 'catalog confirmed' }
      f.sync.finishTask(receipt)
      assert.equal(receipt.deferred, false)
      t = f.latest()
      assert.equal(t.pdfs, kind === 'alternate' ? 2 : 0)
    }
    f.panel.task = t
    const pending = kind === 'queued' || kind === 'recheck'
    assert.equal(t.downloadRequests, pending ? 1 : 0)
    assert.equal(t.deferred, pending)
    assert.equal(progress.percent(t), pending ? -1 : 100)
    if (pending) {
      assert.match(f.panel.titleText(), /文库已确认，附件待复核/)
      assert.match(t.message, /1 个后台下载请求.*重新同步/)
      assert.equal(f.panel.stepStatus('verify'), 'done')
      assert.equal(f.panel.stepStatus('pdfDownload'), 'waiting')
      assert.match(f.panel.formatActivityEntry('1700000000000|' + JSON.stringify(f.logs.at(-1))), /后台下载请求 1/)
    } else {
      assert.equal(t.message, 'catalog confirmed')
    }
    assert.doesNotMatch(JSON.stringify(f.logs), /private/)
  })
}
