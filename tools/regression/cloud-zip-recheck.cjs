'use strict'
// Exercise the actual Huawei upload/receipt pipeline with a mounted-file fixture.
// CloudFileDir exposes a version based on size, modified time and sometimes inode.
const { test } = require('node:test')
const assert = require('node:assert/strict')
const { createHash } = require('node:crypto')
const { readFileSync } = require('node:fs')
const { stripTypeScriptTypes } = require('node:module')
const { join } = require('node:path')
const base = __dirname
const cloud = readFileSync(join(base, 'cloud.cjs'), 'utf8')
const { fixture, reply, bytes } = Function('require', '__dirname',
  cloud.slice(0, cloud.indexOf("test('a missing second PDF")) +
  cloud.slice(cloud.indexOf('function fixture('), cloud.indexOf('function zipReceipts(')) +
  '\nreturn {fixture,reply,bytes}')(require, base)
const hash = value => createHash('sha256').update(value).digest('hex')

function setup(count = 1, extra = 0) {
  class Huawei {}
  const client = new Huawei()
  const { sync, db, PreferencesUtil: prefs, uploadItemZips, LibraryTransferService: transfer } = fixture(Huawei)
  const items = Array.from({length: count}, (_, i) => ({id: i + 1, title: 'Sample ' + i, dateModified: 12}))
  const files = new Map(), history = new Map(), updates = [], probes = [], pins = [], heads = []
  const key = id => 'attachments/' + id + '.zip'
  const remote = id => 'Citeora/' + key(id)
  const rows = new Map()
  const state = { rounds: 0, gets: 0, puts: 0, beforeRound() {}, afterRead() {}, prefix: 'huawei|test|' }
  for (const item of items) {
    const primary = {id: String(item.id), itemId: item.id, fileSize: 410, isPrimary: true}
    rows.set(item.id, item.id <= extra ? [primary, {...primary, id: item.id + '-b', isPrimary:false}] : [primary])
    files.set(remote(item.id), {tag: '"4-120-13"', content: 'file'})
  }
  Object.assign(prefs, {getCloudProvider: () => 'huawei', cloudTargetPrefix: () => state.prefix})
  Object.assign(db, {
    queryAllLiteratureItems: () => items.slice(),
    queryActiveLiteratureItemById: id => items.find(item => item.id === id),
    queryAttachmentsByItemId: id => rows.get(id),
    queryZipReceipt: (path, waiting = false) => {
      const record = history.get(path)
      return record && (record.status !== 'synced') === waiting ? record : null
    },
    upsertCloudSyncObject(path, id, itemKey, _aid, _src, _dst, sha256, _rev, status, etag) {
      updates.push({id,status,round:state.rounds})
      history.set(path, {itemId:id, itemKey, sha256, etag, status})
    },
    markCloudSyncObjectPending(path) { history.get(path).status = 'pending' },
    refreshBackupDigests(values) { for (const file of values.keys()) pins.push([file.itemId, state.rounds]) }
  })
  Object.assign(client, {
    head(path) {
      heads.push(path)
      const record = files.get(path)
      return record ? reply(200, record.tag) : null
    },
    getText: () => null,
    getBuffer(path) {
      state.gets++
      const record = files.get(path)
      return record ? reply(200, record.tag, record.content) : null
    },
    putBuffer(path) {
      state.puts++
      files.set(path, {tag:'"4-125-15"', content:'file'})
      return reply(201, '"4-125-15"')
    }
  })
  Object.assign(sync, {
    identityKeyFor: item => String(item.id), itemZipName: key,
    artifactKeys: (_item, itemKey) => [itemKey],
    readAllBytes: () => bytes('file'), buildItemZip: () => 'out.zip',
    waitForFileSyncRound() {
      state.rounds++
      return state.beforeRound(state.rounds) || 'completed'
    },
    mountedDigest(_client, name) {
      probes.push([name, state.rounds])
      const digest = hash(files.get('Citeora/' + name).content)
      state.afterRead(name)
      return digest
    }
  })
  transfer.importLibraryFile = (_path, _context, _sha, _key, item) => ({
    success:true, attachments:0, pdfAttachmentReferences:rows.get(item.id).length,
    matchedBackupPins:new Map([[rows.get(item.id)[0],hash('original')]])
  })
  sync.beginTask('auto')
  return { sync, state, files, rows, key, remote, history, updates, probes, pins, heads, items, transfer,
    task: sync.activeTask, run: snapshot => uploadItemZips({cacheDir:'cache'},client,0,0,snapshot) }
}

