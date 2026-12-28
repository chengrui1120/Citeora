'use strict'
// Offline integration: real ArkTS orchestration, clock, settings, provider/DB doubles.
// The original full/manual suite remains intact.
const {test}=require('node:test')
const assert=require('node:assert/strict')
const {readFileSync}=require('node:fs')
const {join}=require('node:path')
const cloud=readFileSync(join(__dirname,'cloud.cjs'),'utf8')
const {fixture,reply,load,WebDavClient,bytes}=Function('require','__dirname',
  cloud.slice(0,cloud.indexOf("test('a missing second PDF"))+
  cloud.slice(cloud.indexOf('function fixture('),cloud.indexOf('function zipReceipts('))+
  '\nreturn {fixture,reply,load,WebDavClient,bytes}')(require,__dirname)
const ctx={cacheDir:'cache'}
const noop=()=>{}
function preferences(){
  const kv=new Map()
  const Pref=load('../utils/PreferencesUtil',{AppStorage:{get:noop,setOrCreate:noop},hilog:{warn:noop,error:noop},
    Sha256Compat:{hashSmallStringSync:s=>require('node:crypto').createHash('sha256').update(s).digest('hex')}},'PreferencesUtil')
  Pref.prefs={getSync:(k,d)=>kv.has(k)?kv.get(k):d,putSync:(k,v)=>kv.set(k,v),hasSync:k=>kv.has(k),flush:async()=>{}}
  return {kv,Pref}
}

for(const provider of ['huawei','webdav'])test(provider+' history exposes and persists only the five newest entries',()=>{
  const {kv,Pref}=preferences()
  Pref.getCloudProvider=()=>provider
  const key=Pref.cloudStateKey('cloudActivityLog','huaweiCloudActivityLog')
  const prior=Array.from({length:20},(_,i)=>(1900000000000-i)+'|entry-'+i)
  kv.set(key,prior.join('\n'))
  assert.deepEqual(Pref.getCloudActivityLog(),prior.slice(0,5))
  Pref.appendCloudActivityLog('latest')
  const saved=kv.get(key).split('\n')
  assert.equal(saved.length,5)
  assert.match(saved[0],/^\d+\|latest$/)
  assert.deepEqual(saved.slice(1),prior.slice(0,4))
  for(let i=0;i<10;i++)Pref.appendCloudActivityLog('item-'+i)
  assert.deepEqual(Pref.getCloudActivityLog().map(s=>s.split('|')[1]),['item-9','item-8','item-7','item-6','item-5'])
  assert.equal(kv.get(key).split('\n').length,5)
})

const work=changes=>({eventId:0,hasChanges:false,uploadIds:[],identityIds:[],downloadIds:[],remoteIds:[],deleted:0,...changes})
function scenario(changes={},Huawei=class {}){
  const f=fixture(Huawei)
  const {db,client,sync,state,LibraryTransferService:transfer,PreferencesUtil:pref}=f
  const calls={read:[],looked:[],sweep:[],up:[],down:[],ack:[],steps:[],archive:0}
  const hints=new Map()
  const pending=work(changes)
  Object.assign(state,{etag:'"A"',forced:Date.now(),sha:'current',remoteContentSha:'current'})
  const article=id=>({id,title:'sample-'+id,doi:'10.1111/'+id,deletedAt:0})
  const files=id=>[{id:'file-'+id,itemId:id,isPrimary:true,fileSize:410}]
  Object.assign(db,{
    cloudAutoWork:async()=>structuredClone(pending),
    saveCloudAutoHints:async(scope,value)=>hints.set('cloudAuto.v1.'+scope,value),
    archiveHint:async k=>hints.get(k)??'',
    queryActiveLiteratureItemById:async id=>{calls.looked.push(id);return article(id)},
    queryLocalArticleCount:async()=>322,
    queryAllLiteratureItems:async()=>{calls.read.push('all');return Array.from({length:322},(_,i)=>article(i+1))},
    queryAttachmentsByItemId:async id=>{calls.read.push(id);return files(id)},
    queryLiteratureItemsWithoutPdf:async()=>{calls.read.push('all-missing');return []},
    pendingPdfVersions:async()=>[],
    completeCloudSyncEventsCreatedBefore:async (...args)=>calls.ack.push(args),
    queryZipReceipt:async()=>null
  })
  const full=transfer.exportLibraryFile
  transfer.exportLibraryFile=(...args)=>{calls.archive++;return full(...args)}
  transfer.exportAutoLibraryFile=(file,context,progress,dirty)=>{
    calls.dirty=[...dirty]
    return transfer.exportLibraryFile(file,context,0,false,true,progress)
  }
  const phase=sync.phase.bind(sync)
  sync.phase=(step,...args)=>{calls.steps.push(step);phase(step,...args)}
  const done=sync.finishTask.bind(sync)
  sync.finishTask=r=>{if(sync.activeTask)calls.report=structuredClone(sync.activeTask);done(r)}
  sync.sweepMissingCloudPdfs=async(...args)=>{calls.sweep.push(args[4]);return 0}
  sync.uploadItemZips=async(...args)=>{calls.up.push(args[5]);return 0}
  sync.downloadItemZips=async(...args)=>{calls.down.push(args[5]);return 0}
  return {...f,pending,hints,calls,article,files}
}

test('automatic idle pass has no export, writes, PDF enumeration or fake phases',async()=>{
  const f=scenario()
  const result=await f.run()
  assert.ok(result.success,result.message)
  assert.equal(f.calls.archive,0)
  assert.deepEqual(f.calls.up,[])
  assert.deepEqual(f.calls.down,[])
  assert.deepEqual(f.calls.sweep,[])
  assert.deepEqual(f.calls.ack,[])
  assert.deepEqual(f.calls.read,[])
  assert.deepEqual(f.state.writes,[])
  assert.ok(f.calls.steps.every(step=>['pull','verify'].includes(step)))
})

