'use strict'
// node --test tools/regression/restore-directory-ui.cjs
const {test} = require('node:test')
const assert = require('node:assert/strict')
const {readFileSync} = require('node:fs')
const {join} = require('node:path')
const {stripTypeScriptTypes} = require('node:module')

const read = path => readFileSync(join(__dirname, '../../entry/src/main', path), 'utf8')
function load(path, names, env = {}) {
  const body = read('ets/' + path + '.ets')
    .replace(/^import \{[^}]*\} from [^\n]+/gm, '').replace(/^export /gm, '')
  return Function(...Object.keys(env), stripTypeScriptTypes(body) + '\nreturn {' + names + '}')(...Object.values(env))
}
const {I18nUtil} = load('utils/I18nUtil', 'I18nUtil')
const $r = path => ({id: path.split('.').pop()})
function context(locale) {
  const strings = JSON.parse(read('resources/' + locale + '/element/string.json')).string
  const resources = new Map(strings.map(({name, value}) => [name, value]))
  return {resourceManager: {getStringSync: key => resources.get(key)}}
}
const ctx = context('zh_CN')
function fixture(kind = 'citeora') {
  const state = new Map()
  const history = []
  const AppStorage = {get: key => state.get(key), setOrCreate(key, value) {
    state.set(key, value)
    if (key === 'transferSnapshot') history.push(value)
  }}
  let now = 1000000
  const {LibraryTransferTask: task, TransferSnapshot} = load('services/LibraryTransferTask',
    'LibraryTransferTask, TransferSnapshot', {
      I18nUtil, $r, AppStorage, Date: {now: () => now},
      LibraryTransferService: {clearImportProgress() {}},
      CloudSyncService: {withLibraryTransfer: (_, work) => work()}
    })
  const live = Object.assign(new TransferSnapshot(), {kind, started: now})
  const report = task.observe(live, () => history.push(structuredClone(live)))
  return {task, live, report, history, state, advance: () => {now += 60000}}
}
function directory(report, phase, completed, total, name = '') {
  report(3, undefined, undefined, undefined, undefined, undefined, undefined, {phase, completed, total, name})
}
const result = {success: true, imported: 6, merged: 1, attachments: 2, failed: 0, missingAttachments: 0, message: 'ok'}

test('directory work uses independent counts, localized phases and only the current basename', () => {
  const {task, report, history} = fixture()
  report(2, 7, 2, 7, 'article')
  report(3, 7, 2, 7)
  assert.equal(task.percent(history.at(-1)), -1)
  const phases = ['folders', 'mirror', 'trash', 'verify', 'cleanup', 'external', 'finalize', 'primary', 'commit']
  for (const phase of phases) {
    directory(report, phase, 11, 40, phase === 'commit' ? '' : 'file:///private/source/entry.pdf')
    const s = history.at(-1)
    assert.equal(s.directory?.phase, phase)
    assert.deepEqual([s.step, s.items, s.files, s.total], [3, 7, 2, 7])
    assert.equal(s.current, phase === 'commit' ? '' : 'entry.pdf')
    assert.equal(task.percent(s), phase === 'commit' ? -1 : 27)
  }
  for (const locale of ['base', 'zh_CN', 'en_US']) {
    const host = context(locale)
    const labels = history.slice(-phases.length).map(s => {
      const text = task.counts(s, host)
      assert.doesNotMatch(text, /private|%s|undefined/)
      if (s.directory.phase !== 'commit') {
        assert.match(text, /\b11\b/)
        assert.match(text, /\b40\b/)
      }
      const label = host.resourceManager.getStringSync(task.stage(s).id)
      assert.ok(label, locale + ' ' + s.directory.phase)
      return label + ' ' + text
    })
    assert.equal(new Set(labels).size, phases.length, locale)
  }
})

test('rapid events are coalesced without losing the first, final or phase-change updates', () => {
  const {task, report, history, advance} = fixture()
  report(3, 7, 2, 7)
  directory(report, 'mirror', 0, 1000)
  const start = history.at(-1)
  assert.equal(task.percent(start), 0)
  directory(report, 'mirror', 0, 1000, 'C:\\local\\first.pdf')
  assert.equal(history.at(-1).current, 'first.pdf')
  for (let i = 1; i < 800; i++) directory(report, 'mirror', i, 1000, 'file-' + i)
  assert.ok(history.length < 800)
  advance()
  directory(report, 'mirror', 800, 1000, 'updated')
  assert.equal(task.percent(history.at(-1)), 80)
  directory(report, 'mirror', 1000, 1000)
  assert.equal(history.at(-1).directory.completed, 1000)
  assert.equal(task.percent(history.at(-1)), -1)
  directory(report, 'verify', 1, 4)
  assert.equal(task.percent(history.at(-1)), 25)
  assert.equal(start.directory.completed, 0)
})

