'use strict'
// Two separate in-memory libraries and the production JSONL export, merge,
// recovery journal and SQLite receipts. Simulate the HarmonyOS ZIP/file API.
const {test}=require('node:test')
const assert=require('node:assert/strict')
const fs=require('node:fs')
const {join}=require('node:path')
const source=fs.readFileSync(join(__dirname,'restore-identities.cjs'),'utf8')
function withPlatform(name) {
  if (name!=='node:fs') return require(name)
  return {...fs,readFileSync(path,...args) {
    const text=fs.readFileSync(path,...args)
    return path.endsWith('transfer.cjs') ?
      text.replace('return { db, rows, notes, files, attachments, make, add, state, restore,',
        'return { env, db, rows, notes, files, attachments, make, add, state, restore,') : text
  }}
}
const {receiver,legacyCopies,legacy,open,siblings,sha,marks,aBytes,bBytes}=Function('require','__dirname',
  source.slice(0,source.indexOf('async function verify(f'))+
  source.slice(source.indexOf('function legacyCopies(f)'),source.indexOf('for(const policy of',source.indexOf('function legacyCopies(f)')))+
  '\nreturn {receiver,legacyCopies,legacy,open,siblings,sha,marks,aBytes,bBytes}')(withPlatform,__dirname)
const context={cacheDir:'cache'}
const path='preserved.zip'
const pdf='%PDF-1.4\n'+aBytes+'\n%%EOF\n'
const extra='%PDF-1.4\n'+bBytes+'\n%%EOF\n'
const digest=sha(pdf)

function device(t) {
  const f=receiver(t)
  f.copies=legacyCopies(f)
  f.zip=new Map()
  f.env.zlib.decompressFile=(file,root)=>{
    assert.equal(file,path)
    for(const [name,bytes] of f.zip) f.files.set(root+'/'+name,bytes)
  }
  const names=folder=>[...new Set([...f.files.keys()].filter(k=>k.startsWith(folder+'/'))
    .map(k=>k.slice(folder.length+1).split('/')[0]))]
  f.env.fs.listFile=names
  f.env.fs.lstat=name=>({isDirectory:()=>names(name).length>0,
    isFile:()=>f.files.has(name),isSymbolicLink:()=>false,size:f.files.get(name)?.length})
  f.transfer.removeCreatedTree=root=>{
    for(const key of f.files.keys())if(key.startsWith(root+'/'))f.files.delete(key)
  }
  return f
}
async function sample(t,reader=true,supplement=true) {
  const a=device(t),b=device(t)
  const lines=legacy(a,undefined,[{...siblings[0],bytes:pdf}]).split('\n').map(JSON.parse)
  const item=lines.find(r=>r.recordType==='item').item
  if(!reader){
    item.annotationsJson='[]'
    item.annotationsModifiedTime=0
    item.readingState=null
  }
  await open(a,lines.map(x=>JSON.stringify(x)).join('\n')).restore('add')
  if(supplement)a.addPdf('22222222',extra,false)
  const cloud=await a.save()
  const key=await a.transfer.artifactIdentity(a.rows.get(1))
  const hashes=new Map(),proof=[]
  const json=await a.transfer.buildPreservedPdfArchiveJson(1,context,key,hashes,proof)
  const meta=JSON.parse(json)
  assert.equal(meta.kind,'citeora-preserved-pdf-v1')
  assert.deepEqual(Object.keys(meta).sort(),['digest','files','itemKey','kind'])
  assert.equal(hashes.get('11111111'),digest)
  a.zip.set('library.jsonl',json)
  for(const row of a.attachments)a.zip.set('files/'+row.id+'/'+row.fileName,a.files.get(row.path))
  b.zip=a.zip
  const check=()=>a.transfer.verifyPreservedPdfArchive(path,context,key,digest,hashes)
  const restore=()=>b.transfer.importPreservedPdfArchive(path,context,b.rows.get(1),key,digest)
  return {a,b,cloud,key,hashes,check,restore,meta,proof}
}