test('323 packages with 346 PDFs: recheck only three stable, byte-identical mount changes in one new round', async () => {
  const f = setup(323, 23)
  const ids = [47, 73, 132]
  const tags = ['"4-121-13"', '"4-120-14"', '"4-125-25"']
  f.state.beforeRound = round => {
    if (round === 1) ids.forEach((id,i) => { f.files.get(f.remote(id)).tag = tags[i] })
    if (round === 2) {
      assert.equal(f.pins.length, 320)
      for (const id of ids) assert.equal(f.history.get(f.state.prefix + f.key(id)).status, 'pending')
    }
  }
  await f.run()
  assert.deepEqual([f.task.pdfChecked, f.task.pdfConfirmed, f.task.uploadedZips, f.task.files.length], [346,346,323,0])
  assert.deepEqual([f.state.rounds, f.state.gets, f.state.puts], [2,323,0])
  assert.deepEqual(f.probes.filter(x=>x[1]===2).map(x=>x[0]), ids.map(f.key))
  assert.deepEqual(f.pins.filter(x=>x[1]===2).map(x=>x[0]),ids)
  assert.equal(f.pins.length,323)
  ids.forEach((id,i) => {
    const receipt=f.history.get(f.state.prefix + f.key(id))
    assert.equal(receipt.etag,tags[i])
    assert.equal(receipt.status,'synced')
    assert.ok(receipt.sha256.endsWith(':'+hash('file')))
  })
  f.sync.beginTask('auto')
  await f.run()
  assert.equal(f.sync.activeTask.pdfConfirmed,346)
  assert.deepEqual([f.state.rounds,f.state.gets,f.state.puts],[2,323,0])
})

for (const [mode, reason] of [
  ['different bytes', 'content'], ['different bytes, same tag', 'content'],
  ['different size', 'size'], ['missing', 'missing'], ['opaque tag', 'revision'],
  ['no tag', 'unversioned'], ['changed while reading','unstable'], ['read error','read'],
  ['changes twice','unstable'], ['different bytes on recheck','content'],
  ['local modification','local']
]) test('changed or unprovable package stays pending: ' + mode, async () => {
  const f = setup(2)
  const remote = f.remote(1)
  f.state.beforeRound = n => {
    const file = f.files.get(remote)
    if (n === 1) {
      if (mode === 'missing') f.files.delete(remote)
      else if (mode === 'opaque tag') file.tag = '"another"'
      else if (mode === 'no tag') file.tag = ''
      else if (mode === 'different size') { file.tag = '"7-120-13"'; file.content = 'changed' }
      else if (mode === 'different bytes, same tag') file.content = 'evil'
      else if (mode !== 'changed while reading' && mode !== 'read error') {
        file.tag = '"4-121-13"'
        if (mode === 'different bytes') file.content = 'evil'
      }
    } else if (mode === 'changes twice') file.tag = '"4-122-13"'
    else if (mode === 'different bytes on recheck') file.content = 'evil'
    else if (mode === 'local modification') f.rows.get(1)[0].fileName = 'local-edit.pdf'
  }
  f.state.afterRead = name => {
    if (name !== f.key(1)) return
    if (mode === 'changed while reading') f.files.get(remote).tag = '"4-126-14"'
    if (mode === 'read error') throw Error('temporary read error')
  }
  await assert.rejects(f.run(), /cloud_zip_upload_pending/)
  assert.equal(f.task.files[0].verifyReason,reason)
  assert.deepEqual([f.task.pdfChecked,f.task.pdfConfirmed,f.task.files.length],[2,1,1])
  assert.deepEqual(f.pins,[[2,1]])
  assert.equal(f.history.get(f.state.prefix+f.key(1)).status,'pending')
  assert.equal(f.state.puts,0)
  assert.equal(f.state.rounds,['changes twice','different bytes on recheck','local modification'].includes(mode)?2:1)
})

