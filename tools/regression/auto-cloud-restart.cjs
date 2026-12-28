'use strict'
// Offline process restarts. The next instance sees only flushed preferences,
// never the previous page, cloud client, timer or preference cache.
const {test} = require('node:test')
const assert = require('node:assert/strict')
const {readFileSync} = require('node:fs')
const {join} = require('node:path')
const {stripTypeScriptTypes: strip} = require('node:module')
const code = name => readFileSync(join(__dirname,'../../entry/src/main/ets/',name+'.ets'),'utf8')
const auto = readFileSync(join(__dirname,'auto-cloud-sync.cjs'),'utf8')
const {scenario,preferences} = Function('require','__dirname',
  auto.slice(0,auto.indexOf('for(const provider of')) +
  auto.slice(auto.indexOf('const work=changes'),auto.indexOf("test('automatic idle pass")) +
  '\nreturn {scenario,preferences}')(require,__dirname)
const index = code('pages/Index')
const pageSource = strip('class Page {\n'+
  index.slice(index.indexOf('  private autoCloudSyncTimerId:'),index.indexOf('  private feedViewToken:'))+
  index.slice(index.indexOf('  private onCloudSyncDataVersionChanged('),index.indexOf('  private onDbInitError('))+'}')
const dbSource = code('model/DBHelper')
const changes = ['updateCollectionSortOrders','deleteFeed','notifyLibraryChangedForSync'].map(name=>{
  const at=dbSource.search(new RegExp('  static (?:async )?'+name+'\\('))
  assert.ok(at>=0)
  return dbSource.slice(at,dbSource.indexOf('\n  }',at)+4)
})
const notifySource=strip('class DBHelper {\n'+changes.join('\n')+'\n}')
const noop=()=>{}

function boot(disk, folder='alpha', enabled=true) {
  const {Pref} = preferences(), f=scenario(), cache=new Map(disk)
  const timers=new Map(), calls=[], storage=new Map([['abilityContext',{cacheDir:'cache'}]])
  let timer=0, writes=0
  function flush(){
    for (const [key,value] of cache) disk.set(key,value)
    writes++
  }
  Pref.prefs={getSync:(k,d)=>cache.get(k)??d,putSync:(k,v)=>cache.set(k,v),flushSync:flush,flush:async()=>flush()}
  Pref.getCloudServer=()=> 'https://mock.invalid'
  Pref.getCloudUser=()=> 'local-only'
  Pref.getCloudAppPassword=()=> 'placeholder'
  Pref.getCloudRemoteDir=()=>folder
  Pref.getCloudAutoSyncEnabled=()=>enabled
  Pref.getCloudRemoteEtag=()=>f.state.etag
  Pref.getCloudLastForcedPullAt=()=>f.state.forced
  const prefix=()=>Pref.cloudTargetPrefix()
  const pending=()=>Pref.getPendingCloudCatalog?.(prefix())??0
  Object.assign(f.PreferencesUtil,{cloudTargetPrefix:prefix,
    getPendingCloudCatalog:scope=>Pref.getPendingCloudCatalog?.(scope)??0,
    confirmCloudCatalog:(scope,revision)=>Pref.confirmCloudCatalog?.(scope,revision)})
  f.db.hasPendingCloudSyncEvents=async()=>false
  f.sync.hasRemoteLibraryChanged=async()=>{calls.push('head');return false}
  const upload=f.sync.uploadArchive
  f.sync.uploadArchive=async(...args)=>{
    calls.push(args[2]?'manual':'auto')
    return upload(...args)
  }
  const app={get:k=>storage.get(k),setOrCreate:(k,v)=>{
    storage.set(k,v)
    if(k==='cloudSyncDataVersion')page.onCloudSyncDataVersionChanged()
  }}
  const Page=Function('PreferencesUtil','CloudSyncService','DBHelper','AppStorage','setTimeout','clearTimeout',
    'hilog','DOMAIN','TAG',pageSource+'\nreturn Page')(Pref,f.sync,f.db,app,
      (cb,ms)=>{timers.set(++timer,{cb,ms});return timer},n=>timers.delete(n),{info:noop,warn:noop},0,'')
  const page=Object.assign(new Page(),{dbReady:1,prefsReady:1,localDataVersion:0})
  const db=Function('AppStorage',notifySource+'\nreturn DBHelper')(app)
  Object.assign(db,{runTransaction:run=>run(),writeCollectionPositionUnlocked:noop,
    feedUrlUnlocked:()=> 'https://feed.invalid',retireFeedCopyUnlocked:noop,deleteFeedUnlocked:noop})
  return {f,Pref,page,calls,timers,pending,prefix,writes:()=>writes,
    setFolder:name=>{folder=name;page.onAutoPolicyChanged()},
    move:()=>db.updateCollectionSortOrders([{id:1,sortOrder:2},{id:2,sortOrder:1}]),
    removeFeed:()=>db.deleteFeed(9), open:()=>page.runAutoCloudSync(true),
    manual:()=>f.sync.uploadArchive(storage.get('abilityContext'),noop,true)}
}