for(const deleted of [0,2])test('catalog-only edits still publish a complete library, deleted='+deleted,async()=>{
  const f=scenario({hasChanges:true,eventId:92,deleted})
  f.state.localSha='edited'
  const result=await f.run()
  assert.ok(result.success,result.message)
  assert.equal(f.calls.archive,1)
  assert.equal(f.state.writes.length,1)
  assert.deepEqual(f.calls.up,[])
  assert.deepEqual(f.calls.down,[])
  assert.deepEqual(f.calls.sweep,[])
  assert.deepEqual(f.calls.read,[])
  assert.equal(f.calls.ack.length,1)
  assert.equal(f.calls.ack[0][1],92)
  assert.equal(f.calls.report.autoDeletes,deleted)
  assert.deepEqual(f.calls.report.autoSteps,['prepare','pull','export','push','verify'])
})

test('new and unfinished local PDFs are deduplicated without inspecting 322 items',async()=>{
  const f=scenario({hasChanges:true,eventId:127,uploadIds:[8,8,314]})
  const result=await f.run()
  assert.ok(result.success,result.message)
  assert.deepEqual(f.calls.up,[[8,314]])
  assert.deepEqual(f.calls.dirty,[8,314])
  assert.deepEqual(f.calls.down,[])
  assert.deepEqual(f.calls.sweep,[])
  assert.deepEqual(f.calls.read,[])
})

test('automatic pass keeps old target events pending after failed publication',async()=>{
  const f=scenario({hasChanges:true,eventId:19,uploadIds:[8]})
  f.sync.uploadItemZips=async()=>{throw Error('pending')}
  const result=await f.run()
  assert.equal(result.success,false)
  assert.deepEqual(f.calls.ack,[])
})

test('manual pass still runs the original full check and both attachment directions',async()=>{
  const f=scenario()
  f.PreferencesUtil.isCloudSyncConfigured=()=>true
  const result=await f.sync.uploadArchive(ctx,noop,true)
  assert.ok(result.success,result.message)
  assert.equal(f.calls.archive,1)
  assert.deepEqual(f.calls.up,[undefined])
  assert.deepEqual(f.calls.down,[undefined])
  assert.deepEqual(f.calls.sweep,[undefined])
})

function zipBatch(f, Huawei){
  const {sync,db,PreferencesUtil:pref}=f
  const remote=new Set(), receipts=new Map(), checked=[], puts=[], reads=[], errors=new Set()
  const client=Huawei?new Huawei():f.client
  let round='completed'
  if(Huawei)pref.getCloudProvider=()=> 'huawei'
  const prefix=pref.cloudTargetPrefix(), digest=require('node:crypto').createHash('sha256').update('file').digest('hex')
  function record(id){
    const path='attachments/'+id+'.zip'
    remote.add('Citeora/'+path)
    receipts.set(prefix+path,{itemId:id,itemKey:String(id),etag:'"tag"',
      sha256:sync.attachmentManifest(f.filesFor(id),{})+(Huawei?':'+digest:'')})
  }
  f.filesFor=id=>[{id:String(id),itemId:id,isPrimary:true,fileSize:410}]
  Object.assign(db,{
    queryAttachmentsByItemId:id=>{reads.push(id);return f.filesFor(id)},
    queryZipReceipt:p=>receipts.get(p)??null,
    markCloudSyncObjectPending:p=>receipts.delete(p),
    upsertCloudSyncObject:(p,itemId,itemKey,a,b,c,sha256,d,status,etag)=>{
      if(status==='synced')receipts.set(p,{itemId,itemKey,etag,sha256})
    }
  })
  Object.assign(sync,{identityKeyFor:item=>String(item.id),itemZipName:key=>'attachments/'+key+'.zip',
    zipLookupKeys:(_item,key)=>[key],buildItemZip:id=>'tmp/'+id+'/zip',
    mountedDigest:(_client,path)=>{checked.push(path);return digest},waitForFileSyncRound:()=>round,readAllBytes:()=>bytes('file')})
  const head=client.head
  Object.assign(client,{head:p=>p.includes('attachments/')?(remote.has(p)?reply(200,'"tag"'):null):head(p),
    getText:()=>null,putBuffer:(p,_bytes,tag)=>{assert.equal(tag,'');puts.push(p)
      if(errors.has(p))return reply(500)
      remote.add(p);return reply(201,'"tag"')}})
  return {remote,receipts,checked,puts,reads,errors,record,client,setRound:value=>{round=value}}
}

test('322-item Huawei automatic queue submits and checks only the nine affected files',async()=>{
  class Huawei{pathFor(){return 'mounted.zip'}}
  const f=scenario({},Huawei), b=zipBatch(f,Huawei)
  for(let i=1;i<=313;i++)b.record(i)
  const ids=Array.from({length:9},(_,i)=>314+i)
  const confirmed=new Set()
  // Keep the confirmation read distinct from the first read. It must detect
  // edits during FileSync, while still ignoring the other 313 documents.
  const initial={reads:[],looked:[]}
  f.sync.waitForFileSyncRound=()=>{
    initial.reads.push(...b.reads.splice(0))
    initial.looked.push(...f.calls.looked.splice(0))
    return 'completed'
  }
  await f.uploadItemZips(ctx,b.client,0,0,undefined,ids,confirmed)
  assert.deepEqual(initial.reads,ids)
  assert.deepEqual(initial.looked,ids)
  assert.deepEqual(b.reads,ids)
  assert.deepEqual(f.calls.looked,ids)
  assert.deepEqual([b.puts.length,b.checked.length,b.receipts.size],[9,9,322])
  assert.deepEqual([...confirmed],ids)
  await f.uploadItemZips(ctx,b.client,0,0,undefined,[],confirmed)
  assert.deepEqual([b.puts.length,b.checked.length,b.reads.length],[9,9,9])
})

test('a Huawei staging timeout must never return a confirmed attachment',async()=>{
  class Huawei{pathFor(){return 'mounted.zip'}}
  const f=scenario({},Huawei), b=zipBatch(f,Huawei)
  b.setRound('timeout')
  const confirmed=new Set()
  await assert.rejects(f.uploadItemZips(ctx,b.client,0,0,undefined,[2],confirmed))
  assert.deepEqual([confirmed.size,b.puts.length,b.receipts.size],[0,1,0])
})