for (const outcome of ['timeout','failed','switched','switch during read','interrupted','database']) {
  test('new receipt is never committed after ' + outcome, async () => {
    const f = setup(2)
    f.state.beforeRound = n => {
      if (n === 1) {
        f.files.get(f.remote(1)).tag = '"4-120-19"'
        f.files.get(f.remote(2)).tag = '"4-120-20"'
      } else {
        if (outcome === 'switched') f.state.prefix = 'huawei|other|'
        if (outcome === 'interrupted') throw Error('interrupted')
        if (outcome === 'timeout' || outcome === 'failed') return outcome
      }
    }
    f.state.afterRead = () => {
      if (f.state.rounds === 2 && outcome === 'switch during read') f.state.prefix = 'huawei|other|'
    }
    if (outcome === 'database') {
      const put = f.history.set.bind(f.history)
      f.history.set = (k,v) => {
        if (v.status === 'synced') throw Error('database unavailable')
        return put(k,v)
      }
    }
    await assert.rejects(f.run())
    assert.deepEqual([f.state.rounds,f.state.puts,f.task.pdfChecked,f.task.pdfConfirmed],[2,0,2,0])
    assert.equal(f.task.files.length,2)
    if (outcome !== 'database') assert.equal(f.pins.length,0)
    if (outcome === 'timeout') assert.ok(f.task.files.every(x=>x.waiting))
    assert.ok([...f.history.values()].every(r=>r.status==='pending'))
  })
}

test('a staged PUT is not repeated when a stable rename changes its inode', async () => {
  const f = setup()
  f.files.clear()
  f.state.beforeRound = n => { if (n===1) f.files.get(f.remote(1)).tag='"4-125-73"' }
  await f.run()
  assert.deepEqual([f.state.puts,f.state.rounds,f.task.pdfConfirmed],[1,2,1])
  assert.equal(f.history.get(f.state.prefix+f.key(1)).etag,'"4-125-73"')
})

test('failed confirmation is not followed by an automatic file retry', async () => {
  const f = setup()
  f.state.beforeRound = () => 'failed'
  await assert.rejects(f.run(),/cloud_zip_upload_pending/)
  assert.deepEqual([f.state.rounds,f.task.files.length,f.task.pdfConfirmed,f.pins.length],[1,1,0,0])
})

const componentSource = readFileSync(join(base,'../../entry/src/main/ets/components/CloudSyncOverlay.ets'),'utf8')
const feedbackSource = readFileSync(join(base,'../../entry/src/main/ets/model/CloudSyncFailure.ets'),'utf8')
const Feedback = Function(stripTypeScriptTypes(feedbackSource.replace(/^export /gm,''))+'\nreturn CloudSyncFeedback')()
const Progress = Function(stripTypeScriptTypes(componentSource.slice(componentSource.indexOf('class SyncProgress'),
  componentSource.indexOf('@Component')))+'\nreturn SyncProgress')()
const overlay = Function('CloudSyncFeedback', 'PreferencesUtil', stripTypeScriptTypes('class Overlay {'+
  componentSource.slice(componentSource.indexOf('  private fileReason('),componentSource.indexOf('  private async retryFile('))+
  '}')+'\nreturn new Overlay()')(Feedback, {isAppLanguageZh:()=>true})
