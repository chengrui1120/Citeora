'use strict'
const { test } = require('node:test')
const assert = require('node:assert/strict')
const { createHash } = require('node:crypto')
const { readFileSync } = require('node:fs')
const path = require('node:path')
const read = name => readFileSync(path.join(__dirname, name),'utf8')
const cloud = read('cloud.cjs')
const { fixture, reply, bytes, text, WebDavResponse, load, Sha256Compat } = Function('require','__dirname',
  cloud.slice(0,cloud.indexOf("test('a missing second PDF")) +
  cloud.slice(cloud.indexOf('function fixture('),cloud.indexOf('function zipReceipts(')) +
  '\nreturn {fixture,reply,bytes,text,WebDavResponse,load,Sha256Compat}')(require,__dirname)
const confirm = read('confirm-sync.cjs')
const pipeline = Function('require','__dirname',
  confirm.slice(0,confirm.indexOf("test('Published totals")) +
  confirm.slice(confirm.indexOf('function pipeline('),confirm.indexOf('for (const scenario of')) +
  '\nreturn pipeline')(require,__dirname)
const hash = value => createHash('sha256').update(value).digest('hex')
const noop = () => {}

function pass() {
  const f = pipeline()
  let records = 2, current = hash('zip'), published = hash('metadata'), receipt = '', puts = 0
  f.local.contentSha = published
  const initial = Date.now() - 10000
  receipt = [current,published,initial,records].join(':')
  Object.assign(f.prefs,{getCloudPushedSha:()=>published,setCloudPushedSha:value=>{published=value}})
  Object.assign(f.db,{archiveHint:k=>k==='cloudMerged.v1.'+f.target ? receipt : '',
    rememberCloudMerge:(scope,value)=>{assert.equal(scope,f.target);receipt=value},
    queryLocalArticleCount:()=>records})
  let uploads = 0
  Object.assign(f.sync,{bufferDigest:()=>current,mountedDigest:()=>current,
    uploadItemZips:()=>{uploads++;return 0},putGuarded:()=>{puts++;return f.response}})
  const snapshot=f.transfer.exportLibraryFile()
  snapshot.contentSha=published
  f.transfer.exportLibraryFile=()=>snapshot
  return {f,initial,snapshot,stats:()=>({puts,receipt,uploads}), change:()=>{current=hash('replacement')},
    missing:()=>{records=1},set:value=>{receipt=value}}
}
test('confirmed Huawei snapshot skips merge and PUT but still checks unfinished packages and retains audit deadline',async()=>{
  const {f,initial,stats,snapshot}=pass()
  const result=await f.run()
  assert.equal(result.success,true,result.message)
  assert.deepEqual(f.events,['promote'])
  assert.equal(stats().puts,0)
  assert.equal(stats().uploads,1)
  assert.equal(Number(stats().receipt.split(':')[2]),initial)
  snapshot.contentSha=hash('new local notes')
  assert.equal((await f.run()).success,true)
  assert.equal(stats().puts,1)
  assert.equal(stats().uploads,2)
  assert.equal(stats().receipt.split(':')[1],snapshot.contentSha)
})
for(const reason of ['same etag, new bytes','old checkpoint','smaller database','invalid checkpoint','conflict decisions']) {
  test('incremental catalog falls back to full merge for '+reason,async()=>{
    const {f,change,missing,stats,set}=pass()
    if(reason.startsWith('same'))change()
    if(reason.startsWith('old'))set(stats().receipt.replace(/:\d+:2$/,':1:2'))
    if(reason.startsWith('smaller'))missing()
    if(reason.startsWith('invalid'))set('bad')
    const result=reason==='conflict decisions' ?
      await f.sync.uploadArchive({cacheDir:'cache'},noop,true,false,[{choice:'local'}]) : await f.run()
    assert.equal(result.success,true,result.message)
    assert.equal(f.events[0],'commit')
  })
}
test('interrupted publication leaves no incremental shortcut for an unconfirmed snapshot',async()=>{
  const {f,stats,set}=pass()
  set('')
  f.verdict='timeout'
  assert.equal((await f.run()).success,false)
  assert.equal(stats().receipt,'')
})
test('322-item Huawei queue prioritizes nine pending items, submits nine once, and still verifies 313 receipts',async()=>{
  class Huawei {pathFor(){return 'mounted.zip'}}
  const f=fixture(Huawei)
  const {sync,db,PreferencesUtil:prefs}=f, client=new Huawei()
  const items=Array.from({length:322},(_,i)=>({id:i+1,title:'sample'}))
  const rows=new Map(items.map(({id})=>[id,[{id:String(id),itemId:id,isPrimary:true,fileSize:410}]]))
  const receipts=new Map(), remote=new Set(), packed=[], order=[]
  let writes=0,checks=0
  prefs.getCloudProvider=()=> 'huawei'
  const prefix=prefs.cloudTargetPrefix()
  for(let id=1;id<=313;id++){
    const path='attachments/'+id+'.zip'
    remote.add('Citeora/'+path)
    receipts.set(prefix+path,{itemId:id,itemKey:String(id),etag:'"tag"',
      sha256:sync.attachmentManifest(rows.get(id),{})+':'+hash('file')})
  }
  Object.assign(db,{queryAllLiteratureItems:()=>items.slice(),confirmedZipItems:()=>new Set([...receipts.values()].map(r=>r.itemId)),
    queryAttachmentsByItemId:id=>{order.push(id);return rows.get(id)},queryZipReceipt:p=>receipts.get(p)??null,
    upsertCloudSyncObject:(p,itemId,itemKey,a,b,c,sha256,d,status,etag)=>{
      if(status==='synced')receipts.set(p,{itemId,itemKey,etag,sha256})
    }})
  Object.assign(sync,{identityKeyFor:item=>String(item.id),itemZipName:key=>'attachments/'+key+'.zip',
    zipLookupKeys:(_item,key)=>[key],buildItemZip:id=>{packed.push(id);return 'tmp/zip'},
    mountedDigest:()=>{checks++;return hash('file')},waitForFileSyncRound:()=> 'completed',readAllBytes:()=>bytes('file')})
  Object.assign(client,{head:p=>remote.has(p)?reply(200,'"tag"'):null,getText:()=>null,
    putBuffer:(p,_bytes,tag)=>{assert.equal(tag,'');writes++;remote.add(p);return reply(201,'"tag"')}})
  await f.uploadItemZips({},client)
  assert.deepEqual(order.slice(0,9),[314,315,316,317,318,319,320,321,322])
  assert.deepEqual(packed,order.slice(0,9))
  assert.deepEqual([writes,checks,receipts.size],[9,322,322])
  await f.uploadItemZips({},client)
  assert.deepEqual([writes,checks,packed.length],[9,644,9])
})
test('a preservation proof never probes a previous normal ZIP or accepts its receipt',async()=>{
  const {client,run,state}=preserved()
  const paths=[],head=client.head
  client.head=path=>{paths.push(path);return head(path)}
  await run()
  assert.equal(paths.some(path=>path.endsWith('normal.zip')),false)
  assert.equal(state.puts,1)
})
test('conflict checks operate on submitted ZIPs only and never enumerate unrelated files',async()=>{
  const touched=[],cleared=[]
  class FileVersion{
    isFileConflict(uri){touched.push(uri);return true}
    clearFileConflict(uri){cleared.push(uri)}
  }
  const sync=load('CloudSyncService',{cloudSync:{FileVersion},fileUri:{getUriFromPath:path=>path},
    PreferencesUtil:{getCloudProvider:()=> 'huawei',cloudTargetPrefix:()=> 'H|'},hilog:{info:noop}})
  const suffix='attachments/1234567812345678.zip'
  await sync.clearCloudConflictFlags({cloudFileDir:'mount'},[
    {path:'H|'+suffix},{path:'OTHER|'+suffix},{path:'H|attachments/../other.zip'}])
  assert.deepEqual(touched,['mount/Citeora/'+suffix])
  assert.deepEqual(cleared,touched)
})
test('archive reads combine short chunks, reject EOF and identity changes, and always close',async()=>{
  for(const mode of ['short','zero','negative','changed','oversize','missing count']){
    const f=fixture()
    let pos=0,closed=0
    f.files.set('z',bytes('abcdefghi'))
    Object.assign(f.fs,{
      stat:()=>({size:9,ino:mode==='changed'&&pos?2:1}), close:()=>{closed++},
      read:(_fd,buf)=>{
        if(mode==='zero')return 0
        if(mode==='negative')return -1
        if(mode==='oversize')return buf.byteLength+1
        const data=new Uint8Array(f.files.get('z')).slice(pos,pos+2)
        new Uint8Array(buf).set(data);pos+=data.length
        if(mode!=='missing count')return data.length
      }})
    if(mode==='short') assert.equal(text(await f.sync.readAllBytes('z')),'abcdefghi')
    else await assert.rejects(f.sync.readAllBytes('z'))
    assert.equal(closed,1)
  }
})
test('chunked ZIP verification hashes all bytes, including a partial final chunk', async()=>{
  const large=Buffer.alloc(2*1024*1024+31,13)
  large[0]=2;large[large.length-1]=231
  assert.equal(await fixture().sync.bufferDigest(large.buffer),hash(large))
})
function preserved() {
  class Huawei { pathFor(){return 'mounted.zip'} }
  const f=fixture(Huawei)
  const client=new Huawei()
  const {sync,db,LibraryTransferService:transfer,PreferencesUtil:prefs}=f
  const row={id:'aaaaaaaa',itemId:1,isPrimary:true,fileName:'doc.pdf',fileSize:410}
  const item={id:1,title:'paper',dateModified:1}
  const digest=hash('primary'), proof=digest+':'+hash('list'), key='doi:paper'
  const snapshot={cloudOriginals:new Map([[1,proof]])}
  const state={puts:0,builds:0,pins:0,verified:0,original:'',receipt:null,valid:true,verdict:'completed'}
  prefs.getCloudProvider=()=>'huawei'
  Object.assign(db,{queryAllLiteratureItems:()=>[item],queryAttachmentsByItemId:()=>[row],
    queryZipReceipt:path=>path===state.receipt?.path&&state.receipt.status==='synced'?state.receipt:null,
    upsertCloudSyncObject:(path,itemId,itemKey,a,b,c,sha256,d,status,etag)=>{
      state.receipt={path,itemId,itemKey,sha256,status,etag}
    },markCloudSyncObjectPending:()=>{state.receipt.status='pending'},refreshBackupDigests:()=>{state.pins++}})
  Object.assign(sync,{identityKeyFor:()=>key,zipLookupKeys:()=>[key],itemZipName:()=> 'normal.zip',
    waitForFileSyncRound:()=>state.verdict,readAllBytes:()=>bytes('file'),
    buildItemZip:(_id,_context,_key,_manifest,pins,sizes,originals,proofs)=>{
      if(!originals)throw Error('Unconfirmed PDF revision')
      originals.set(row.id,digest);proofs.push(proof);state.builds++;return 'cache/out.zip'
    }})
  Object.assign(client,{head:path=>path===state.original?reply(200,'"new"'):null,
    getText:()=>null,getBuffer:path=>path===state.original?reply(200,'"new"','file'):null,
    putBuffer:(path,data,tag)=>{
      assert.equal(tag,'');assert.match(path,/attachments\/preserved-[0-9a-f]{64}\.zip$/)
      assert.equal(text(data),'file')
      state.puts++;state.original=path;return reply(201,'"new"')
    }})
  transfer.buildPreservedPdfArchiveJson=noop
  transfer.verifyPreservedPdfArchive=(_path,_context,owner,sha,digests)=>{
    state.verified++
    return state.valid && owner===key && sha===digest && digests.get(row.id)===digest
  }
  const run=()=>f.uploadItemZips({cacheDir:'cache'},client,0,0,snapshot)
  f.db.queryActiveLiteratureItemById=()=>item
  const retry=()=>f.uploadItemZips({cacheDir:'cache'},client,0,item.id)
  return {sync,state,run,retry,client,proof,digest,key,item,transfer,snapshot}
}
test('targeted retry remains bound to the original catalog even after an attachment edit',async()=>{
  const {retry,run,state,sync}=preserved()
  state.verdict='timeout'
  await assert.rejects(run())
  state.verdict='completed'
  const build=sync.buildItemZip
  sync.buildItemZip=(...args)=>{
    const result=build(...args)
    args[7][0]=args[7][0].split(':')[0]+':'+hash('new supplement')
    return result
  }
  await assert.rejects(retry())
  assert.equal(state.receipt.status,'pending')
  sync.buildItemZip=build
  await retry()
  assert.equal(state.receipt.status,'synced')
  assert.equal(state.puts,1)
})
test('a changed owner cannot publish an original under a new address after snapshot export',async()=>{
  const {run,state,transfer,snapshot}=preserved()
  snapshot.cloudOriginalOwners = new Map([[1,'doi:old']])
  transfer.publicItemIdentity=()=> 'doi:new'
  await assert.rejects(run(), /owner changed/)
  assert.equal(state.puts,0)
})
test('catalog-promised originals that missed the download window keep publication pending',async()=>{
  const {f,snapshot,stats,set}=pass()
  set('')
  snapshot.cloudPendingOriginals=new Map([[12,'waiting']])
  f.transfer.pendingPreservedPdfDigest=()=>hash('pending')
  const result=await f.run()
  assert.equal(result.success,false)
  assert.equal(stats().receipt,'')
  assert.equal(f.last().files[0].itemId,12)
  assert.equal(f.last().files[0].download,true)
  assert.equal(f.ack.includes('queue'),false)
})
test('short UTF-8 metadata writes never enter compression or upload',async()=>{
  const json='{"title":"研究 📄"}\n'
  for(const written of [0,1,json.length,Buffer.byteLength(json)]) {
    let compressed=0,closed=0
    const sync=load('CloudSyncService',{
      DBHelper:{queryAttachmentsByItemId:()=>[{id:'pdf',fileName:'a.pdf'}]},
      LibraryTransferService:{buildSingleItemArchiveJson:(_id,_ctx,_empty,_pins,digests)=>{
        digests.set('pdf','ok');return json
      },matchesItemMetadata:()=>true,safeSegment:v=>v},
      StorageService:{resolveAttachmentPath:()=> 'a.pdf',sha256File:()=> 'ok'},
      util:{TextEncoder:class {encodeInto(str){return new TextEncoder().encode(str)}}},
      fs:{OpenMode:{},open:()=>({fd:1}),close:()=>{closed++},write:()=>written,copyFile:noop},
      zlib:{CompressLevel:{},compressFile:()=>{compressed++}}
    })
    sync.ensureDirectory=sync.removeTreeSafe=noop
    const result=sync.buildItemZip(1,{cacheDir:'cache'},'doi:paper')
    if(written===Buffer.byteLength(json)) await result
    else await assert.rejects(result,/Incomplete ZIP metadata/)
    assert.equal(compressed,Number(written===Buffer.byteLength(json)))
    assert.equal(closed,1)
  }
})
test('isolated copy is create-only, never advances pins and does not repackage a confirmed original',async()=>{
  const {run,state}=preserved()
  await run()
  assert.equal(state.receipt.status,'synced')
  assert.ok(state.receipt.path.includes('preserved-'))
  await run()
  assert.deepEqual([state.builds,state.puts,state.verified,state.pins],[1,1,1,0])
})
test('timeout revalidates existing original and obtains a new receipt without a second PUT',async()=>{
  const {run,state}=preserved()
  state.verdict='timeout'
  await assert.rejects(run())
  assert.equal(state.receipt.status,'pending')
  state.verdict='completed'
  await run()
  assert.equal(state.receipt.status,'synced')
  assert.deepEqual([state.puts,state.verified,state.pins],[1,2,0])
})
test('damaged original package blocks first publication and cannot overwrite existing bytes',async()=>{
  const {run,state}=preserved()
  state.valid=false
  await assert.rejects(run())
  assert.equal(state.puts,0)
  state.valid=true
  await run()
  state.receipt=null;state.valid=false
  await assert.rejects(run())
  assert.equal(state.puts,1)
  assert.equal(state.receipt,null)
})
test('recovery uses the exact catalog proof, excludes normal aliases and never borrows their validator',async()=>{
  const {run,sync,client,state,item,transfer,digest,proof,key}=preserved()
  await run()
  let restored=0
  transfer.pendingPreservedPdfDigest=(_owner,proofs)=>{proofs.push(proof);return digest}
  transfer.importPreservedPdfArchive=(file,_ctx,target,owner,sha)=>{
    assert.equal(target,item);assert.equal(owner,key);assert.equal(sha,digest);restored++
    return {success:true}
  }
  const fetch=(t,required)=>sync.fetchItemZip({},client,item,key,'cache/local',t,undefined,'',required)
  const out=new WebDavResponse()
  assert.equal((await fetch(out,digest)).success,true)
  assert.equal(out.headers.etag,'')
  assert.equal(await fetch(out,hash('other')),null)
  assert.equal(out.status,412)
  state.original=''
  assert.equal(await fetch(out,digest),null)
  assert.equal(out.status,503)
  assert.equal(restored,1)
})
test('background hash worker and foreground fallback request digest-only verification, never a revision scan for a ZIP',async()=>{
  let calls=0
  const StorageService={sha256File:(path,fresh,compare,pdf,registration,options)=>{
    calls++;assert.deepEqual([path,fresh,compare,pdf,registration,options],['mounted.zip',true,'',false,false,{digestOnly:true}])
    return hash('zip')
  }}
  const client={pathFor:()=> 'mounted.zip'}, PreferencesUtil={getCloudProvider:()=> 'huawei'}
  for(const worker of [true,false]) {
    const taskpool={execute:fn=>{if(!worker)throw Error('unavailable');return fn()}}
    const sync=load('CloudSyncService',{StorageService,PreferencesUtil,taskpool,hashCloudFile:()=>hash('zip')})
    assert.equal(await sync.mountedDigest(client,'a.zip'),hash('zip'))
  }
  assert.equal(calls,1)
})
