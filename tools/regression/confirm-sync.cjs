'use strict'
// Run with node --test tools/regression/confirm-sync.cjs. Reuse the existing
// provider boundaries. No live account, credentials or device files are used.
const {test} = require('node:test')
const assert = require('node:assert/strict')
const {readFileSync} = require('node:fs')
const {join} = require('node:path')
const {stripTypeScriptTypes} = require('node:module')
const read = name => readFileSync(join(__dirname, name), 'utf8')
const helpers = read('cloud-refresh.cjs')
const {fixture, context} = Function('require', '__dirname',
  helpers.slice(0, helpers.indexOf("for (const kind of ['auto'")) + '\nreturn {fixture,context}')(require, __dirname)
const overlay = read('../../entry/src/main/ets/components/CloudSyncOverlay.ets')
const progress = Function(stripTypeScriptTypes(overlay.slice(overlay.indexOf('class SyncProgress'),
  overlay.indexOf('@Component'))) + '\nreturn SyncProgress')()
const noop = () => {}

test('Published totals come from the actual JSONL, deduplicating a shared tag and counting marks separately', async t => {
  const code = read('cloud-organize.cjs')
  const peer = Function('require','__dirname',code.slice(0,code.indexOf("test('cloud JSONL")) +
    '\nreturn peer')(require,__dirname)
  const a = peer(t)
  a.add({doi:'10.10/first'})
  a.add({doi:'10.10/second'})
  a.db.insertCollection('Group')
  a.run("INSERT INTO tags(name) VALUES ('Shared')")
  a.run('INSERT INTO article_tags VALUES (1,1), (2,1)')
  a.state.revision = 10
  a.state.annotations = '[{"id":1},{"id":2}]'
  const result = await a.transfer.exportLibrary('root',{},0,false,undefined,undefined,true)
  assert.equal(result.success,true,result.message)
  assert.deepEqual([result.cloudItemCount,result.cloudMarkCount,result.cloudTagCount,result.cloudCollectionCount],[2,2,1,1])
})