test('a partial upload checkpoints only unconfirmed IDs and preserves the event boundary',async()=>{
  const f=scenario({hasChanges:true,eventId:32,uploadIds:[5,8,13]})
  const partial=[]
  f.db.completePublishedAttachments=async (ids,started,boundary)=>{
    partial.push([ids,boundary])
    f.pending.uploadIds=f.pending.uploadIds.filter(id=>!ids.includes(id))
  }
  f.sync.uploadItemZips=async (...args)=>{
    f.calls.up.push(args[5])
    args[6].add(5);args[6].add(13)
    throw new Error('unavailable')
  }
  const first=await f.run()
  assert.equal(first.catalogPublished,true)
  assert.equal(first.success,false)
  assert.deepEqual(f.calls.ack,[])
  assert.deepEqual(partial,[[[5,13],32]])
  assert.deepEqual(JSON.parse([...f.hints.values()][0]).retry,[8])
  f.sync.uploadItemZips=async(...args)=>{f.calls.up.push(args[5]);return 1}
  const retry=await f.run()
  assert.ok(retry.success,retry.message)
  assert.deepEqual(f.calls.up,[[5,8,13],[8]])
  assert.deepEqual([...f.hints.values()],[''])
})

test('a budget pause must not mark even a previously known dirty ZIP as checked',async()=>{
  const f=scenario(), b=zipBatch(f)
  b.record(7)
  f.sync.requestBudgetExhausted=()=>true
  const scope=f.PreferencesUtil.cloudTargetPrefix()
  f.sync.zipProbeCursor.set(scope,49)
  const confirmed=new Set()
  await assert.rejects(f.uploadItemZips(ctx,b.client,0,0,undefined,[7],confirmed))
  assert.deepEqual([...confirmed],[])
  assert.equal(f.sync.zipProbeCursor.get(scope),49)
})

test('an identity-neutral edit does not open or submit the attachment',async()=>{
  const f=scenario({hasChanges:true,eventId:33,identityIds:[3,9]})
  const b=zipBatch(f)
  b.record(3); b.record(9)
  const result=await f.run()
  assert.ok(result.success,result.message)
  assert.deepEqual(f.calls.up,[])
  assert.deepEqual(f.calls.looked,[3,9])
  assert.deepEqual(b.reads,[])
  assert.deepEqual(b.puts,[])
  f.sync.identityKeyFor=item=>item.id===9?'new':String(item.id)
  assert.ok((await f.run()).success)
  assert.deepEqual(f.calls.up,[[9]])
})

test('a receiver must not resubmit the older local copy before the incoming digest arrives',async()=>{
  const f=scenario({uploadIds:[5],remoteIds:[5]})
  f.sync.downloadItemZips=f.downloadItemZips
  const digest='b'.repeat(64), seen=[]
  f.sync.identityKeyFor=item=>String(item.id)
  f.db.pendingPdfVersions=async()=>[{digest:'a'.repeat(64),cloud:false},{digest,cloud:true}]
  f.sync.fetchItemZip=async(...args)=>{seen.push(args[8]);args[5].status=404;return null}
  const result=await f.run()
  assert.deepEqual(seen,[digest])
  assert.equal(result.success,false)
  assert.equal(result.deferred,true)
  assert.deepEqual(f.calls.up,[])
  assert.deepEqual(f.calls.ack,[])
})

test('a successful read of a ZIP cannot clear a still-pending database version',async()=>{
  const f=scenario({uploadIds:[5],remoteIds:[5]})
  f.sync.downloadItemZips=async(...args)=>{args[6].add(5);return 1}
  const result=await f.run()
  assert.equal(result.success,false)
  assert.equal(result.deferred,true)
  assert.equal(result.moreDownloads,false)
  assert.deepEqual(f.calls.up,[])
  assert.deepEqual(f.calls.ack,[])
})

test('the next download slice resumes after 10 without rechecking finished IDs',async()=>{
  const f=scenario({downloadIds:Array.from({length:23},(_,i)=>i+1)})
  f.sync.downloadItemZips=async(...args)=>{
    const ids=args[5], received=args[6]
    f.calls.down.push(ids)
    for(const id of ids)if(id!==2)received.add(id)
    f.pending.downloadIds=f.pending.downloadIds.filter(id=>!received.has(id))
    return received.size
  }
  for(let i=0;i<3;i++){
    const result=await f.run()
    assert.equal(result.deferred,true)
    assert.equal(result.moreDownloads,true)
  }
  assert.deepEqual(f.calls.down,[Array.from({length:10},(_,i)=>i+1),Array.from({length:10},(_,i)=>i+11),[21,22,23,2]])
  const last=await f.run()
  assert.equal(last.deferred,true)
  assert.equal(last.moreDownloads,false)
  assert.deepEqual(f.calls.down.at(-1),[2])
  assert.deepEqual(f.calls.up,[])
  assert.equal(f.calls.archive,0)
})

test('a remote catalog change refreshes the download queue with local IDs only',async()=>{
  const f=scenario()
  f.state.etag='"previous"'
  const merge=f.LibraryTransferService.importLibraryFile
  f.LibraryTransferService.importLibraryFile=(...args)=>{
    f.pending.downloadIds=[119]
    return {...merge(...args),cloudNewIds:[119,120],cloudPdfIds:[119]}
  }
  f.sync.downloadItemZips=async(...args)=>{
    f.calls.down.push(args[5]);args[6].add(119);f.pending.downloadIds=[];return 1
  }
  const result=await f.run()
  assert.ok(result.success,result.message)
  assert.deepEqual(f.state.imports,['A'])
  assert.deepEqual(f.calls.down,[[119]])
  assert.deepEqual(f.calls.sweep,[])
  assert.deepEqual(f.calls.up,[])
  assert.equal(result.changed,true)
})