for(const change of ['move','removeFeed']){
  test('restart during debounce publishes '+change+' even when the remote ETag has not changed',async()=>{
    const disk=new Map(), before=boot(disk)
    await before[change]()
    assert.deepEqual([...before.timers.values()].map(t=>t.ms),[3500])
    assert.deepEqual(before.calls,[])
    const after=boot(disk)
    after.f.state.localSha='catalog edit'
    await after.open()
    assert.deepEqual(after.calls,['auto'])
    assert.equal(after.f.calls.archive,1)
    assert.equal(after.f.state.writes.length,1)
    assert.deepEqual(after.f.calls.up,[])
    assert.deepEqual(after.f.calls.down,[])
    const idle=boot(disk)
    await idle.open()
    assert.deepEqual(idle.calls,['head'])
    assert.equal(idle.pending(),0)
  })
}

test('disabled automatic sync remembers the edit but never transfers it to a different folder',async()=>{
  const disk=new Map(), first=boot(disk,'alpha',false)
  await first.move()
  assert.equal(first.timers.size,0)
  const other=boot(disk,'beta')
  await other.open()
  assert.deepEqual(other.calls,['head'])
  other.setFolder('alpha')
  await other.open()
  assert.deepEqual(other.calls,['head','auto'])
  assert.equal(other.pending(),0)
})

test('manual confirmation while the automatic timer is pending avoids a duplicate catalog export',async()=>{
  const disk=new Map(), f=boot(disk)
  await f.move()
  assert.ok(f.pending()>0)
  const ack=await f.manual()
  assert.equal(ack.catalogPublished,true,ack.message)
  assert.equal(f.pending(),0)
  await f.page.runAutoCloudSync()
  assert.equal(f.f.calls.archive,1)
  const fresh=boot(disk)
  await fresh.open()
  assert.deepEqual(fresh.calls,['head'])
})

for (const manual of [false,true]){
  test('an edit made after capture remains pending after an older receipt, manual='+manual,async()=>{
    const disk=new Map(), f=boot(disk)
    await f.move()
    const original=f.pending()
    const publish=f.f.LibraryTransferService.exportLibraryFile
    f.f.LibraryTransferService.exportLibraryFile=async(...args)=>{
      const old=publish(...args)
      await f.removeFeed()
      return old
    }
    if(manual)await f.manual()
    else await f.open()
    assert.equal(f.f.calls.archive,1)
    assert.ok(f.pending()>original)
    const next=boot(disk)
    await next.open()
    assert.deepEqual(next.calls,['auto'])
    assert.equal(next.pending(),0)
  })
}