test('a revised supplement gets a new proof while the previous package remains recoverable',async t=>{
  const {a,b,cloud,key,proof,restore}=await sample(t)
  await b.receive(cloud)
  const expected=[],updated=[]
  assert.equal(await b.transfer.pendingPreservedPdfDigest(1,expected),digest)
  assert.deepEqual(proof,expected)
  assert.match(proof[0],new RegExp('^'+digest+':[a-f0-9]{64}$'))
  const supplement=a.attachments.find(f=>!f.isPrimary)
  a.files.set(supplement.path,extra.replaceAll('B','C'))
  await a.transfer.buildPreservedPdfArchiveJson(1,context,key,new Map(),updated)
  assert.notDeepEqual(updated,proof)
  const c=device(t)
  const latest=await a.save()
  assert.notEqual(latest.hash,cloud.hash)
  await c.receive(latest)
  const current=[]
  assert.equal(await c.transfer.pendingPreservedPdfDigest(1,current),digest)
  assert.deepEqual(current,updated)
  assert.ok((await restore()).success)
})

test('a peer may relay a pending main archive to a third device before any downloads',async t=>{
  const {a,b,cloud,key,proof}=await sample(t)
  await b.receive(cloud)
  const relay=await b.save()
  assert.equal(b.attachments.length,0)
  const c=device(t),received=[]
  await c.receive(relay)
  assert.equal(await c.transfer.pendingPreservedPdfDigest(1,received),digest)
  assert.deepEqual(received,proof)
  c.zip=new Map([...a.zip].map(([name,bytes])=>['unpacked/'+name,bytes]))
  const imported=await c.transfer.importPreservedPdfArchive(path,context,c.rows.get(1),key,digest)
  assert.ok(imported.success,imported.message)
  assert.equal(c.attachments.length,2)
  assert.equal((await c.db.queryPdfReadingState(1)).currentPage,siblings[0].page)
  assert.equal((await c.db.queryPdfAnnotationSnapshot(1)).annotationsJson,marks('A',30).annotationsJson)
})

test('an older relay cannot retire a proof but an explicit replacement retires only the pointer',async t=>{
  const {b,cloud,proof}=await sample(t)
  await b.receive(cloud)
  const older=device(t)
  await older.receive(cloud)
  const [legacy]=await older.db.pendingPdfVersions(1)
  delete legacy.preservedPdfProof
  older.run('UPDATE citeora_app_metadata SET metadataValue=? WHERE metadataKey=?',
    JSON.stringify(legacy),'pdfVersion:1:pending:'+digest)
  await b.receive(await older.save())
  const stillQueued=[]
  assert.equal(await b.transfer.pendingPreservedPdfDigest(1,stillQueued),digest)
  assert.deepEqual(stillQueued,proof)
  older.run("DELETE FROM citeora_app_metadata WHERE metadataKey LIKE 'pdfVersion:1:pending:%'")
  await b.receive(await older.save())
  assert.equal(await b.transfer.pendingPreservedPdfDigest(1),digest)
  older.addPdf('33333333',extra)
  await b.receive(await older.save())
  assert.equal(await b.transfer.pendingPreservedPdfDigest(1),'')
  const history=(await b.db.pendingPdfVersions(1)).find(v=>v.digest===digest)
  assert.equal(history.preservedPdfProof,undefined)
  assert.equal(history.reading.currentPage,siblings[0].page)
  assert.equal(history.marks.annotationsJson,marks('A',30).annotationsJson)
})

test('a missing legacy queue API differs from a failed database read',async t=>{
  const f=device(t)
  f.db.pendingPdfVersions=undefined
  assert.equal(await f.transfer.pendingPreservedPdfDigest(1),'')
  f.db.pendingPdfVersions=()=>{throw new Error('queue read failed')}
  await assert.rejects(f.transfer.pendingPreservedPdfDigest(1),/queue read failed/)
})