test('legacy history is trimmed on first display, even before another sync is started',()=>{
  const {Pref,kv}=preferences()
  Pref.getCloudProvider=()=> 'huawei'
  const old=Array.from({length:14},(_,i)=>(99-i)+'|event '+i)
  kv.set('huaweiCloudActivityLog',old.join('\n'))
  assert.deepEqual(Pref.getCloudActivityLog(),old.slice(0,5))
  assert.equal(kv.get('huaweiCloudActivityLog'),old.slice(0,5).join('\n'))
})

test('history lines from multiple destinations and in-progress receipts stay independent',()=>{
  const {Pref,kv}=preferences()
  let provider='webdav', path='A'
  Pref.getCloudProvider=()=>provider
  Pref.getCloudRemoteDir=()=>path
  const fill=label=>{
    for(let i=1;i<=7;i++)Pref.appendCloudActivityLog(label+'-line\r\n'+i)
    assert.deepEqual(Pref.getCloudActivityLog().map(s=>s.split('|')[1]),[7,6,5,4,3].map(i=>label+'-line '+i))
  }
  const aKey=Pref.cloudStateKey('cloudActivityLog','huaweiCloudActivityLog')
  kv.set('otherSyncState',1234)
  fill('A')
  const aSaved=kv.get(aKey)
  path='B'; fill('B')
  provider='huawei';fill('H')
  assert.equal(kv.get(aKey),aSaved)
  assert.equal(kv.get('otherSyncState'),1234)
  provider='webdav';path='A'
  assert.deepEqual(Pref.getCloudActivityLog(),aSaved.split('\n'))
})

function scheduler(){
  const fs=readFileSync(join(__dirname,'../../entry/src/main/ets/pages/Index.ets'),'utf8')
  const part=fs.slice(fs.indexOf('  private onCloudSyncDataVersionChanged('),fs.indexOf('  private onDbInitError('))
  const calls=[], f=scenario()
  const pref=f.PreferencesUtil, service=f.sync
  f.db.hasPendingCloudSyncEvents=async()=>f.pending.hasChanges
  pref.isCloudSyncConfigured=()=>true
  service.scheduleDeferredPullRetry=()=>calls.push('backoff')
  service.cancelDeferredPullRetry=()=>calls.push('cancel')
  service.hasRemoteLibraryChanged=async()=>{calls.push('head');return false}
  service.uploadArchive=async(...args)=>{calls.push(['sync',args[2],args[5]]);return {success:true}}
  const Page=Function('PreferencesUtil','DBHelper','CloudSyncService','hilog','AppStorage','DOMAIN','TAG',
    require('node:module').stripTypeScriptTypes('class Page{'+part+'}')+'\nreturn Page')(
    pref,f.db,service,{info:noop,warn:noop},{get:k=>k==='abilityContext'?ctx:undefined},0,'')
  const page=Object.assign(new Page(),{autoCloudSyncRunning:false,autoCatalogDirty:false,
    autoCloudSyncPending:false,localDataVersion:0,
    scheduleAutoCloudSync:(delay,mode)=>calls.push(['schedule',delay,mode])})
  return {...f,page,events:calls}
}

test('the idle open shortcut is one probe, with no background transfer or activity record',async()=>{
  const f=scheduler()
  await f.page.runAutoCloudSync(true)
  assert.deepEqual(f.events,['head'])
  assert.deepEqual(f.calls.read,[])
})

for(const why of ['staged upload','pending version','older copy','interrupted ZIP','unconfirmed publication',
  'first sync','legacy download','queue read failure']){
  test('app-open never skips unfinished work: '+why,async()=>{
    const f=scheduler()
    if(why==='staged upload')f.pending.uploadIds=[22]
    if(why==='pending version')f.pending.downloadIds=[22]
    if(why==='older copy')f.pending.remoteIds=[22]
    if(why==='interrupted ZIP'||why==='legacy download'){
      const state={cursor:0,retry:why==='interrupted ZIP'?[51]:[],legacy:why==='legacy download'?[51]:[]}
      f.hints.set('cloudAuto.v1.'+f.PreferencesUtil.cloudTargetPrefix(),JSON.stringify(state))
    }
    if(why==='unconfirmed publication')f.sync.pendingPublication={target:f.PreferencesUtil.cloudTargetPrefix()}
    if(why==='first sync')f.state.sha=''
    if(why==='queue read failure')f.db.cloudAutoWork=async()=>{throw Error('busy')}
    await f.page.runAutoCloudSync(true)
    assert.deepEqual(f.events,[['sync',false,false],'cancel'])
  })
}

test('a catalog edit during publication survives completion and receives its own turn',async()=>{
  const f=scheduler()
  f.page.onCloudSyncDataVersionChanged()
  f.events.length=0
  const run=f.sync.uploadArchive
  f.sync.uploadArchive=async(...args)=>{
    f.page.onCloudSyncDataVersionChanged()
    return run(...args)
  }
  await f.page.runAutoCloudSync(true)
  assert.equal(f.page.autoCatalogDirty,true)
  f.sync.uploadArchive=run
  await f.page.runAutoCloudSync()
  assert.deepEqual(f.events.filter(a=>a[0]==='sync'),[['sync',false,true],['sync',false,true]])
  assert.equal(f.page.autoCatalogDirty,false)
})

test('bounded retries yield to new edits, continue transferring and stop on a stalled batch',async()=>{
  const f=scheduler()
  f.sync.uploadArchive=async()=>({success:false,deferred:true,changed:true,moreDownloads:true,
    message:'awaiting',catalogPublished:true})
  f.page.autoCatalogDirty=true
  await f.page.runAutoCloudSync()
  assert.deepEqual(f.events,['cancel',['schedule',3500,undefined]])
  assert.equal(f.page.autoCatalogDirty,false)
  assert.equal(f.page.localDataVersion,1)
  f.sync.uploadArchive=async()=>({success:false,deferred:true,changed:false,message:'awaiting'})
  await f.page.runAutoCloudSync()
  assert.deepEqual(f.events,['cancel',['schedule',3500,undefined],'backoff'])
})

