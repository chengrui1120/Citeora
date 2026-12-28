'use strict'
// Suspend the actual data importer at a phase boundary. Retain the same
// SQLite store and discard the request, as a restarted process would.
const {test}=require('node:test')
const assert=require('node:assert/strict')
const {readFileSync}=require('node:fs')
const {join}=require('node:path')
const read=name=>readFileSync(join(__dirname,name+'.cjs'),'utf8')
const seed=read('pdf-sync-history')
const {side,reading,marks,aBytes,bBytes,sha,versions,browserPeer}=Function('require','__dirname',
  seed.split('for(const strategy of')[0]+seed.slice(seed.indexOf('const browserSource='),seed.indexOf('for(const proof of'))+
  '\nreturn {side,reading,marks,aBytes,bBytes,sha,versions,browserPeer}')(require,__dirname)
const component=Function('require','__dirname',read('review-devices').split('for(const [device,')[0]+
  '\nreturn component')(require,__dirname)
function peer(t,existing=false){
  const f=side(t,existing)
  const {db,run,all}=f
  const read=db.archiveHint,receipts=db.legacyReceiptValues,exec=db.store.executeSql
  const recovery=s=>/^(backupTask:|backupRow:|unlinkedPdf:|bound:unlinkedPdf:)/.test(s)
  db.legacyReceiptValues=k=>recovery(k)?
    new Map(all('SELECT metadataKey,metadataValue FROM citeora_app_metadata WHERE metadataKey GLOB ?',k+'*')
      .map(r=>[r.metadataKey.slice(k.length),r.metadataValue])):receipts(k)
  db.archiveHint=k=>recovery(k)?
    all('SELECT metadataValue FROM citeora_app_metadata WHERE metadataKey=?',k)[0]?.metadataValue??'':read(k)
  db.store.executeSql=(sql,args)=>sql.includes('citeora_app_metadata')&&args.some(recovery)?
    run(sql,...args):exec(sql,args)
  db.insertLiteratureUnlocked=db.insertLocalArticle
  db.notifyLibraryChangedForSync=()=>{}
  f.storage.isExternalStorageAvailable=()=>true
  return f
}
async function archive(t,missing=false) {
  const a=peer(t,true)
  const main=a.addPdf('11111111',aBytes)
  if(missing){
    a.files.delete(main.path)
    a.addPdf('22222222',bBytes,false)
    a.run('INSERT INTO citeora_app_metadata VALUES(?,?)','pdfVersion:1:22222222',
      JSON.stringify({archive:true,marks:marks('old',10),reading:reading(3,10)}))
  }
  Object.assign(a.state,{annotations:marks('primary',30).annotationsJson,revision:30,reading:reading(52),output:''})
  a.transfer.writeText=(path,text)=>a.files.set(path,text)
  const result=await a.transfer.exportLibrary('root',{},0,true)
  assert.ok(result.success,result.message)
  const lines=a.state.output.trim().split('\n')
  const digest=sha(a.state.output)
  const b=peer(t)
  for(const [path,bytes] of a.files)if(path.startsWith('archive/'))b.files.set(path.replace('archive/','root/'),bytes)
  const st=b.transfer
  b.files.set('root/library.jsonl',a.state.output)
  st.readMetadataText=path=>b.files.get(path)
  st.readJsonlRecords=async(_,fn)=>{for(const [idx,line] of lines.entries())await fn(line,idx+1)}
  const start=()=>b.db.beginBackupRestore(digest,JSON.stringify({digest,policy:'add',started:1,fileName:'backup.citeora'}))
  const restore=(mode='add',v1=false)=>v1?
    st.importArchiveData({items:lines.map(JSON.parse).filter(x=>x.recordType==='item').map(x=>x.item),collections:[]},
      'root',{},'',true,undefined,undefined,mode,digest):
    st.importJsonlArchive('library.jsonl','root',{},false,true,undefined,undefined,undefined,undefined,mode,digest)
  return {b,st,start,restore,digest,lines}
}
for(const v1 of [false,true])test('interrupted add restore finishes only its own partial records, legacy='+v1,async t=>{
  const {b,st,start,restore,digest}=await archive(t)
  await start()
  assert.equal((await st.unfinishedRestores())[0].digest,digest)
  const install=st.importAttachments
  let pause
  const reached=new Promise(r=>pause=r)
  st.importAttachments=()=>{pause();return new Promise(()=>{})}
  const operation=restore('add',v1)
  await Promise.race([reached,operation.then(r=>assert.fail(r.message))])
  assert.equal(b.rows.size,1)
  assert.equal(b.attachments.length,0)
  assert.equal(await b.db.archiveHint('backupRow:'+digest+':0'),'1')
  b.state.annotations=marks('new local edit',88).annotationsJson
  b.state.revision=88
  b.state.reading=reading(4,5)
  st.importAttachments=install
  const result=await restore('add',v1)
  assert.ok(result.success,result.message)
  assert.equal(b.rows.size,1)
  assert.equal(b.attachments.length,1)
  assert.equal(b.state.annotations,marks('new local edit',88).annotationsJson)
  assert.equal(b.state.reading.currentPage,4)
  assert.deepEqual(await st.unfinishedRestores(),[])
  assert.equal(await b.db.archiveHint('backupRow:'+digest+':0'),'')
  b.attachments.splice(0)
  const replay=await restore('add',v1)
  assert.ok(replay.success,replay.message)
  assert.equal(b.attachments.length,0,'a completed add must still skip existing rows')
})
test('forgetting an interrupted task removes only its receipts and never its imported data',async t=>{
  const {b,st,start,digest}=await archive(t)
  await start()
  b.add({title:'user data'})
  b.run('INSERT INTO citeora_app_metadata VALUES(?,?)','backupRow:'+digest+':0','1')
  const other=sha('other')
  await b.db.beginBackupRestore(other,JSON.stringify({digest:other}))
  await b.db.forgetBackupRestore(digest)
  assert.equal(b.rows.size,1)
  assert.equal((await st.unfinishedRestores())[0].digest,other)
  assert.equal(await b.db.archiveHint('backupRow:'+digest+':0'),'')
})
for(const legacy of [false,true])test('missing primary and readable history survive separately, previous partial package='+legacy,async t=>{
  const {b,st,start,restore,lines}=await archive(t,true)
  if(legacy){
    const idx=lines.findIndex(line=>line.includes('"recordType":"item"'))
    const record=JSON.parse(lines[idx])
    const row=record.item
    row.annotationsJson=row.unlinkedReaders[0].marks.annotationsJson
    row.annotationsModifiedTime=row.unlinkedReaders[0].marks.modifiedTime
    row.readingState=row.unlinkedReaders[0].reading
    delete row.unlinkedReaders
    delete row.unavailableFiles
    lines[idx]=JSON.stringify(record)
  }
  const preview={items:0,primary:0,attachments:0,history:0,issues:[],notes:0,annotations:0,reading:0,unlinked:0}
  await st.inspectBackup('root',preview)
  assert.deepEqual([preview.unlinked,preview.history,preview.annotations,preview.reading],[1,1,2,2])
  if(!legacy)assert.ok(preview.issues.some(x=>x.includes('11111111.pdf')))
  await start()
  const result=await restore()
  assert.ok(result.success,result.message)
  assert.equal(b.state.annotations,'[]')
  assert.equal(b.state.reading,null)
  const pending=await st.unlinkedPdfs()
  assert.equal(pending.length,1)
  assert.equal(pending[0].annotations,1)
  assert.equal(pending[0].page,52)
  assert.equal((await b.db.pdfVersionData(1,'22222222')).reading.currentPage,3)
  await restore('fill')
  assert.equal((await st.unlinkedPdfs()).length,1)
  b.state.output=''
  st.writeText=(path,text)=>b.files.set(path,text)
  assert.ok((await st.exportLibrary('root',{},0,true)).success)
  const next=b.state.output.trim().split('\n').map(JSON.parse).find(r=>r.recordType==='item').item
  assert.equal(next.unlinkedReaders[0].reading.currentPage,52)
  assert.equal(next.unlinkedReaders[0].marks.annotationsJson,marks('primary',30).annotationsJson)
})
for(const mode of ['ok','stale','changed-file','occupied'])test('manual association is atomic and guarded: '+mode,async t=>{
  const {D,db}=await versions(t)
  const old=await D.queryPrimaryAttachment(71)
  db.exec('DELETE FROM pdf_annotations; DELETE FROM pdf_reading_states')
  const current=await D.queryActiveLiteratureItemById(71)
  const raw=JSON.stringify({archive:false,marks:marks('recovered',100),reading:reading(17)})
  const key='unlinkedPdf:71:'+sha(raw)
  db.prepare('INSERT INTO citeora_app_metadata VALUES(?,?)').run(key,raw)
  if(mode==='occupied')db.prepare('INSERT INTO pdf_annotations VALUES(71,?,200)').run(marks('local',200).annotationsJson)
  const bind=()=>D.bindUnlinkedPdf(71,key,raw,current.title,current.doi,mode==='stale'?{...old,id:'ffffffff'}:old,
    sha(aBytes),async()=>mode!=='changed-file')
  if(mode==='ok'){
    await bind()
    assert.equal((await D.queryPdfAnnotationSnapshot(71)).annotationsJson,marks('recovered',100).annotationsJson)
    assert.equal((await D.queryPdfReadingState(71)).currentPage,17)
    assert.equal(await D.archiveHint(key),'')
    await assert.rejects(bind())
  }else{
    await assert.rejects(bind())
    assert.equal((await D.queryPdfAnnotationSnapshot(71))?.annotationsJson,mode==='occupied'?marks('local',200).annotationsJson:undefined)
    assert.equal(await D.queryPdfReadingState(71),null)
    assert.equal(await D.archiveHint(key),raw)
  }
})
test('only explicit annotations-only confirmation can retain the page created while verifying a PDF',async t=>{
  const {D,db}=await versions(t)
  const current=await D.queryActiveLiteratureItemById(71)
  const file=await D.queryPrimaryAttachment(71)
  db.exec("DELETE FROM pdf_annotations; UPDATE pdf_reading_states SET currentPage=1")
  const raw=JSON.stringify({archive:false,marks:marks('reviewed',80),reading:reading(30)})
  const key='unlinkedPdf:71:'+sha(raw)
  db.prepare('INSERT INTO citeora_app_metadata VALUES(?,?)').run(key,raw)
  const bind=keep=>D.bindUnlinkedPdf(71,key,raw,current.title,current.doi,file,sha(aBytes),async()=>true,keep)
  await assert.rejects(bind(false),/未覆盖/)
  assert.equal(await D.archiveHint(key),raw)
  await bind(true)
  assert.equal((await D.queryPdfAnnotationSnapshot(71)).annotationsJson,marks('reviewed',80).annotationsJson)
  assert.equal((await D.queryPdfReadingState(71)).currentPage,1)
  assert.equal(await D.archiveHint(key),'')
})
test('review and association require the same article and exact bytes throughout confirmation',async t=>{
  const {b,st,start,restore}=await archive(t,true)
  await start()
  const result=await restore()
  assert.ok(result.success,result.message)
  const [entry]=await st.unlinkedPdfs()
  b.db.queryPrimaryAttachment=id=>b.attachments.find(f=>f.itemId===id&&f.isPrimary)??null
  b.storage.resolveReaderAttachmentPath=f=>f.path
  b.storage.hasPdfEnvelope=()=>true
  await assert.rejects(st.reviewUnlinked(entry,{}),/请先/)
  const primary=b.addPdf('11111111',aBytes)
  b.state.reading=reading(1,15)
  const candidate=await st.reviewUnlinked(entry,{})
  assert.equal(candidate.keepProgress,true)
  assert.equal(candidate.digest,sha(aBytes))
  const original=b.rows.get(1).title
  b.rows.get(1).title='other article'
  await assert.rejects(st.associateUnlinked(candidate,{}),/变化/)
  b.rows.get(1).title=original
  b.files.set(primary.path,bBytes)
  // This fixture uses in-memory articles and the real SQLite metadata table.
  // Verify the callback result independently of its simulated PDF tables.
  let accepted=false
  b.db.bindUnlinkedPdf=async(owner,key,raw,title,doi,row,digest,verify,keep)=>{
    assert.equal(keep,true)
    assert.equal(owner,1)
    assert.equal(key,entry.key)
    assert.equal(row.id,primary.id)
    if(!await verify())throw new Error('changed-file')
    accepted=true
  }
  await assert.rejects(st.associateUnlinked(candidate,{}),/changed-file/)
  assert.equal(accepted,false)
  b.files.set(primary.path,aBytes)
  await st.associateUnlinked(candidate,{})
  assert.equal(accepted,true)
})
test('trash mutation, deletion receipt and queue commit together and replays are a no-op',async t=>{
  const {D,db}=browserPeer(t)
  db.exec("CREATE TRIGGER fail BEFORE INSERT ON cloud_sync_events BEGIN SELECT RAISE(ABORT,'disk full'); END")
  await assert.rejects(D.moveLiteratureItemToTrash(71),/disk full/)
  assert.equal(db.prepare('SELECT deletedAt FROM local_articles WHERE id=71').get().deletedAt,0)
  assert.equal(db.prepare('SELECT count(*) n FROM cloud_sync_events').get().n,0)
  db.exec('DROP TRIGGER fail')
  await Promise.all([D.moveLiteratureItemToTrash(71),D.moveLiteratureItemToTrash(71)])
  const events=db.prepare("SELECT createdAt FROM cloud_sync_events WHERE operation='delete'").all()
  assert.equal(events.length,1)
  assert.equal(events[0].createdAt,db.prepare('SELECT deletedAt FROM local_articles WHERE id=71').get().deletedAt)
})
test('restoring from trash rolls back metadata, PDF fallback and tombstones on a failed event',async t=>{
  const {D,db}=browserPeer(t)
  // Adapt the Harmony predicate absent from this browser fixture. This exact
  // positive value implements greaterThan(deletedAt,0) for the single test row.
  const update=D.store.update
  D.store.update=(values,p)=>{
    if(!p.greaterThan)Object.getPrototypeOf(p).greaterThan=function(k,n){
      assert.equal(k,'deletedAt')
      assert.equal(n,0)
      const value=db.prepare('SELECT deletedAt FROM local_articles WHERE id=71').get().deletedAt
      return this.equalTo(k,value>0?value:-1)
    }
    return update(values,p)
  }
  db.exec("INSERT INTO cloud_sync_objects(objectKey,itemId,remotePath) VALUES('pdf',71,'cloud/path')")
  await D.moveLiteratureItemToTrash(71)
  db.exec("INSERT INTO citeora_app_metadata VALUES('pdfFallback:71:row','evidence')")
  const state=()=>[db.prepare('SELECT deletedAt FROM local_articles WHERE id=71').get().deletedAt,
    db.prepare("SELECT count(*) n FROM cloud_sync_tombstones WHERE objectKey='pdf'").get().n,
    db.prepare('SELECT operation FROM cloud_sync_events ORDER BY id').all().map(r=>r.operation),
    db.prepare("SELECT count(*) n FROM citeora_app_metadata WHERE metadataKey='pdfFallback:71:row'").get().n]
  const prior=state()
  assert.ok(prior[0]>0)
  assert.deepEqual(prior.slice(1),[1,['delete'],1])
  db.exec("CREATE TRIGGER fail BEFORE INSERT ON cloud_sync_events WHEN NEW.operation='restore' BEGIN SELECT RAISE(ABORT,'disk full'); END")
  await assert.rejects(D.restoreLiteratureItemFromTrash(71),/disk full/)
  assert.deepEqual(state(),prior)
  db.exec('DROP TRIGGER fail')
  await D.restoreLiteratureItemFromTrash(71)
  assert.deepEqual(state(),[0,0,['delete','restore'],0])
  await assert.rejects(D.restoreLiteratureItemFromTrash(71),/no longer/)
  assert.deepEqual(state(),[0,0,['delete','restore'],0])
})
test('older missing-primary trailer with no PDF history still identifies orphaned reader data',async t=>{
  const {b,st,start,restore,lines}=await archive(t,true)
  for(const [idx,line] of lines.entries()){
    const envelope=JSON.parse(line)
    if(envelope.recordType==='item'){
      const row=envelope.item
      row.annotationsJson=row.unlinkedReaders[0].marks.annotationsJson
      row.annotationsModifiedTime=row.unlinkedReaders[0].marks.modifiedTime
      row.readingState=row.unlinkedReaders[0].reading
      delete row.unlinkedReaders
      delete row.unavailableFiles
      delete row.pdfVersions
      delete row.activeDigest
      row.attachments=[]
    }else envelope.attachmentCount=0
    lines[idx]=JSON.stringify(envelope)
  }
  b.files.delete('root/files/22222222/22222222.pdf')
  b.files.set('root/manifest.json',JSON.stringify({...JSON.parse(b.files.get('root/manifest.json')),attachmentCount:0}))
  b.files.set('root/library.jsonl',lines.join('\n')+'\n')
  b.add({doi:'10.1234/reader'})
  b.addPdf('33333333',aBytes)
  const preview={items:0,primary:0,attachments:0,history:0,issues:[],notes:0,annotations:0,reading:0,unlinked:0,matched:0}
  await st.inspectBackup('root',preview)
  assert.deepEqual([preview.missing,preview.unlinked,preview.annotations,preview.reading],[1,1,1,1])
  await start()
  const result=await restore('fill')
  assert.ok(result.success,result.message)
  assert.equal(b.state.reading,null)
  assert.equal(b.state.annotations,'[]')
  const [stored]=await st.unlinkedPdfs()
  assert.deepEqual([stored.annotations,stored.page],[1,52])
})
test('selecting a different archive never resumes the approved task',async()=>{
  const ui=Object.assign(component('BackupCenter','t locked verify reportFailure',{
    LibraryBackupPreview:class{},PreferencesUtil:{rememberBackup:assert.fail},
    LibraryTransferService:{previewLibraryFile:async()=>({valid:true,sha256:'different'})}
  }),{request:0,tasks:[{digest:'original'}],zh:true,getUIContext:()=>({getHostContext(){return {}}})})
  await ui.verify('file','original')
  assert.ok(!ui.preview.valid)
  assert.match(ui.message,/摘要不同/)
})