test('SQL ZIP priority bypasses a prior 404 and avoids both starvation and legacy mirror replacement',async t=>{
  const {b,cloud}=await sample(t)
  await b.receive(cloud)
  for(let i=2;i<17;i++)b.add({doi:'10.1234/newer'+i,dateModified:200+i})
  const {db,all,run}=b
  db.queryLiteratureItemsFromSql('SELECT id FROM local_articles')
  run('CREATE TABLE attachments(itemId INTEGER)')
  run('CREATE TABLE cloud_sync_objects(objectKey TEXT, itemKey TEXT, syncState TEXT, modifiedAt INTEGER)')
  run("INSERT INTO cloud_sync_objects VALUES('test|1',?,'absent',200)",b.rows.get(1).doi)
  run("INSERT INTO cloud_sync_objects VALUES('test|16',?,'absent',200)",b.rows.get(16).doi)
  db.store.querySql=(q,args)=>{
    const rows=all(q,...args)
    let i=-1
    return {goToNextRow:()=>++i<rows.length,close(){},getColumnIndex:k=>Object.keys(rows[i]).indexOf(k),
      getString:n=>Object.values(rows[i])[n],getLong:n=>Object.values(rows[i])[n],
      isColumnNull:n=>Object.values(rows[i])[n]==null}
  }
  db.readLiteratureItemFromRow=cursor=>b.rows.get(cursor.getLong(cursor.getColumnIndex('id')))
  const candidates=async(channel,limit=10)=>(await db.queryLiteratureItemsWithoutPdf(
    limit,100,'test|',row=>row.doi,channel)).map(r=>r.id)
  const zip=await candidates(true)
  assert.equal(zip[0],1)
  assert.equal(zip.length,10)
  assert.ok(!zip.includes(16))
  assert.equal((await candidates(undefined))[0],15)
  run('DELETE FROM cloud_sync_objects')
  assert.ok(!(await candidates(false,500)).includes(1))
  assert.equal((await candidates(true,1))[0],1)
  run('INSERT INTO attachments VALUES(1)')
  assert.ok(!(await candidates(true,500)).includes(1))
  run('DELETE FROM attachments')
  run('UPDATE local_articles SET deletedAt=1 WHERE id=1')
  assert.ok(!(await candidates(true,500)).includes(1))
})

for(const reader of [false,true])test('preserved copy requires main library designation and recovers its exact reader, reader='+reader,async t=>{
  const {a,b,cloud,check,restore,meta}=await sample(t,reader)
  assert.equal(await check(),true)
  assert.equal(await b.transfer.pendingPreservedPdfDigest(1),'')
  await b.receive(cloud)
  assert.equal(await b.transfer.pendingPreservedPdfDigest(1),digest)
  assert.equal((await b.save()).hash,cloud.hash,'relaying the library must retain the queued proof')
  // The isolated object cannot supply article metadata or an alternate reader.
  meta.item={title:'wrong',annotationsJson:marks('wrong',200).annotationsJson}
  meta.readingState={currentPage:111,lastReadTime:500}
  meta.files[0].promotionDigest=digest
  b.zip.set('library.jsonl',JSON.stringify(meta))
  b.db.migrationIdReserved=id=>id==='11111111'
  const result=await restore()
  assert.ok(result.success,result.message)
  assert.equal(result.preservedLegacyPdfs,1)
  assert.equal(result.attachments,2)
  assert.equal(b.copies.get('bbbbbbbb'),digest)
  assert.equal(b.attachments.find(r=>r.isPrimary).promotionDigest,undefined)
  assert.equal(b.files.get(b.attachments.find(r=>r.isPrimary).path),pdf)
  assert.equal(b.files.get(b.attachments.find(r=>!r.isPrimary).path),extra)
  assert.equal(b.rows.get(1).title,a.rows.get(1).title)
  assert.equal(await b.transfer.pendingPreservedPdfDigest(1),'')
  assert.equal((await b.db.queryPdfReadingState(1))?.currentPage,reader?siblings[0].page:undefined)
  assert.equal((await b.db.queryPdfAnnotationSnapshot(1))?.annotationsJson,reader?marks('A',30).annotationsJson:undefined)
  assert.equal((await b.save()).hash,cloud.hash,'remapped storage handles must not change the manifest')
  assert.equal((await restore()).success,false)
  assert.equal(b.attachments.length,2)
  await assert.rejects(b.transfer.buildSingleItemArchiveJson(1,context),/Unconfirmed PDF revision/)
})