test('failure leaves a durable marker and a receipt from another target cannot clear it',async()=>{
  const disk=new Map(), f=boot(disk)
  await f.move()
  const original=f.prefix(), revision=f.pending()
  f.f.LibraryTransferService.exportLibraryFile=()=>({success:false,message:'test failure'})
  await f.open()
  assert.ok(revision>0)
  assert.equal(f.pending(),revision)
  f.setFolder('beta')
  await f.removeFeed()
  f.Pref.confirmCloudCatalog(original,revision)
  assert.ok(f.pending()>0)
  assert.equal(boot(disk,'alpha').pending(),revision)
  const retry=boot(disk,'alpha')
  await retry.open()
  assert.deepEqual(retry.calls,['auto'])
  assert.ok(boot(disk,'beta').pending()>0)
})

test('a burst shares one synchronous checkpoint and one debounce timer',async()=>{
  const disk=new Map(), f=boot(disk)
  f.Pref.prefs.flush=()=>new Promise(()=>{})
  for(let i=0;i<40;i++)await f.move()
  assert.equal(f.writes(),1)
  assert.equal(f.timers.size,1)
  assert.ok(boot(disk).pending()>0)
  assert.equal((await f.manual()).catalogPublished,true)
  assert.equal(boot(disk).pending(),0)
})

test('a failed synchronous checkpoint falls back to the regular preference flush',async()=>{
  const disk=new Map(), f=boot(disk)
  f.Pref.prefs.flushSync=()=>{throw Error('temporary failure')}
  await f.removeFeed()
  assert.equal(f.timers.size,1)
  const next=boot(disk)
  await next.open()
  assert.deepEqual(next.calls,['auto'])
})

for(const edited of [true,false]){
  test('a later Huawei confirmation covers only the revision at submission, newer edit='+edited,async()=>{
    const disk=new Map(), f=boot(disk)
    f.Pref.getCloudProvider=f.f.PreferencesUtil.getCloudProvider=()=> 'huawei'
    await f.move()
    const target=f.prefix(), revision=f.pending()
    assert.ok(revision>0)
    const previous={target,started:80,ended:100,kind:'auto',files:[],publication:'waiting',canCheck:true}
    f.f.state.pdfVersion=previous
    const sync=f.f.sync
    sync.pendingPublication={target,started:80,catalogRevision:revision,throughId:0,attachmentsComplete:true,
      tag:'revision',digest:'digest',snapshot:{contentSha:'catalog',annotationRevisions:new Map()}}
    sync.waitForFileSyncRound=async()=> 'timeout'
    sync.confirmArchive=async()=>true
    await sync.checkPublication(previous)
    assert.equal(f.pending(),revision)
    if(edited)await f.removeFeed()
    sync.waitForFileSyncRound=async()=> 'completed'
    await sync.checkPublication(previous)
    assert.ok(f.f.state.successMarked)
    assert.equal(f.pending()>0,edited)
    assert.equal(boot(disk).pending(),0)
    const again=boot(disk)
    again.Pref.getCloudProvider=()=> 'huawei'
    assert.equal(again.pending()>0,edited)
  })
}

test('a duplicate receipt cannot clear the next edit even when the clock has not advanced',async()=>{
  const disk=new Map(), f=boot(disk)
  await f.move()
  const revision=f.pending()
  f.Pref.confirmCloudCatalog(f.prefix(),revision)
  assert.equal(f.pending(),0)
  await f.removeFeed()
  f.Pref.confirmCloudCatalog(f.prefix(),revision)
  assert.ok(f.pending()>revision)
  assert.ok(boot(disk).pending()>0)
})

test('unreadable catalog marker never gives an all-clear or acknowledges an unknown revision', async () => {
  const disk = new Map(), a = boot(disk)
  await a.move()
  const b = boot(disk)
  const get = b.Pref.prefs.getSync
  b.Pref.prefs.getSync = (key, fallback) => {
    if(key.endsWith('catalogRevision.v1')) throw Error('temporary read failure')
    return get(key, fallback)
  }
  b.f.state.localSha = 'unconfirmed catalog'
  await b.open()
  assert.deepEqual(b.calls, ['auto'])
  assert.equal(b.f.calls.archive, 1)
  assert.ok(boot(disk).pending() > 0)
})