test('a deferred catalog or thrown failure cannot consume the original edit',async()=>{
  for(const mode of ['timeout','failure']){
    const f=scheduler()
    f.sync.uploadArchive=async()=>{
      if(mode==='failure')throw Error('unavailable')
      return {success:false,deferred:true,changed:false,message:'waiting'}
    }
    f.page.autoCatalogDirty=true
    await f.page.runAutoCloudSync(true)
    assert.equal(f.page.autoCatalogDirty,true)
    assert.equal(f.page.autoCloudSyncRunning,false)
  }
})

test('the first upload is still guarded for a fresh empty Huawei library',async()=>{
  class Huawei{async head(){return null}}
  const f=scenario({},Huawei)
  f.sync.clientFromConfig=()=>new Huawei()
  f.state.sha=''
  f.state.remote=null
  f.PreferencesUtil.getCloudProvider=()=> 'huawei'
  f.sync.waitForFileSyncCompleted=()=>true
  f.sync.pullArchiveWithFallback=async()=>null
  f.db.queryAllLiteratureItems=async()=>[]
  const result=await f.run()
  assert.equal(result.success,false)
  assert.equal(result.deferred,true,result.message)
  assert.deepEqual(f.state.writes,[])
  assert.deepEqual(f.calls.ack,[])
  assert.equal(f.calls.archive,0)
})

test('changing a target during a slow queue read never publishes under the other account',async()=>{
  const f=scenario({uploadIds:[8],eventId:51})
  f.db.cloudAutoWork=async()=>{f.PreferencesUtil.cloudTargetPrefix=()=> 'other|';return f.pending}
  const result=await f.run()
  assert.equal(result.success,false)
  assert.deepEqual(f.calls.ack,[])
  assert.deepEqual(f.state.writes,[])
  assert.deepEqual([...f.hints],[])
  assert.equal(f.sync.isSyncInProgress(),false)
})

test('a previously completed deletion still wins over an old queue of legacy downloads',async()=>{
  const f=scenario()
  const key='cloudAuto.v1.'+f.PreferencesUtil.cloudTargetPrefix()
  const old={cursor:0,retry:[],legacy:[51,52,51]}
  f.hints.set(key,JSON.stringify(old))
  f.db.filterLegacyCloudDownloads=async ids=>{assert.deepEqual(ids,[51,52]);return [52]}
  f.sync.downloadItemZips=async(...args)=>{f.calls.down.push(args[5]);args[6].add(52);return 1}
  const result=await f.run()
  assert.ok(result.success,result.message)
  assert.deepEqual(f.calls.down,[[52]])
  assert.equal(f.hints.get(key),'')
})

test('catalog-only notification with no attachment event publishes normally',async()=>{
  const f=scenario()
  f.state.localSha='edited-subscription'
  const result=await f.sync.uploadArchive(ctx,noop,false,false,[],true)
  assert.ok(result.success,result.message)
  assert.equal(result.catalogPublished,true)
  assert.equal(f.state.writes.length,1)
  assert.deepEqual(f.calls.up,[])
  assert.deepEqual(f.calls.down,[])
  assert.equal(f.calls.ack[0][1],0)
})

test('a stalled first batch advances through the rest just once before backing off',async()=>{
  const f=scenario({downloadIds:Array.from({length:21},(_,i)=>i+1)})
  for(let i=0;i<3;i++){
    const result=await f.run()
    assert.equal(result.deferred,true)
    assert.equal(result.moreDownloads,i<2)
  }
  assert.deepEqual(f.calls.down.flat(),f.pending.downloadIds)
  assert.deepEqual(f.calls.up,[])
})

test('technical retry notices never crowd real synchronization entries out of the latest five',()=>{
  const {Pref,kv}=preferences()
  Pref.getCloudProvider=()=> 'huawei'
  const old=['95|A','94|自动重试已耗尽，等待下次同步触发','93|B','92|云盘数据未送达，15分钟后自动重试 (4/4)',
    '91|C','90|D','89|E','88|F']
  kv.set('huaweiCloudActivityLog',old.join('\n'))
  assert.deepEqual(Pref.getCloudActivityLog(),['95|A','93|B','91|C','90|D','89|E'])
  assert.equal(kv.get('huaweiCloudActivityLog').split('\n').length,5)
})

for(const provider of ['huawei','webdav'])test(provider+' retries use one scoped timer and no extra log rows',()=>{
  const f=scenario(), log=[]
  f.PreferencesUtil.getCloudProvider=()=>provider
  f.PreferencesUtil.appendCloudActivityLog=s=>log.push(s)
  f.PreferencesUtil.isCloudSyncConfigured=()=>true
  const timers=new Map(), native=global.setTimeout, cancel=global.clearTimeout
  let clock=0
  try{
    global.setTimeout=(cb,delay)=>{timers.set(++clock,{cb,delay});return clock}
    global.clearTimeout=id=>timers.delete(id)
    for(const delay of [60000,300000,900000,900000]){
      f.sync.scheduleDeferredPullRetry(true)
      f.sync.scheduleDeferredPullRetry(true)
      assert.equal(timers.size,1)
      const [id,{cb,delay:ms}]=[...timers][0]
      assert.equal(ms,delay)
      timers.delete(id);cb()
    }
    f.sync.scheduleDeferredPullRetry(true)
    assert.equal(timers.size,0)
    assert.deepEqual(log,[])
    f.sync.cancelDeferredPullRetry()
    f.sync.scheduleDeferredPullRetry(true)
    assert.equal(timers.size,1)
    const stamp=f.state.pdfVersion
    f.PreferencesUtil.cloudTargetPrefix=()=> 'another'
    ;[...timers.values()][0].cb()
    assert.equal(f.state.pdfVersion,stamp)
    assert.equal(f.sync.deferredRetryAttempts,0)
  }finally{
    global.setTimeout=native
    global.clearTimeout=cancel
  }
})

