// Node 22.13+. Run the real sync publisher and overlay helpers entirely in memory.
const { test } = require('node:test')
const assert = require('node:assert/strict')
const { readFileSync } = require('node:fs')
const { join } = require('node:path')
const { stripTypeScriptTypes: strip } = require('node:module')
const read = name => readFileSync(join(__dirname, '../../entry/src/main/ets', name + '.ets'), 'utf8')
const service = strip(read('services/CloudSyncService')
  .replace(/^import [\s\S]*? from '[^'\r\n]+'\s*$/gm, '').replace(/^export /gm, ''))
const overlay = read('components/CloudSyncOverlay')
const Progress = Function(strip(overlay.slice(overlay.indexOf('class SyncProgress'), overlay.indexOf('@Component'))) +
  '\nreturn SyncProgress')()

function fixture(provider = 'huawei', kind = 'manual') {
  let time = 10000
  const snapshots = [], history = []
  const storage = {
    has: key => key === 'cloudTaskSnapshot',
    setOrCreate(key, value) {
      if (key === 'cloudTaskSnapshot') snapshots.push(value)
    }
  }
  const prefs = {
    getCloudProvider: () => provider,
    cloudTargetPrefix: () => provider + '|example|',
    appendCloudActivityLog: value => history.push(JSON.parse(value))
  }
  const sync = Function('AppStorage', 'PreferencesUtil', 'Date', service + '\nreturn CloudSyncService')(
    storage, prefs, class extends Date { static now() { return time } })
  sync.beginTask(kind)
  return { sync, latest: () => snapshots.at(-1), history, advance: ms => { time += ms } }
}

test('export reports records and version checks even when their counters overlap', () => {
  const { sync, latest, advance } = fixture()
  const report = (count, name, step) =>
    sync.exportProgress(1, count, 0, 8, name, undefined, undefined, undefined, step)
  report(1, 'Article A', 'records')
  const first = latest()
  assert.equal(first.step, 'export')
  assert.equal(first.substep, 'records')
  assert.equal(first.done, 1)
  assert.equal(first.total, 8)
  assert.equal(first.current, 'Article A')
  report(1, 'Version A', 'versions')
  // Subsequent callbacks cross the normal 200 ms throttle without real sleeps.
  advance(201)
  report(2, 'Version B', 'versions')
  assert.equal(latest().substep, 'versions')
  assert.equal(latest().current, 'Version B')
  assert.equal(latest().done, 2)
  assert.equal(first.current, 'Article A')
  report(8, 'Version H', 'versions')
  assert.equal(latest().done, 8)
  assert.equal(latest().total, 8)
})

test('package stages stay visible and the next phase clears stale export details', () => {
  const { sync, latest, advance } = fixture()
  for (const [stage, substep] of [[2, 'compress'], [3, 'copy'], [4, 'packageCheck']]) {
    advance(201)
    sync.exportProgress(stage)
    assert.equal(latest().step, 'export')
    assert.equal(latest().substep, substep)
  }
  sync.phase('push')
  assert.equal(latest().step, 'push')
  assert.equal(latest().substep, '')
})

for (const success of [true, false]) {
  test('finishing a ' + (success ? 'successful' : 'failed') + ' task clears the current title and keeps history private', () => {
    const { sync, latest, history } = fixture()
    sync.phase('export', 3, 7, 'Private document title', 'versions')
    assert.equal(latest().current, 'Private document title')
    assert.equal(latest().substep, 'versions')
    sync.finishTask({ success, deferred: false, message: '' })
    assert.ok(latest().ended)
    assert.equal(latest().success, success)
    assert.equal(latest().current, '')
    assert.equal(history.length, 1)
    assert.doesNotMatch(JSON.stringify([latest(), history]), /Private document title/)
  })
}

const huaweiPlan = ['prepare', 'pull', 'merge', 'pdfSweep', 'export', 'push', 'pdfUpload',
  'zipVerify', 'pdfDownload', 'verify']
for (const provider of ['huawei', 'webdav']) {
  test(provider + ' shows only stages belonging to the selected sync action', () => {
    const plan = kind => Progress.plan(fixture(provider, kind).latest())
    assert.deepEqual(plan('manual'), provider === 'huawei' ? huaweiPlan : huaweiPlan.filter(step => step !== 'zipVerify'))
    assert.deepEqual(plan('restore'), ['prepare', 'pull', 'merge'])
    assert.deepEqual(plan('confirmation'), ['prepare', 'verify'])
  })
}

test('PDF candidates checked are distinct from archives actually uploaded', () => {
  const { sync, latest } = fixture()
  sync.phase('pdfUpload', 61, 322)
  const text = Progress.summary(latest(), true)
  assert.match(text, /已检查/)
  assert.match(text, /\b61\b/)
  assert.match(text, /\b322\b/)
  assert.match(text, /剩余\D*261\b/)
  assert.doesNotMatch(text, /已上传\D*61\b|\b61\s*(?:个|份|篇|项)?\s*已上传/)
})

test('an unknown PDF queue size has no fabricated remaining count', () => {
  for (const total of [-1, 0]) {
    const { sync, latest } = fixture()
    sync.phase('pdfUpload', 61, total)
    const text = Progress.summary(latest(), true)
    assert.doesNotMatch(text, /(?:剩余|还剩)\s*[：:]?\s*-?\d|NaN|Infinity|\/\s*(?:-1|0)\b/)
  }
})

const status = Function('SyncProgress', strip('class Details { ' +
  overlay.slice(overlay.indexOf('private stepStatus('),overlay.indexOf('private stepColor(')) +
  ' }') + '\nreturn Details.prototype.stepStatus')(Progress)

test('a conflicting publication is not a successful upload during a re-pull', () => {
  const {sync,latest}=fixture()
  sync.publication({},'prepared')
  sync.phase('push')
  sync.phase('pull')
  const stages=['prepare','export','push','pull']
  assert.equal(status.call({task:latest(),steps:stages},'push'),'next')
  sync.finishTask({success:false,deferred:false,message:'conflict'})
  assert.equal(status.call({task:latest(),steps:stages},'push'),'stopped')
})

test('partial queues, skipped steps and future work have separate states', () => {
  const {sync,latest}=fixture()
  sync.phase('pdfSweep',3,10,'Example')
  sync.phase('export')
  const screen={task:latest(),steps:['prepare','pull','pdfSweep','export']}
  assert.equal(status.call(screen,'merge'),'skip')
  assert.equal(status.call(screen,'pdfSweep'),'partial')
  assert.equal(status.call(screen,'export'),'current')
  assert.equal(status.call(screen,'verify'),'next')
  sync.phase('pdfDownload',8,12)
  sync.phase('verify')
  assert.equal(status.call({task:latest(),steps:['pdfDownload','verify']},'pdfDownload'),'partial')
})

test('a local PDF issue does not invalidate independently confirmed packages', () => {
  const {sync,latest}=fixture()
  sync.phase('pdfUpload',0,3,'Local','pack')
  sync.fileIssue(8,'Local',1,0,false,false,true)
  sync.phase('pdfUpload',3,3)
  sync.phase('zipVerify',2,2,'','receipts')
  sync.phase('verify')
  sync.publication({},'confirmed')
  sync.finishTask({success:false,deferred:false,message:'retry attachment'})
  const screen={task:latest(),steps:['pdfUpload','zipVerify','verify']}
  assert.equal(latest().files[0].unconfirmedPdf,true)
  assert.equal(status.call(screen,'pdfUpload'),'issue')
  assert.equal(status.call(screen,'zipVerify'),'done')
  assert.equal(status.call(screen,'verify'),'issue')
})

test('directory events and rollback during a cloud restore replace completed item counts', () => {
  const {sync,latest}=fixture('huawei','restore')
  sync.mergeProgress(3,9,0,9)
  sync.mergeProgress(3,undefined,undefined,undefined,undefined,undefined,undefined,
    {phase:'external',completed:2,total:6,name:'One.pdf'})
  assert.equal(latest().current,'One.pdf')
  assert.match(Progress.summary(latest(),true),/剩余 4 项/)
  assert.match(Progress.activity(latest(),true),/复核/)
  sync.mergeProgress(4)
  assert.match(Progress.activity(latest(),true),/撤销/)
  assert.equal(Progress.percent(latest()),-1)
})

test('the last substep is published even if a slow file stops new callbacks', async () => {
  const {sync,latest}=fixture()
  sync.phase('export',1,12,'A','records')
  sync.phase('export',1,12,'A','versions')
  await new Promise(resolve=>setTimeout(resolve,250))
  assert.equal(latest().substep,'versions')
  sync.phase('export',2,12,'B','records')
  sync.finishTask({success:true,deferred:false,message:''})
  assert.equal(sync.taskTimer,-1)
  assert.equal(latest().current,'')
})