overlay.textFor = zh=>zh
test('distinguish a missing package, an unstable file, and a true byte difference from an HTTP 412', () => {
  for (const [reason, fragment] of [['missing','找不到'],['unstable','核验期间'],['content','内容'],['read','读取'],
    ['unversioned','版本信息'],['size','大小'],['local','本机'],['revision','版本']]) {
    assert.ok(overlay.fileReason({status:412,verifyReason:reason}).includes(fragment))
    assert.match(Feedback.packageReason(reason,false),/package|local/i)
  }
  assert.equal(overlay.fileReason({status:412}),'文件版本已变化')
})
test('recheck progress never presents all 323 packages as needing a retry', () => {
  const task={step:'zipVerify',substep:'waitRecheck',done:0,total:3,queuedZips:323}
  for (const zh of [true,false]) {
    assert.match(Progress.summary(task,zh),/3/)
    assert.doesNotMatch(Progress.summary(task,zh),/323/)
    assert.match(Progress.activity(task,zh),/再次|复核|recheck|again/i)
  }
  task.substep='recheck'
  task.done=2
  assert.match(Progress.summary(task,true),/复核 2 .*共 3 .*剩余 1/)
  assert.match(Progress.activity(task,false),/recheck/i)
})

for (const change of ['removed','reassigned']) test('do not advance pins after a local owner is ' + change, async () => {
  const f=setup()
  f.state.beforeRound = n => {
    if (n===1) f.files.get(f.remote(1)).tag='"4-120-14"'
    else if (change==='removed') f.items.splice(0)
    else f.sync.identityKeyFor=()=> 'a different item'
  }
  await assert.rejects(f.run(),/cloud_zip_upload_pending/)
  assert.equal(f.task.files[0].verifyReason,'local')
  assert.equal(f.pins.length,0)
  assert.equal(f.task.pdfConfirmed,0)
})

for (const fresh of [false,true]) test('preserved PDF recheck remains scoped to its own immutable package, new='+fresh,async()=>{
  const f=setup()
  const digest=hash('primary'), proof=digest+':'+hash('all attachments')
  const original=await f.sync.preservedName('1',digest,proof)
  const path='Citeora/'+original
  if (!fresh) f.files.set(path,{tag:'"4-115-28"',content:'file'})
  f.sync.buildItemZip=(_id,_ctx,_key,_manifest,_pins,_sizes,originals,proofs)=>{
    originals.set('1',digest)
    proofs.push(proof)
    return 'cache/sample.zip'
  }
  f.transfer.verifyPreservedPdfArchive=()=>true
  f.state.beforeRound=n=>{if(n===1) f.files.get(path).tag='"4-125-42"'}
  await f.run({cloudOriginals:new Map([[1,proof]])})
  assert.equal(f.task.pdfConfirmed,1)
  assert.deepEqual([f.state.gets,f.state.puts,f.state.rounds,f.pins.length],[fresh?0:1,fresh?1:0,2,0])
  assert.ok(f.heads.every(name=>name===path))
  assert.equal(f.history.get(f.state.prefix+original).etag,'"4-125-42"')
})

test('first pass interruption keeps both held packages and the unvisited tail in the retry list', async()=>{
  const f=setup(4)
  f.state.beforeRound=()=>{f.files.get(f.remote(1)).tag='"4-121-13"'}
  const set=f.history.set.bind(f.history)
  f.history.set=(path,row)=>{
    if(row.status==='synced' && row.itemId===3) throw Error('storage unavailable')
    return set(path,row)
  }
  await assert.rejects(f.run(),/storage unavailable/)
  assert.deepEqual([f.task.pdfConfirmed,f.task.pdfChecked],[1,4])
  assert.deepEqual(f.task.files.map(file=>file.itemId),[1,3,4])
  assert.equal(f.state.rounds,1)
})

test('a mixed batch retains real mismatches while repairing only the unchanged package', async()=>{
  const f=setup(4,1)
  f.state.beforeRound=n=>{
    if(n!==1) return
    f.files.get(f.remote(1)).tag='"4-121-13"'
    f.files.get(f.remote(2)).content='evil'
    f.files.delete(f.remote(3))
  }
  await assert.rejects(f.run(),/cloud_zip_upload_pending/)
  assert.deepEqual([f.task.pdfConfirmed,f.task.pdfChecked,f.task.uploadedZips],[3,5,2])
  assert.deepEqual(f.task.files.map(row=>row.verifyReason),['content','missing'])
  assert.deepEqual(f.pins,[[4,1],[1,2]])
  assert.equal(f.state.puts,0)
})