test('an external edit can restart the retry ladder after exhaustion',()=>{
  const f=scheduler()
  f.sync.deferredRetryAttempts=4
  f.page.onCloudSyncDataVersionChanged()
  assert.ok(f.events.includes('cancel'))
  assert.ok(f.page.autoCatalogDirty)
})

test('a local events lookup failure is recoverable and does not suppress the sync',async()=>{
  const f=scheduler()
  f.db.hasPendingCloudSyncEvents=async()=>{throw Error('busy')}
  await f.page.runAutoCloudSync(true)
  assert.deepEqual(f.events,[['sync',false,false],'cancel'])
})

test('a busy incremental queue is reported as deferred and does not touch the network or the journal',async()=>{
  const f=scenario()
  f.db.cloudAutoWork=async()=>{throw Error('busy')}
  const result=await f.run()
  assert.equal(result.success,false)
  assert.equal(result.deferred,true)
  assert.ok(f.calls.report)
  assert.deepEqual(f.calls.report.autoSteps,['prepare'])
  assert.equal(f.calls.archive,0)
  assert.deepEqual(f.state.writes,[])
  assert.deepEqual(f.calls.ack,[])
})

test('409 and 503 are normal pending counts and must not impose a thirty-minute pause',async()=>{
  for(const count of [408,409,410,503]){
    const f=scheduler()
    f.sync.uploadArchive=async()=>({success:false,deferred:true,changed:true,moreDownloads:true,
      message:'还有 '+count+' 篇文献等待接收 PDF，已保留下载任务。'})
    await f.page.runAutoCloudSync()
    assert.ok(!f.page.autoCloudRetryUntil)
    assert.deepEqual(f.events,['cancel',['schedule',3500,undefined]])
  }
})

test('a genuine provider HTTP limit still triggers cooldown',async()=>{
  for(const response of [{rateLimited:true,message:'请稍后重试'},{message:'HTTP 503'},{message:'(HTTP 409)'}]){
    const f=scheduler()
    f.sync.uploadArchive=async()=>({success:false,...response})
    const start=Date.now()
    await f.page.runAutoCloudSync()
    assert.ok(f.page.autoCloudRetryUntil>=start+30*60000)
  }
})

test('attachment-only failures do not let a deferred catalog report a successful full sync',async()=>{
  const f=scenario({downloadIds:[8],hasChanges:true,eventId:21})
  const result=await f.run()
  assert.equal(result.deferred,true)
  assert.equal(result.success,false)
  assert.equal(result.catalogPublished,true)
  assert.ok(!f.state.successMarked)
})

test('a batch containing only unavailable files continues without resetting gradual backoff',async()=>{
  const f=scheduler()
  const pending=scenario({downloadIds:Array.from({length:11},(_,n)=>n+1)})
  f.sync.uploadArchive=pending.run
  for(let pass=0;pass<4;pass++){
    f.events.length=0
    await f.page.runAutoCloudSync()
    assert.deepEqual(f.events,[['schedule',3500,undefined]])
    f.events.length=0
    await f.page.runAutoCloudSync()
    assert.deepEqual(f.events,['backoff'])
  }
})

test('an old preserved manifest cannot overwrite a different incoming proof',async()=>{
  const f=scenario({hasChanges:true,eventId:17})
  f.state.etag='"prior"'
  f.state.localSha='edited'
  const transfer=f.LibraryTransferService, merge=transfer.importLibraryFile, snapshot=transfer.exportLibraryFile
  const proof='7'.repeat(64)+':'
  transfer.importLibraryFile=(...args)=>({...merge(...args),cloudOriginalOffers:new Map([[3,proof+'b'.repeat(64)]])})
  transfer.exportLibraryFile=(...args)=>({...snapshot(...args),cloudOriginals:new Map([[3,proof+'a'.repeat(64)]])})
  const result=await f.run()
  assert.equal(result.success,false)
  assert.match(result.message,/原件|原始附件|original/i)
  assert.deepEqual(f.state.writes,[])
  assert.deepEqual(f.calls.ack,[])
  assert.deepEqual(f.calls.up,[])
})

test('reconstructing invalid cursor hints uses the catalog and database instead of getting stuck',async()=>{
  for(const data of ['{', 'null', '{"legacy":{},"retry":[]}']){
    const f=scenario({uploadIds:[17]})
    const key='cloudAuto.v1.'+f.PreferencesUtil.cloudTargetPrefix()
    f.hints.set(key,data)
    const result=await f.run()
    assert.ok(result.success,result.message)
    assert.deepEqual(f.state.imports,['A'])
    assert.deepEqual(f.calls.up,[[17]])
    assert.equal(f.hints.get(key),'')
  }
})

test('download validation prefers the active version over a supplement or a different destination',async()=>{
  const f=scenario({downloadIds:[7]})
  f.sync.identityKeyFor=item=>String(item.id)
  f.sync.downloadItemZips=f.downloadItemZips
  const seen=[]
  f.db.pendingPdfVersions=()=>[
    {cloud:true,digest:'a'.repeat(64),cloudTarget:'another|'},
    {cloud:true,digest:'b'.repeat(64),supplement:true},
    {cloud:true,digest:'c'.repeat(64),cloudTarget:f.PreferencesUtil.cloudTargetPrefix()}
  ]
  f.sync.fetchItemZip=async(...args)=>{seen.push(args[8]);args[5].status=404;return null}
  await f.run()
  assert.deepEqual(seen,['c'.repeat(64)])
})

test('a cached ETag without a committed library baseline cannot bypass the first merge',async()=>{
  const f=scenario()
  f.state.sha=''
  f.state.localSha='current'
  const result=await f.run()
  assert.ok(result.success,result.message)
  assert.deepEqual(f.state.imports,['A'])
  assert.deepEqual(f.state.writes,[])
})