for(const change of ['receipt','bytes','size','pin','now valid','wrong owner'])test('no implicit promotion or receipt bypass, '+change,async t=>{
  const {a,key}=await sample(t,false,false)
  const row=a.attachments[0]
  if(change==='receipt')a.copies.clear()
  if(change==='bytes')a.files.set(row.path,extra)
  if(change==='size')row.fileSize++
  if(change==='pin')row.promotionDigest=digest
  if(change==='now valid')a.storage.verifyPdfRevision=()=>true
  if(change==='wrong owner')a.rows.get(1).doi='10.1234/wrong'
  await assert.rejects(a.transfer.buildPreservedPdfArchiveJson(1,context,key,new Map()))
  if(change!=='wrong owner'){
    const normal=await a.save()
    const entry=normal.text.trim().split('\n').map(JSON.parse).find(r=>r.recordType==='item')
    assert.equal(entry.item.preservedPdfProof,undefined)
  }
})

for(const change of ['primary','missing','extra','new checksum','renamed','duplicate','wrong owner','extra file','path'])test('rechecks every object member and the independent library proof, '+change,async t=>{
  const {a,b,cloud,check,restore,meta}=await sample(t)
  await b.receive(cloud)
  const secondary=meta.files.find(f=>!f.isPrimary)
  const member='files/'+secondary.id+'/'+secondary.fileName
  if(change==='primary')a.zip.set('files/11111111/paper.pdf',extra)
  if(change==='missing')a.zip.delete(member)
  if(change==='extra')a.zip.set(member,pdf)
  if(change==='new checksum'){a.zip.set(member,pdf);secondary.sha256=digest}
  if(change==='renamed'){a.zip.delete(member);secondary.fileName='other.pdf';a.zip.set('files/22222222/other.pdf',extra)}
  if(change==='duplicate')meta.files.push(secondary)
  if(change==='wrong owner')meta.itemKey+='-old'
  if(change==='extra file')a.zip.set('files/11111111/other.pdf',extra)
  if(change==='path')secondary.fileName='../wrong.pdf'
  a.zip.set('library.jsonl',JSON.stringify(meta))
  assert.equal(await check(),false)
  assert.equal((await restore()).success,false)
  assert.equal(b.copies.size,0)
  assert.equal(b.attachments.length,0)
  assert.equal(await b.transfer.pendingPreservedPdfDigest(1),digest)
  assert.equal((await b.db.queryPdfAnnotationSnapshot(1)),null)
  assert.ok(![...b.files.keys()].some(k=>k.startsWith('cache/')))
})

for(const change of ['unmarked','local primary','supplement','legacy path','local annotations','rebound','reader proof changed','copy failure','publication failure'])test('only a new empty matching owner may install protected bytes, '+change,async t=>{
  const {a,b,cloud,restore}=await sample(t)
  await b.receive(cloud)
  if(change==='unmarked'){
    a.copies.clear()
    await b.receive(await a.save())
    assert.equal(await b.transfer.pendingPreservedPdfDigest(1),'')
  }
  if(change==='local primary')b.addPdf('33333333',extra)
  if(change==='supplement')b.addPdf('33333333',extra,false)
  if(change==='legacy path')b.rows.get(1).filePath='Storage/33333333/old.pdf'
  if(change==='local annotations')Object.assign(b.state,{annotations:marks('local',21).annotationsJson,revision:21})
  if(change==='rebound')b.rows.get(1).doi='10.1234/rebound'
  if(change==='reader proof changed'){
    const copy=b.storage.saveFileToHexStorage
    b.storage.saveFileToHexStorage=(...args)=>{
      b.run("DELETE FROM citeora_app_metadata WHERE metadataKey LIKE 'pdfVersion:1:pending:%'")
      return copy(...args)
    }
  }
  if(change==='copy failure'){
    const copy=b.storage.saveFileToHexStorage
    b.storage.saveFileToHexStorage=(id,...args)=>id==='22222222'?null:copy(id,...args)
  }
  if(change==='publication failure')b.state.sync=false
  assert.equal((await restore()).success,false)
  assert.equal(b.copies.size,0)
  assert.equal(b.attachments.length,['local primary','supplement'].includes(change)?1:0)
  assert.equal((await b.db.queryPdfReadingState(1)),null)
  assert.equal((await b.db.queryPdfAnnotationSnapshot(1))?.annotationsJson,
    change==='local annotations'?marks('local',21).annotationsJson:undefined)
})