test('Confirmation panel uses measured breakpoints and leaves no artificial fold margin', () => {
  const split = Function(stripTypeScriptTypes('class Overlay { ' + overlay.slice(overlay.indexOf('private splitReview('),
    overlay.indexOf('private selectReview(')) + ' }') + '\nreturn new Overlay')()
  for (const [width,expanded,expected] of [[360,false,false],[600,true,false],[700,true,true],[768,false,true],[1366,false,true]]) {
    Object.assign(split,{windowWidth:width,fold:{expanded}})
    assert.equal(split.splitReview(),expected)
  }
  assert.doesNotMatch(overlay,/\.margin\([^\r\n]*fold\.expanded/)
})

test('Terminal FileSync states release the listener and timer even on a synchronous start failure', async () => {
  const cloud = read('cloud.cjs')
  const load = Function('require','__dirname',cloud.slice(0, cloud.indexOf("test('a missing second PDF")) +
    '\nreturn load')(require,__dirname)
  for (const mode of ['throw','reject','complete','stop','timeout']) {
    let off = 0, cleared = 0
    class FileSync {
      on(_key,handler) { this.handler = handler }
      off() { off++ }
      start() {
        if (mode === 'throw') throw Error('offline')
        if (mode === 'reject') return Promise.reject(Error('offline'))
        if (mode !== 'timeout') this.handler({state:mode})
        return Promise.resolve()
      }
    }
    const sync = load('CloudSyncService',{cloudSync:{FileSync,SyncState:{COMPLETED:'complete',STOPPED:'stop'}},
      hilog:{warn:noop}, clearTimeout:handle=>{cleared++;clearTimeout(handle)}})
    const verdict = await sync.waitForFileSyncRound(5)
    assert.equal(verdict,mode === 'timeout' ? 'timeout' : mode === 'complete' ? 'completed' : 'failed',mode)
    assert.equal(off,1)
    assert.equal(cleared,1)
  }
})

function pipeline(provider = 'huawei') {
  const f = fixture()
  f.verdict = 'completed'
  f.mounted = 'bytes'
  f.ack = []
  f.puts = []
  f.target = provider + '|one|'
  Object.assign(f.prefs, {
    getCloudProvider: () => provider, cloudTargetPrefix: () => f.target,
    getCloudPushedSha: () => 'previous', isAppLanguageZh: () => true,
    setCloudPushedSha: sha => f.ack.push('sha:' + sha), setCloudRemoteEtag: tag => f.ack.push('tag:' + tag),
    setCloudLastForcedPullAt: () => f.ack.push('pulled'), setCloudLastSuccess: () => f.ack.push('success'),
    setCloudLastSync: () => f.ack.push('time'), setCloudLastPushAt: () => f.ack.push('push')
  })
  Object.assign(f.sync, {
    bufferDigest: () => 'bytes', mountedDigest: () => f.mounted, zipHead: () => 'A',
    waitForFileSyncCompleted: () => true, waitForFileSyncRound: () => f.verdict,
    putGuarded: (...args) => { f.puts.push(args); return f.response }
  })
  f.transfer.exportLibraryFile = () => ({
    success: true, contentSha: 'updated', annotationRevisions: new Map([[4,33]]),
    cloudItemCount: 2, cloudMarkCount: 3, cloudTagCount: 5, cloudCollectionCount: 7
  })
  f.db.completePublishedAnnotations = revisions => f.ack.push('marks:' + revisions.get(4))
  f.db.completeCloudSyncEventsCreatedBefore = () => f.ack.push('queue')
  f.run = () => f.sync.uploadArchive(context, noop)
  f.last = () => f.snapshots.at(-1)
  return f
}

for (const scenario of ['timeout', 'failed', 'changed bytes', 'changed tag', 'offline', 'changed account']) {
  test('Huawei ' + scenario + ' leaves publication, annotation, queue and success watermarks intact', async () => {
    const f = pipeline()
    if (scenario === 'timeout' || scenario === 'failed') f.verdict = scenario
    if (scenario === 'changed bytes') f.mounted = 'other'
    if (scenario === 'changed tag') {
      let heads = 0
      f.sync.zipHead = () => ++heads === 1 ? 'A' : 'B'
    }
    if (scenario === 'offline') f.sync.zipHead = () => { throw Error('offline') }
    if (scenario === 'changed account') {
      f.sync.waitForFileSyncRound = () => { f.target = 'other|'; return 'completed' }
    }
    const r = await f.run()
    assert.equal(f.puts.length, 1, r.message)
    assert.equal(f.puts[0][5], 'bytes')
    assert.equal(r.success, false)
    assert.deepEqual(f.ack, [])
    assert.equal(f.sync.isSyncInProgress(), false)
    assert.equal(progress.measured(f.last()), 17)
    assert.equal(progress.confirmed(f.last()), 0)
    assert.equal(progress.percent(f.last()), -1)
    if (scenario !== 'changed account') {
      assert.equal(f.last().publication, scenario === 'timeout' ? 'waiting' : 'unconfirmed')
      assert.equal(r.deferred, scenario === 'timeout')
    }
  })
}

test('Recheck confirms unchanged staged bytes once without a second PUT', async () => {
  const f = pipeline()
  f.verdict = 'timeout'
  await f.run()
  f.local.contentSha = 'updated'
  f.verdict = 'completed'
  const r = await f.run()
  assert.equal(r.success, true, r.message)
  assert.equal(f.last().publication, 'confirmed')
  assert.equal(f.puts.length, 1)
  assert.deepEqual(f.ack, ['sha:updated', 'tag:A', 'pulled', 'marks:33', 'queue', 'time', 'push', 'success'])
  assert.equal(progress.confirmed(f.last()), 17)
  assert.equal(progress.percent(f.last()), 100)
})

for (const scenario of ['same bytes','new delivery','offline','switched']) {
  test('Check confirmation is read-only with later local edits: ' + scenario, async () => {
    const f = pipeline()
    f.verdict = 'timeout'
    await f.run()
    const previous = f.last()
    assert.equal(previous.canCheck,true)
    f.transfer.exportLibraryFile = () => { throw Error('must not export later edits') }
    f.transfer.importLibraryFile = () => { throw Error('must not merge later edits') }
    f.verdict = scenario === 'offline' ? 'failed' : 'completed'
    if (scenario === 'new delivery') f.mounted = 'changed'
    if (scenario === 'switched') f.target = 'other|'
    await f.sync.checkPublication(previous)
    assert.equal(f.puts.length,1)
    assert.equal(f.sync.isSyncInProgress(),false)
    if (scenario === 'same bytes') {
      assert.equal(f.last().success,true,f.last().message)
      assert.equal(f.last().canCheck,false)
      assert.equal(f.last().publication,'confirmed')
      assert.deepEqual(f.ack,['sha:updated','tag:A','pulled','marks:33','queue','time','push','success'])
      await f.sync.checkPublication(previous)
      assert.equal(f.ack.filter(v => v === 'queue').length,1)
    } else {
      assert.equal(f.last().success,false)
      assert.deepEqual(f.ack,[])
      assert.equal(f.last().canCheck,scenario !== 'new delivery')
    }
  })
}

test('Logout or reset drops the previous report and invalidates any delayed confirmation', async () => {
  const f = pipeline()
  f.verdict = 'timeout'
  await f.run()
  const task = f.last()
  f.sync.clearTaskReport()
  assert.equal(f.last().started,0)
  f.verdict = 'completed'
  await f.sync.checkPublication(task)
  assert.deepEqual(f.ack,[])
})

test('Huawei missing placeholder on a first device cannot authorize creation over unseen data', async () => {
  const f = pipeline()
  f.sync.pullArchiveWithFallback = () => ({status:500,ok:false})
  const r = await f.run()
  assert.equal(r.deferred,true)
  assert.deepEqual(f.puts, [])
  assert.deepEqual(f.ack, [])
  assert.equal(progress.percent(f.last()), -1)
})

function packages(provider) {
  const f = pipeline(provider)
  const items = [1,2,3].map(id => ({ id, title:'private ' + id, deletedAt:0 }))
  f.fail = true
  Object.assign(f.db, {
    queryAllLiteratureItems: () => items,
    queryActiveLiteratureItemById: id => items.find(item => item.id === id),
    queryAttachmentsByItemId: id => [{fileName: 'private-' + id + '.pdf'}],
    queryZipReceipt: () => null, upsertCloudSyncObject: noop, markCloudSyncObjectPending: noop
  })
  Object.assign(f.sync, {
    identityKeyFor: item => String(item.id), itemZipName: id => id + '.zip',
    attachmentManifest: () => 'manifest', artifactKeys: (_item, key) => [key],
    buildItemZip: id => '/mock/' + id + '.zip', zipHead: () => null,
    getLarge: (_c,_r,_p,transfer) => { transfer.status = 404; return false },
    putGuarded: (_c,remote) => {
      f.puts.push(remote)
      if (f.fail && /^[23]\.zip$/.test(remote)) return {ok:false, status:502, errorMessage:''}
      return f.response
    }
  })
  return f
}

test('Partial WebDAV preserves files, only acknowledges published records and never logs titles', async () => {
  const f = packages('webdav')
  const r = await f.run()
  assert.equal(r.success,false)
  const task = f.last()
  assert.equal(task.publication,'confirmed')
  assert.deepEqual(task.files.map(issue => [issue.itemId,issue.status]), [[2,502],[3,502]])
  assert.deepEqual(f.ack,['sha:updated','tag:A','pulled','marks:33'])
  assert.equal(progress.measured(task),20)
  assert.equal(progress.confirmed(task),18)
  assert.equal(progress.percent(task),-1)
  assert.ok(!JSON.stringify(f.logs).includes('private'))
  f.puts.length = 0
  f.fail = false
  f.target = 'other|'
  await f.sync.retryAttachment(context,task,task.files[0])
  assert.deepEqual(f.puts,[])
  f.target = task.target
  await f.sync.retryAttachment(context,task,task.files[0])
  assert.deepEqual(f.puts,['2.zip'])
  assert.deepEqual(f.last().files.map(issue => issue.itemId),[3])
  assert.equal(progress.measured(f.last()),20)
  assert.equal(progress.confirmed(f.last()),19)
  await f.sync.retryAttachment(context,f.last(),f.last().files[0])
  assert.deepEqual(f.puts,['2.zip','3.zip'])
  assert.equal(f.last().files.length,0)
  assert.equal(progress.confirmed(f.last()),20)
  assert.equal(f.last().success,true)
  assert.deepEqual(f.ack,['sha:updated','tag:A','pulled','marks:33'])
  const all = await f.run()
  assert.equal(all.success,true,all.message)
  assert.equal(f.ack.filter(entry => entry === 'queue').length,1)
})

test('Batch retry only processes failed packages and leaves the main archive untouched', async () => {
  const f = packages('webdav')
  await f.run()
  f.fail = false
  f.puts.length = 0
  const before = f.ack.slice()
  await f.sync.retryAttachment(context, f.last())
  assert.deepEqual(f.puts,['2.zip','3.zip'])
  assert.equal(f.last().uploadedZips,2)
  assert.equal(f.last().files.length,0)
  assert.equal(f.last().pdfConfirmed,3)
  assert.deepEqual(f.ack,before)
})

test('Batch retry stops at rate limiting and retains unprocessed items', async () => {
  const f = packages('webdav')
  await f.run()
  f.puts.length = 0
  f.sync.putGuarded = (_client,remote) => { f.puts.push(remote); return {ok:false,status:503,errorMessage:''} }
  await f.sync.retryAttachment(context, f.last())
  assert.deepEqual(f.puts,['2.zip'])
  assert.equal(f.last().pdfChecked,3)
  assert.equal(f.last().pdfConfirmed,1)
  assert.deepEqual(f.last().files.map(file => file.itemId).sort(),[2,3])
  assert.equal(f.last().success,false)
  assert.ok(!f.ack.includes('queue'))
})

test('Receipt failure keeps the interrupted package and all remaining packages visible', async () => {
  const f = packages('huawei')
  f.fail = false
  let published = false
  f.sync.waitForFileSyncRound = () => { published = true; return 'completed' }
  f.sync.zipHead = () => published ? 'A' : null
  f.db.upsertCloudSyncObject = (_p,id,_k,_a,_b,_d,_m,_r,status) => {
    if (id === 2 && status === 'synced') throw Error('receipt unavailable')
  }
  const r = await f.run()
  assert.equal(r.success,false)
  assert.deepEqual(f.last().files.map(issue => issue.itemId),[2,3])
  assert.equal(f.last().pdfConfirmed,1)
  assert.equal(f.last().pdfChecked,3)
  assert.ok(!f.ack.includes('queue'))
})

test('Download recovery retries just the requested owner and refreshes the PDF counter', async () => {
  const f = pipeline('webdav')
  const items = [4,5].map(id => ({id,title:'private ' + id}))
  f.db.queryLiteratureItemsWithoutPdf = () => items
  f.db.queryActiveLiteratureItemById = id => items.find(row => row.id === id)
  f.sync.identityKeyFor = item => String(item.id)
  f.sync.fetchItemZip = (_context,_c,_item,_key,_file,transfer) => { transfer.status = 503; return null }
  assert.equal((await f.run()).success,false)
  assert.deepEqual(f.last().files.map(file => file.itemId),[4,5])
  const calls = []
  f.sync.fetchItemZip = (_context,_c,item) => { calls.push(item.id); return {success:true,attachments:2} }
  await f.sync.retryAttachment(context,f.last(),f.last().files[1])
  assert.deepEqual(calls,[5])
  assert.equal(f.last().pdfs,2)
  assert.deepEqual(f.last().files.map(file => file.itemId),[4])
  assert.equal(f.values.get('pdfStoreReadyVersion'),1)
  assert.ok(!f.ack.includes('queue'))
})

test('Huawei cleanup retains directories, named categories, placeholders and divergent or orphan backups', async () => {
  const cloud = read('cloud.cjs')
  const load = Function('require','__dirname',cloud.slice(0, cloud.indexOf("test('a missing second PDF")) +
    '\nreturn load')(require,__dirname)
  const list = ['Study(1)','library(1).citeora','library(2).citeora','library(3).citeora','library(4).citeora']
  const fs = {
    listFile: path => path.endsWith('attachments') ? ['0123456789abcdef(1).zip'] : list,
    stat: path => {
      if (path.endsWith('abcdef.zip')) throw Error('missing')
      return {size:path.endsWith('library(4).citeora') ? 0 : 4,mtime:1,
        isFile:() => !path.endsWith('library(3).citeora')}
    }
  }
  const storage = {sha256File: (path,force) => force ? (path.includes('(2)') ? 'different' : 'same') : ''}
  const Huawei = load('HuaweiCloudClient',{fs,StorageService:storage})
  const client = new Huawei('/mount')
  const removed = []
  client.deleteFileIfMatch = (p,tag,digest) => {removed.push([p,tag,digest]); return {ok:true}}
  assert.equal(await client.removeConflictCopies(),1)
  assert.deepEqual(removed,[['Citeora/.citeora-sync/library(1).citeora','"4-1"','same']])
})