// Compose the scheduler and transfer pipeline with the SQLite-backed event queue.
function queueScenario(t){
  const src=readFileSync(join(__dirname,'auto-cloud-data.cjs'),'utf8')
  const sqlite=Function('require','__dirname',src.slice(0,src.indexOf("test('reading progress"))+
    'return fixture')(require,__dirname)
  const f=scenario(), s=sqlite(t), scope=f.PreferencesUtil.cloudTargetPrefix()
  for(const fn of ['cloudAutoWork','saveCloudAutoHints','archiveHint','completeCloudSyncEventsCreatedBefore',
    'completePublishedAttachments','filterLegacyCloudDownloads','hasPendingCloudSyncEvents']){
    f.db[fn]=s.D[fn].bind(s.D)
  }
  f.db.cloudEventBoundary=()=>s.D.cloudEventBoundary()
  f.PreferencesUtil.isCloudSyncConfigured=()=>true
  return {f,s,scope,manual:()=>f.sync.uploadArchive(ctx,noop,true)}
}

for(const before of [0,1])test('manual cutoff protects postexport edits after clock rollback, prior='+before,async t=>{
  const {f,s,scope,manual}=queueScenario(t)
  s.paper(1)
  await s.receipt(1,{scope})
  if(before)s.queue(1,'details')
  let edit
  f.sync.uploadItemZips=async()=>{edit=s.queue(1,'update','file',Date.now()-5000);return 0}
  const result=await manual()
  assert.ok(result.success,result.message)
  assert.deepEqual(s.pending(),[edit])
  assert.equal(await f.sync.hasAutoCloudWork(scope),true)
  assert.deepEqual((await s.D.cloudAutoWork(scope)).uploadIds,[1])
})

test('manual cutoff read error stops before remote work and leaves the journal intact',async()=>{
  const f=scenario()
  f.db.cloudEventBoundary=async()=>{throw Error('busy')}
  const result=await f.sync.uploadArchive(ctx,noop,true)
  assert.equal(result.success,false)
  assert.deepEqual(f.calls.ack,[])
  assert.equal(f.calls.archive,0)
  assert.deepEqual(f.state.writes,[])
  assert.equal(f.sync.isSyncInProgress(),false)
})

test('manual confirmation retires an automatic retry without causing a second export',async t=>{
  const {f,s,scope,manual}=queueScenario(t)
  s.paper(1)
  await s.receipt(1,{scope})
  await s.D.saveCloudAutoHints(scope,JSON.stringify({legacy:[],retry:[1],cursor:0}))
  f.sync.uploadItemZips=async(...args)=>{f.calls.up.push(args[5]);args[6]?.add(1);return 0}
  const result=await manual()
  assert.ok(result.success,result.message)
  assert.equal((await f.run()).success,true)
  assert.deepEqual(f.calls.up,[undefined])
  assert.equal(f.calls.archive,1)
  assert.equal(await s.D.archiveHint('cloudAuto.v1.'+scope),'')
})

test('manual cleanup preserves another destination, unconfirmed retries and download rotation',async t=>{
  const {f,s,scope,manual}=queueScenario(t)
  const hints={legacy:[7,9],retry:[1,2,3],cursor:9,unchecked:1}
  await s.D.saveCloudAutoHints(scope,JSON.stringify(hints))
  await s.D.saveCloudAutoHints('huawei|',JSON.stringify(hints))
  f.sync.uploadItemZips=async(...args)=>{args[6]?.add(2);return 0}
  const result=await manual()
  assert.ok(result.success,result.message)
  assert.deepEqual(JSON.parse(await s.D.archiveHint('cloudAuto.v1.'+scope)),{...hints,retry:[1,3]})
  assert.deepEqual(JSON.parse(await s.D.archiveHint('cloudAuto.v1.huawei|')),hints)
})

for(const mode of ['failed','newer queue','target switched'])test('manual retry cleanup keeps hints on '+mode,async t=>{
  const {f,s,scope,manual}=queueScenario(t)
  const old=JSON.stringify({legacy:[],retry:[1],cursor:0}), next=JSON.stringify({legacy:[8],retry:[1,2],cursor:8})
  await s.D.saveCloudAutoHints(scope,old)
  f.sync.uploadItemZips=async(...args)=>{
    args[6]?.add(1)
    if(mode==='failed')throw Error('another upload failed')
    if(mode==='newer queue')await s.D.saveCloudAutoHints(scope,next)
    if(mode==='target switched')f.PreferencesUtil.cloudTargetPrefix=()=> 'other|'
    return 0
  }
  const result=await manual()
  assert.equal(result.success,mode==='newer queue')
  assert.equal(await s.D.archiveHint('cloudAuto.v1.'+scope),mode==='newer queue'?next:old)
  assert.equal(await s.D.archiveHint('cloudAuto.v1.other|'),'')
})

test('exhausted WebDAV PDF request budget keeps the bounded automatic retry ladder',async()=>{
  const f=scenario({eventId:7,hasChanges:true,uploadIds:[2]})
  const b=zipBatch(f)
  b.record(2)
  f.sync.uploadItemZips=f.uploadItemZips
  f.sync.requestBudgetExhausted=()=>true
  const index=scheduler()
  index.sync.uploadArchive=f.run
  await index.page.runAutoCloudSync(false)
  assert.equal(f.calls.report.files[0].waiting,true)
  assert.deepEqual(index.events,['backoff'])
  assert.deepEqual(f.calls.ack,[])
  assert.deepEqual(JSON.parse([...f.hints.values()][0]).retry,[2])
})

test('hard ZIP failures and manual requests do not acquire automatic budget retries',async()=>{
  const f=scenario({eventId:7,hasChanges:true,uploadIds:[2]})
  f.sync.uploadItemZips=async()=>{throw Error('invalid PDF')}
  const hard=await f.run()
  assert.equal(hard.success,false)
  assert.equal(hard.deferred,false)
  f.sync.uploadItemZips=async()=>{f.sync.fileIssue(2,'title',1,0,true);throw Error('waiting')}
  const manual=await f.sync.uploadArchive(ctx,noop,true)
  assert.equal(manual.success,false)
  assert.equal(manual.deferred,false)
})