test('empty libraries, unknown or exceeded totals never show a percentage', () => {
  for (const [done, total] of [[0, 0], [9, -1], [9, 8], [8, 8], [1, NaN], [1, Infinity]]) {
    const {task, live, report} = fixture()
    report(3, 0, 0, 0)
    directory(report, 'mirror', done, total)
    assert.equal(task.percent(live), -1, String(total))
    assert.doesNotMatch(task.counts(live, ctx), /NaN|Infinity/)
  }
})

test('minimized imports publish fresh snapshots, finish once and ignore late callbacks', async () => {
  const {task, state, history} = fixture()
  let dispatch, finish
  const pending = task.run('citeora', 'library.citeora', ctx, progress => {
    dispatch = progress
    progress(3, 7, 2, 7)
    return new Promise(resolve => {finish = resolve})
  })
  state.set('transferTaskOpen', false)
  directory(dispatch, 'mirror', 13, 20, 'paper.pdf')
  const before = state.get('transferSnapshot')
  assert.equal(task.percent(before), 65)
  directory(dispatch, 'commit', 0, 1)
  assert.equal(state.get('transferTaskOpen'), false)
  assert.equal(task.percent(state.get('transferSnapshot')), -1)
  assert.equal(before.current, 'paper.pdf')
  finish(result)
  await pending
  const after = history.at(-1)
  assert.equal(task.percent(after), 100)
  assert.ok(!after.directory)
  assert.equal(after.current, '')
  assert.equal(state.get('transferBusy'), false)
  directory(dispatch, 'verify', 1, 2)
  assert.equal(history.at(-1), after)
})

for (const rollback of [true, false]) {
  test('failed directory work clears transient state, rollback = ' + rollback, async () => {
    const {task, history, state} = fixture()
    await task.run('citeora', 'archive', ctx, async report => {
      report(3, 7, 2, 7)
      directory(report, 'verify', 1, 2, 'pending.pdf')
      if (!rollback) throw Error('write failed')
      report(4)
      directory(report, 'commit', 0, 1)
      return {...result, success: false, failed: 1, message: 'rolled back'}
    })
    assert.ok(history.some(s => task.percent(s) === 50))
    if (rollback) {
      const undo = history.at(-2)
      assert.ok(undo.rollingBack)
      assert.equal(undo.step, 3)
      assert.ok(!undo.directory)
      assert.equal(undo.current, '')
      assert.equal(task.counts(undo, ctx), '')
      assert.equal(task.percent(undo), -1)
    }
    const end = history.at(-1)
    assert.equal(end.result, rollback ? 'rolled back' : 'write failed')
    assert.equal(task.percent(end), -1)
    assert.ok(!end.directory)
    assert.equal(end.current, '')
    assert.equal(state.get('transferBusy'), false)
  })
}

test('a disposed observer cannot abort directory processing', () => {
  const {task, live} = fixture()
  let calls = 0
  const report = task.observe(live, () => {calls++; throw Error('disposed')})
  directory(report, 'mirror', 1, 4)
  assert.ok(calls > 0)
  directory(report, 'external', 1, 2)
  assert.equal(task.percent(live), 50)
  assert.equal(live.directory.phase, 'external')
})

test('preview and export retain their own step-three semantics', () => {
  const preview = fixture('preview')
  preview.report(2, 1, 2, 4)
  assert.equal(preview.task.percent(preview.live), 25)
  preview.report(3, 4, 2, 4)
  assert.equal(preview.task.percent(preview.live), -1)
  directory(preview.report, 'verify', 1, 2)
  assert.ok(!preview.live.directory)
  assert.equal(preview.task.percent(preview.live), -1)
  const output = fixture('export')
  output.report(3, 4, 2, 4, undefined, 1024, 4096, {phase: 'mirror', completed: 1, total: 2, name: 'bad'})
  assert.ok(!output.live.directory)
  assert.equal(output.task.percent(output.live), 25)
  assert.match(output.task.counts(output.live, ctx), /KiB/)
  output.report(4)
  assert.equal(output.live.step, 4)
  assert.equal(output.live.rollingBack, false)
  assert.equal(output.task.percent(output.live), -1)
})