for(const round of [1,2]) for(const kind of ['attachment added','owner removed','address replaced']) {
  test('catch local changes while reading the mounted ZIP in pass '+round+': '+kind, async()=>{
    const f=setup()
    f.state.beforeRound=n=>{
      if (round===2 && n===1) f.files.get(f.remote(1)).tag='"4-120-14"'
    }
    f.state.afterRead=()=>{
      if(f.state.rounds!==round)return
      if(kind==='attachment added')f.rows.get(1).push({id:'new',itemId:1,isPrimary:false,fileSize:410})
      if(kind==='owner removed')f.items.splice(0)
      if(kind==='address replaced')f.sync.identityKeyFor=()=> 'another item'
    }
    await assert.rejects(f.run(),/cloud_zip_upload_pending/)
    assert.equal(f.task.files[0].verifyReason,'local')
    assert.equal(f.task.pdfConfirmed,0)
    assert.equal(f.pins.length,0)
    assert.equal(f.history.get(f.state.prefix+f.key(1)).status,'pending')
  })
}

test('a destination switch during diagnostic lookup cannot stage a file or move a receipt to another account',async()=>{
  const f=setup(2)
  f.files.clear()
  f.sync.logPendingZip=()=>{f.state.prefix='huawei|other|'}
  await assert.rejects(f.run(),/Cloud target changed/)
  assert.deepEqual([f.state.puts,f.history.size,f.state.rounds],[0,0,0])
})

const callbacks=readFileSync(join(base,'cloud-file-failure.cjs'),'utf8')
const callbackFixture=Function('require','__dirname',callbacks.slice(0,callbacks.indexOf('function sender()'))+
  '\nreturn fixture')(require,base)
for (const replay of [4,5]) test('an earlier terminal event during registration is ignored: '+replay, async()=>{
  const f=callbackFixture()
  f.env.cloudSync.FileSync.prototype.on=function(_key,cb){this.handler=cb;cb({state:replay,error:7})}
  f.events=[{state:replay===4?5:4,error:replay===4?7:0}]
  f.sync.phase('zipVerify')
  const verdict=await f.sync.waitForFileSyncRound(500,f.task)
  assert.equal(f.starts,1)
  assert.equal(f.off,1)
  assert.equal(verdict,replay===4?'failed':'completed')
  assert.equal(f.task.packageFailure?.error,replay===4?7:undefined)
})

for(const mixed of [false,true]) test('package explanations survive restart, store only counts, mixed='+mixed,()=>{
  const f=callbackFixture()
  f.sync.phase('zipVerify')
  for (const id of [1,2,3]) f.sync.fileIssue(id,'private-file.pdf',1,0,false,false,false,
    mixed&&id===3?'missing':'content')
  f.task.publication='confirmed'
  const result={success:false,deferred:false,message:'generic failure'}
  f.sync.finishTask(result)
  assert.match(result.message,/3 个附件包未通过核验.*内容.*重试失败项/)
  if(mixed)assert.match(result.message,/找不到/)
  const log=f.logs.at(-1)
  assert.deepEqual(log.zipIssues,mixed?{content:2,missing:1}:{content:3})
  const entry='1700000000000|'+JSON.stringify(log)
  assert.doesNotMatch(entry,/private-file|PDF|device\||message|failedAttachment|\\.pdf/)
  assert.match(f.panel.formatActivityEntry(entry),mixed?/内容.*2 个.*找不到.*1 个/:/内容.*3 个/)
  f.zh=false
  assert.match(f.panel.formatActivityEntry(entry),/Cloud package contents changed/)
  if(mixed)assert.match(f.panel.formatActivityEntry(entry),/unavailable/)
})