test('durable catalog revisions survive process restart and only acknowledge the captured revision',async()=>{
  const f=scenario(), seen=[]
  const scope=f.PreferencesUtil.cloudTargetPrefix()
  let revision=3
  f.PreferencesUtil.getPendingCloudCatalog=target=>target===scope?revision:0
  f.PreferencesUtil.confirmCloudCatalog=(target,n)=>{seen.push([target,n]);if(target===scope&&n===revision)revision=0}
  f.state.localSha='new-order'
  assert.equal(await f.sync.hasAutoCloudWork(scope),true)
  const original=f.LibraryTransferService.exportLibraryFile
  f.LibraryTransferService.exportLibraryFile=(...args)=>{revision=4;return original(...args)}
  assert.ok((await f.run()).success)
  assert.deepEqual(seen,[[scope,3]])
  assert.equal(revision,4)
  assert.equal(await f.sync.hasAutoCloudWork(scope),true)
  assert.ok((await f.run()).success)
  assert.deepEqual(seen,[[scope,3],[scope,4]])
  assert.equal(await f.sync.hasAutoCloudWork(scope),false)
})

test('delayed manual Huawei confirmation keeps the original catalog and event boundaries',async t=>{
  const {f,s,manual}=queueScenario(t)
  const scope='huawei|', key='cloudAuto.v1.'+scope
  const seen=[]
  let revision=5
  f.PreferencesUtil.cloudTargetPrefix=()=>scope
  f.PreferencesUtil.getCloudProvider=()=> 'huawei'
  f.PreferencesUtil.getPendingCloudCatalog=()=>revision
  f.PreferencesUtil.confirmCloudCatalog=(target,value)=>seen.push([target,value])
  s.paper(1)
  const prior=s.queue(1,'details')
  const saved=JSON.stringify({legacy:[],retry:[1],cursor:0})
  await s.D.saveCloudAutoHints(scope,saved)
  Object.assign(f.sync,{
    waitForFileSyncCompleted:async()=>true,
    waitForFileSyncRound:async()=> 'timeout',
    confirmArchive:async()=>true,
    uploadItemZips:async(...args)=>{args[6]?.add(1);return 0}
  })
  const result=await manual()
  assert.equal(result.deferred,true,result.message)
  assert.deepEqual(seen,[])
  assert.deepEqual(s.pending(),[prior])
  assert.equal(await s.D.archiveHint(key),saved)
  const previous={...f.calls.report,ended:Date.now()}
  f.state.pdfVersion=previous
  f.sync.waitForFileSyncRound=async()=> 'completed'
  revision=6
  const later=s.queue(1,'update','file',Date.now()-7000)
  await f.sync.checkPublication(previous)
  assert.deepEqual(seen,[[scope,5]])
  assert.deepEqual(s.pending(),[later])
  assert.equal(await s.D.archiveHint(key),'')
})

for(const phase of ['catalog write','conflict download','ZIP folder','ZIP HEAD'])test('WebDAV budget pause during '+phase+' remains resumable',async()=>{
  const f=scenario({eventId:7,hasChanges:true,uploadIds:[2]})
  const paused=()=>Object.assign(reply(0),{ok:false,budgetPaused:true})
  if(phase.startsWith('ZIP')){
    zipBatch(f)
    f.sync.uploadItemZips=f.uploadItemZips
    if(phase==='ZIP folder')f.sync.ensureRemoteFolder=async(_c,dir)=>{if(dir==='attachments')throw Error(f.sync.MIRROR_PAUSED)}
    else {
      const head=f.client.head
      f.client.head=path=>path.includes('attachments/')?paused():head(path)
    }
  }else{
    f.state.localSha='changed'
    f.sync.putGuarded=async()=>phase==='catalog write'?paused():reply(412)
    f.sync.pullArchiveWithFallback=async()=>paused()
  }
  const result=await f.run()
  assert.equal(result.success,false,result.message)
  assert.equal(result.deferred,true,result.message)
  assert.deepEqual(f.calls.ack,[])
  assert.deepEqual(f.state.writes,[])
})

test('manual sync leaves optional resume hints alone if only the hint lookup failed',async t=>{
  const {f,s,scope,manual}=queueScenario(t)
  const saved=JSON.stringify({legacy:[6],retry:[1],cursor:0})
  await s.D.saveCloudAutoHints(scope,saved)
  f.db.archiveHint=async()=>{throw Error('cursor unavailable')}
  const result=await manual()
  assert.ok(result.success,result.message)
  assert.equal(await s.D.archiveHint('cloudAuto.v1.'+scope),saved)
})

test('a fresh WebDAV budget window confirms the one outstanding ZIP without another PUT',async()=>{
  const f=scenario({eventId:7,hasChanges:true,uploadIds:[2]})
  f.PreferencesUtil.getCloudRemoteDir=()=> 'Citeora'
  const b=zipBatch(f)
  b.record(2)
  f.sync.uploadItemZips=f.uploadItemZips
  const page=scheduler()
  page.sync.uploadArchive=f.run
  const start=WebDavClient.requestWindowStart, count=WebDavClient.requestCount
  try {
    for(let i=0;i<WebDavClient.REQUEST_BUDGET;i++)WebDavClient.noteRequest()
    await page.page.runAutoCloudSync(false)
    assert.deepEqual(page.events,['backoff'])
    assert.deepEqual(JSON.parse([...f.hints.values()][0]).retry,[2])
    assert.equal(f.calls.ack.length,0)
    WebDavClient.requestWindowStart-=WebDavClient.REQUEST_WINDOW_MS+1
    await page.page.runAutoCloudSync(false)
    assert.deepEqual(page.events,['backoff','cancel'])
    assert.deepEqual([...f.hints.values()],[''])
    assert.equal(f.calls.ack[0][1],7)
    assert.deepEqual(f.state.writes,[])
    assert.deepEqual(b.puts,[])
  }finally{
    WebDavClient.requestWindowStart=start
    WebDavClient.requestCount=count
  }
})