test('folder creation, mirror cleanup, imported copies and matched primary PDFs share step four only', async () => {
  const {task, history} = fixture()
  await task.run('citeora', 'archive', ctx, async report => {
    report(3, 7, 2, 7)
    directory(report, 'folders', 1, 4, 'Collection')
    directory(report, 'cleanup', 2, 5, 'mirror.pdf')
    directory(report, 'finalize', 1, 2, 'copy.pdf')
    directory(report, 'primary', 3, 4, 'primary.pdf')
    directory(report, 'commit', 0, -1)
    return result
  })
  const steps = history.filter(s => s.directory)
  assert.deepEqual(steps.map(s => s.directory.phase), ['folders', 'cleanup', 'finalize', 'primary', 'commit'])
  assert.deepEqual(steps.map(s => task.percent(s)), [25, 40, 50, 75, -1])
  assert.deepEqual(steps.map(s => s.current), ['Collection', 'mirror.pdf', 'copy.pdf', 'primary.pdf', ''])
  assert.ok(steps.every(s => s.step === 3 && s.stepTimes.length === 4))
  assert.equal(new Set(steps.map(s => task.stage(s).id)).size, steps.length)
  assert.equal(task.percent(history.at(-1)), 100)
})

// A long copy can leave a progress stream silent after a burst. Advance a
// virtual scheduler without reporting another file or waiting in real time.
function scheduledObserver(publish) {
  let now = 1000000, id = 0
  const timers = new Map()
  const {LibraryTransferTask: task, TransferSnapshot} = load('services/LibraryTransferTask',
    'LibraryTransferTask, TransferSnapshot', {
      Date: {now: () => now},
      setTimeout(callback, delay) {
        timers.set(++id, {callback, at: now + delay})
        return id
      },
      clearTimeout: key => timers.delete(key)
    })
  const live = Object.assign(new TransferSnapshot(), {kind: 'citeora', started: now})
  const report = task.observe(live, () => publish(structuredClone(live)))
  function advance() {
    const until = now + 60000
    let calls = 0
    while (timers.size) {
      const [key, timer] = [...timers].sort((a, b) => a[1].at - b[1].at)[0]
      if (timer.at > until) break
      assert.ok(++calls < 10000, 'timer loop')
      timers.delete(key)
      now = timer.at
      timer.callback()
    }
    now = until
  }
  report(3, 7, 2, 7)
  directory(report, 'mirror', 0, 3)
  directory(report, 'mirror', 0, 3, 'first.pdf')
  directory(report, 'mirror', 1, 3, 'first.pdf')
  directory(report, 'mirror', 1, 3, 'slow.pdf')
  return {live, task, report, advance}
}

test('a slow next file is published after a burst even without another progress event', () => {
  const history = []
  const {advance, task} = scheduledObserver(snapshot => history.push(snapshot))
  advance()
  assert.equal(history.at(-1).current, 'slow.pdf')
  assert.equal(history.at(-1).directory.completed, 1)
  assert.equal(task.percent(history.at(-1)), 33)
  const count = history.length
  advance()
  assert.equal(history.length, count)
})

test('a trailing notification cannot overwrite a phase change, completion, rollback or ended task', () => {
  for (const stop of ['phase', 'complete', 'rollback', 'ended']) {
    const history = []
    const {report, live, advance} = scheduledObserver(snapshot => history.push(snapshot))
    if (stop === 'phase') directory(report, 'verify', 0, 3)
    if (stop === 'complete') directory(report, 'mirror', 3, 3, 'last.pdf')
    if (stop === 'rollback') report(4)
    if (stop === 'ended') live.ended = live.started + 1
    const count = history.length
    advance()
    assert.equal(history.length, count, stop)
  }
})

test('a transient observer error during the trailing refresh cannot stop later phases', () => {
  const history = []
  const {report, advance} = scheduledObserver(snapshot => {
    history.push(snapshot)
    if (snapshot.current === 'slow.pdf') throw Error('view closed')
  })
  advance()
  assert.equal(history.at(-1).current, 'slow.pdf')
  directory(report, 'external', 1, 3, 'next.pdf')
  assert.equal(history.at(-1).directory.phase, 'external')
})
