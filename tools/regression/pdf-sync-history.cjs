'use strict'
// Two independent SQLite stores. Use the real JSONL encoder/decoder, PDF
// snapshots, migration checks and commit transaction; fake the file system.
const {test}=require('node:test')
const assert=require('node:assert/strict')
const {readFileSync}=require('node:fs')
const {join}=require('node:path')
const {createHash}=require('node:crypto')
const sha=bytes=>createHash('sha256').update(bytes).digest('hex')
const fixture=(name,marker,expression)=>Function('require','__dirname',
  readFileSync(join(__dirname,name+'.cjs'),'utf8').split(marker)[0]+'\nreturn '+expression)(require,__dirname)
const peer=fixture('cloud-organize',"test('cloud JSONL",'peer')
const versions=fixture('pdf-versions',"test('atomic replacement",'fixture')
function side(t,withArticle=true){
  const f=peer(t)
  const {db,run,all}=f
  const read=db.archiveHint,execute=db.store.executeSql,receipts=db.legacyReceiptValues
  db.archiveHint=key=>key.startsWith('pdfVersion:')?
    all('SELECT metadataValue FROM citeora_app_metadata WHERE metadataKey=?',key)[0]?.metadataValue??'':read(key)
  db.legacyReceiptValues=prefix=>prefix.startsWith('pdfVersion:')?
    new Map(all('SELECT metadataKey, metadataValue FROM citeora_app_metadata WHERE metadataKey GLOB ?',prefix+'*')
      .map(row=>[row.metadataKey.slice(prefix.length),row.metadataValue])):receipts(prefix)
  db.store.executeSql=(sql,args)=>sql.includes('citeora_app_metadata')&&args.some(s=>String(s).startsWith('pdfVersion:'))?
    run(sql,...args):execute(sql,args)
  f.storage.sha256File=p=>sha(f.files.get(p))
  f.storage.filesMatchBySha256=(p,q)=>f.files.get(p)===f.files.get(q)
  f.storage.generateHexId=()=> 'bbbbbbbb'
  if(withArticle)f.add({doi:'10.1234/reader'})
  f.addPdf=(id,bytes,primary=true)=>{
    const fileName=id+'.pdf'
    const a={itemId:1,id,path:'local/'+fileName,fileName,isPrimary:primary,fileSize:bytes.length,
      relativePath:'Storage/'+id+'/'+fileName,mimeType:'application/pdf',createdTime:1}
    f.files.set(a.path,bytes)
    f.attachments.push(a)
    return a
  }
  return f
}
const reading=(page,clock=30)=>({articleId:1,currentPage:page,totalPages:300,lastReadTime:clock,
  zoomScale:1,viewMode:'continuous',fitMode:'width'})
const marks=(name,time)=>({annotationsJson:JSON.stringify([{id:name}]),modifiedTime:time})
const aBytes='A'.repeat(430),bBytes='B'.repeat(430)
for(const strategy of ['ask','local','cloud'])for(const clear of [false,true]){
  test('PDF identity fences cross-version '+(clear?'clear':'edit')+' and page offsets under '+strategy,async t=>{
    const a=side(t),b=side(t)
    // Equal names, sizes and even local handles do not establish content identity.
    a.addPdf('11111111',aBytes)
    b.addPdf('11111111',bBytes)
    Object.assign(a.state,{annotations:clear?'[]':marks('remote',20).annotationsJson,revision:20,reading:reading(201)})
    Object.assign(b.state,{annotations:marks('local',10).annotationsJson,revision:10,reading:reading(3,5),strategy})
    const archive=await a.save()
    const remote=JSON.parse(archive.text.split('\n').find(line=>line.includes('"recordType":"item"'))).item
    assert.equal(remote.activeDigest,sha(aBytes))
    assert.equal(remote.annotationsModifiedTime,0)
    await b.receive(archive)
    await b.receive(archive)
    assert.equal(b.state.annotations,marks('local',10).annotationsJson)
    assert.equal(b.state.revision,10)
    assert.equal(b.state.reading.currentPage,3)
    const [state]=await b.db.pendingPdfVersions(1)
    assert.equal(state.digest,sha(aBytes))
    assert.equal(state.marks.annotationsJson,a.state.annotations)
    assert.equal(state.reading.currentPage,201)
    assert.equal((await b.db.pendingPdfVersions(1)).length,1)
    await a.receive(await b.save())
    assert.equal((await a.save()).hash,(await b.save()).hash,'a different active version alone is not an edit')
    assert.equal(a.state.reading.currentPage,201)
    b.addPdf('22222222',aBytes,false)
    await b.receive(archive)
    assert.equal((await b.db.pendingPdfVersions(1)).length,0)
    assert.deepEqual(await b.db.pdfVersionLabels(1),['22222222','cloud:22222222'])
    assert.equal((await b.db.pdfVersionData(1,'22222222')).reading.currentPage,201)
    await b.db.acknowledgePdfVersion(1,'22222222')
    await b.receive(archive)
    assert.deepEqual(await b.db.pdfVersionLabels(1),['22222222'])
  })
}
test('same bytes under remapped local IDs still receive newer annotations and reading',async t=>{
  const a=side(t),b=side(t)
  a.addPdf('11111111',aBytes)
  b.addPdf('22222222',aBytes)
  Object.assign(a.state,{annotations:marks('revised',20).annotationsJson,revision:20,reading:reading(25)})
  Object.assign(b.state,{annotations:marks('local',10).annotationsJson,revision:10,reading:reading(5,2)})
  await b.receive(await a.save())
  assert.equal(b.state.annotations,a.state.annotations)
  assert.equal(b.state.reading.currentPage,25)
  assert.deepEqual(await b.db.pendingPdfVersions(1),[])
})
test('complete backup retains secondary labels, annotations and reading after ID remapping',async t=>{
  const a=side(t),b=side(t,false)
  a.addPdf('11111111',aBytes)
  a.addPdf('22222222',bBytes,false)
  const prior={archive:true,marks:marks('historic',25),reading:reading(19)}
  a.run('INSERT INTO citeora_app_metadata VALUES(?,?)','pdfVersion:1:22222222',JSON.stringify(prior))
  Object.assign(a.state,{annotations:marks('active',30).annotationsJson,revision:30,reading:reading(52)})
  a.state.output=''
  a.transfer.writeText=(path,text)=>a.files.set(path,text)
  const backup=await a.transfer.exportLibrary('root',{},0,true)
  assert.ok(backup.success,backup.message)
  assert.equal(backup.attachments,2)
  for(const [path,bytes] of a.files)if(path.startsWith('archive/'))b.files.set(path.replace('archive/','root/'),bytes)
  b.db.migrationIdReserved=id=>id==='22222222'
  await b.receive({text:a.state.output},[],true)
  assert.equal(b.state.annotations,a.state.annotations)
  assert.equal(b.state.reading.currentPage,52)
  assert.deepEqual(await b.db.pdfVersionLabels(1),['bbbbbbbb','archived:bbbbbbbb'])
  const restored=await b.db.pdfVersionData(1,'bbbbbbbb')
  assert.equal(restored.digest,sha(bBytes))
  assert.deepEqual(restored.marks,prior.marks)
  assert.deepEqual(restored.reading,prior.reading)
  const preview=()=>({items:0,primary:0,history:0,notes:0,annotations:0,reading:0,attachments:0,uncertain:0})
  const info=preview()
  b.files.set('root/library.jsonl',a.state.output)
  b.transfer.readMetadataText=path=>b.files.get(path)
  await b.transfer.inspectBackup('root',info)
  assert.equal(info.legacy,false)
  assert.deepEqual([info.items,info.primary,info.history,info.annotations,info.reading],[1,1,1,2,2])
  b.files.set('root/files/22222222/22222222.pdf',aBytes)
  await assert.rejects(b.transfer.inspectBackup('root',preview()),/校验失败/)
})
for(const same of [true,false])test('a V1 package without declared checksums verifies the actual bytes, equal='+same,async t=>{
  const f=side(t)
  f.addPdf('11111111',aBytes)
  f.storage.isExternalStorageAvailable=()=>true
  Object.assign(f.state,{annotations:marks('local',10).annotationsJson,revision:10,reading:reading(3,5)})
  const attachment={id:'22222222',fileName:'new.pdf',fileSize:430,isPrimary:true}
  f.files.set('root/files/new.pdf',same?aBytes:bBytes)
  const record={item:{...f.rows.get(1)},notes:[],tags:[],collectionIds:[],sourceId:1,
    attachments:[{attachment,relativePath:'files/new.pdf'}],
    annotationsJson:marks('remote',50).annotationsJson,annotationsModifiedTime:50,readingState:reading(242)}
  const result=await f.transfer.importArchiveData({items:[record],collections:[]},'root',{},'',true)
  assert.ok(result.success,result.message)
  assert.equal(f.state.reading.currentPage,same?242:3)
  assert.equal(f.state.annotations,marks(same?'remote':'local',1).annotationsJson)
  if(!same)assert.equal((await f.db.pdfVersionData(1,'22222222')).reading.currentPage,242)
})
test('cloud metadata with no legacy version identity cannot erase a known local PDF',async t=>{
  const a=side(t),b=side(t)
  b.addPdf('aaaaaaaa',aBytes)
  Object.assign(a.state,{annotations:'[]',revision:99,reading:reading(280)})
  Object.assign(b.state,{annotations:marks('local',10).annotationsJson,revision:10,reading:reading(6,2)})
  await b.receive(await a.save())
  assert.equal(b.state.annotations,marks('local',10).annotationsJson)
  assert.equal(b.state.reading.currentPage,6)
})
for(const source of ['preview','pin','legacy'])test('historic PDF identity survives a same-length replacement using '+source,async t=>{
  const {D,db,old,next,plan,replace}=await versions(t)
  if(source==='preview')plan.previousDigest=sha(aBytes)
  else db.prepare('UPDATE attachments SET promotionDigest=? WHERE id=?').run(sha(aBytes),old.id)
  await replace()
  const saved=await D.pdfVersionData(71,old.id)
  assert.equal(saved.digest,sha(aBytes))
  if(source==='legacy'){
    delete saved.digest
    db.prepare('UPDATE citeora_app_metadata SET metadataValue=? WHERE metadataKey=?')
      .run(JSON.stringify(saved),'pdfVersion:71:'+old.id)
  }
  const baseline=await D.queryPdfAnnotationSnapshot(71)
  const restore={...plan,baseline,historyBaseline:saved.marks,previousDigest:sha(bBytes),reviewedDigest:sha(bBytes)}
  await assert.rejects(D.restorePdfVersion(next,old,restore,()=>true),/历史版本文件已变化/)
  assert.equal((await D.queryPrimaryAttachment(71)).id,next.id)
  assert.deepEqual(await D.queryPdfAnnotationSnapshot(71),baseline)
  await D.restorePdfVersion(next,old,{...restore,reviewedDigest:sha(aBytes)},()=>true)
  assert.equal((await D.pdfVersionData(71,next.id)).digest,sha(bBytes))
})
test('historical annotation exports reject a replacement even if the legacy row only has a primary pin',async t=>{
  const f=side(t)
  f.addPdf('11111111',aBytes)
  const secondary=f.addPdf('22222222',bBytes,false)
  secondary.promotionDigest=sha(aBytes)
  f.run('INSERT INTO citeora_app_metadata VALUES(?,?)','pdfVersion:1:22222222',
    JSON.stringify({archive:true,marks:marks('historic',20),reading:reading(11)}))
  for(const bundled of [true,false]){
    const result=await f.transfer.exportLibrary('root',{},0,bundled,undefined,undefined,!bundled)
    assert.equal(result.success,false)
    assert.match(result.message,/历史 PDF 文件已变化/)
  }
})
test('legacy backup preview and importer agree on the first eligible file among supplements',async t=>{
  const f=side(t)
  const attachments=[false,undefined,undefined].map((isPrimary,i)=>{
    const relativePath='p'+i+'.pdf'
    f.files.set('root/'+relativePath,i===1?aBytes:bBytes)
    return {attachment:{fileSize:430,fileName:relativePath,isPrimary},relativePath}
  })
  const info={legacy:true,items:0,notes:0,attachments:0,primary:0}
  const record={item:{...f.rows.get(1)},attachments}
  await f.transfer.inspectBackupItem('root',info,record)
  assert.equal(info.primary,1)
  assert.equal(info.attachments,3)
  assert.equal(f.transfer.archivePrimary(record),attachments[1])
})
test('a changed historic snapshot aborts reviewed migration; current annotations remain intact',async t=>{
  const {D,db,old,next,plan,replace}=await versions(t)
  await replace()
  const baseline=await D.queryPdfAnnotationSnapshot(71)
  const target=await D.pdfVersionData(71,old.id)
  const merged=JSON.stringify([{id:'old note'},{id:'re-anchored'}])
  const migrate={...plan,baseline,mergeHistory:true,historyBaseline:target.marks,migrated:merged}
  db.prepare('UPDATE citeora_app_metadata SET metadataValue=? WHERE metadataKey=?')
    .run(JSON.stringify({...target,marks:marks('newer history',500)}),'pdfVersion:71:'+old.id)
  await assert.rejects(D.restorePdfVersion(next,old,migrate,()=>true),/历史版本批注已变化/)
  assert.equal((await D.queryPrimaryAttachment(71)).id,next.id)
  assert.deepEqual(await D.queryPdfAnnotationSnapshot(71),baseline)
  const current=await D.pdfVersionData(71,old.id)
  await D.restorePdfVersion(next,old,{...migrate,historyBaseline:current.marks},()=>true)
  assert.equal((await D.queryPdfAnnotationSnapshot(71)).annotationsJson,merged)
  assert.equal((await D.queryPdfReadingState(71)).currentPage,4)
})
test('fill-only restore leaves active, previously queued and historic local edits untouched',async t=>{
  const a=side(t),b=side(t)
  a.addPdf('11111111',aBytes)
  a.addPdf('22222222',bBytes,false)
  b.addPdf('aaaaaaaa',aBytes)
  b.addPdf('bbbbbbbb',bBytes,false)
  Object.assign(a.state,{annotations:marks('backup',100).annotationsJson,revision:100,reading:reading(102,100)})
  Object.assign(b.state,{annotations:marks('current',20).annotationsJson,revision:20,reading:reading(7,5)})
  const put=(side,key,mark,page,time,digest)=>side.run('INSERT INTO citeora_app_metadata VALUES(?,?)',
    'pdfVersion:1:'+key,JSON.stringify({archive:true,marks:marks(mark,time),reading:reading(page,time),digest}))
  put(a,'22222222','remote-history',123,100,sha(bBytes))
  put(b,'bbbbbbbb','local-history',41,20,sha(bBytes))
  put(b,'pending:'+sha(aBytes),'from-phone',22,105,sha(aBytes))
  const cBytes='C'.repeat(430)
  a.addPdf('33333333',cBytes,false)
  b.addPdf('cccccccc',cBytes,false)
  put(a,'33333333','archive',120,120,sha(cBytes))
  put(b,'pending:'+sha(cBytes),'unpublished-phone',18,18,sha(cBytes))
  const archive=await a.save()
  const st=b.transfer
  st.readJsonlRecords=async(_,fn)=>{
    const lines=archive.text.trim().split('\n')
    for(const [idx,line] of lines.entries())await fn(line,idx+1)
  }
  const result=await st.importJsonlArchive('library.jsonl','root',{},false,true,
    undefined,undefined,undefined,undefined,'fill')
  assert.ok(result.success,result.message)
  assert.equal(b.state.annotations,marks('current',20).annotationsJson)
  assert.equal(b.state.reading.currentPage,7)
  assert.equal((await b.db.pendingPdfVersions(1))[0].marks.annotationsJson,marks('from-phone',105).annotationsJson)
  const prior=await b.db.pdfVersionData(1,'bbbbbbbb')
  assert.equal(prior.marks.annotationsJson,marks('local-history',20).annotationsJson)
  assert.equal(prior.reading.currentPage,41)
  const arrived=await b.db.pdfVersionData(1,'cccccccc')
  assert.equal(arrived.marks.annotationsJson,marks('unpublished-phone',18).annotationsJson)
  assert.equal(arrived.reading.currentPage,18)
})
test('metadata-only download routes pending marks onto the verified primary after bytes arrive',async t=>{
  const a=side(t),b=side(t,false)
  a.addPdf('11111111',aBytes)
  Object.assign(a.state,{annotations:marks('queued',19).annotationsJson,revision:19,reading:reading(44)})
  const archive=await a.save()
  await b.receive(archive)
  assert.equal(b.state.annotations,'[]')
  assert.equal(b.state.reading,null)
  assert.equal((await b.db.pendingPdfVersions(1))[0].digest,sha(aBytes))
  b.addPdf('ffffffff',aBytes)
  await b.receive(archive)
  assert.equal(b.state.annotations,a.state.annotations)
  assert.equal(b.state.reading.currentPage,44)
  assert.deepEqual(await b.db.pendingPdfVersions(1),[])
})
test('legacy backup previews disclose missing version support and reject corrupt package counts',async t=>{
  const a=side(t)
  const st=a.transfer
  const archive=await a.save(false)
  const lines=archive.text.trim().split('\n')
  st.readJsonlRecords=async(_,fn)=>{for(const [idx,line] of lines.entries())await fn(line,idx+1)}
  a.files.set('root/library.jsonl',archive.text)
  const info=()=>({items:0,primary:0,history:0,notes:0,annotations:0,reading:0,attachments:0})
  const preview=info()
  await st.inspectBackup('root',preview)
  assert.equal(preview.legacy,true)
  lines[lines.length-1]=JSON.stringify({recordType:'end',itemCount:2,attachmentCount:0})
  await assert.rejects(st.inspectBackup('root',info()),/条目数不符/)
  lines.pop()
  await assert.rejects(st.inspectBackup('root',info()),/缺少结束标记/)
})
test('concurrent switch blocks import for both annotations and position',async t=>{
  const {D,old,plan,replace}=await versions(t)
  await replace()
  const baseline=await D.queryPdfAnnotationSnapshot(71)
  assert.equal(await D.replacePdfAnnotationSnapshot(71,baseline,plan.baseline,old.id),false)
  await assert.rejects(D.replaceImportedReadingState(71,null,reading(2),old.id),/PDF 版本已变化/)
  assert.deepEqual(await D.queryPdfAnnotationSnapshot(71),baseline)
  assert.equal(await D.queryPdfReadingState(71),null)
})
test('a missing unpinned primary cannot silently donate its marks to a new download',async t=>{
  const {D,old,next,json}=await versions(t)
  await assert.rejects(D.insertAttachment(next,true,old.id,'',async()=>true),/PDF_VERSION_UNCONFIRMED/)
  assert.equal((await D.queryPrimaryAttachment(71)).id,old.id)
  assert.equal((await D.queryPdfAnnotationSnapshot(71)).annotationsJson,json)
  assert.equal((await D.queryPdfReadingState(71)).currentPage,4)
})
const browserSource=readFileSync(join(__dirname,'browser.cjs'),'utf8')
const browserPeer=Function('require','__dirname',
  browserSource.split("for (const first of ['PDF','metadata'])")[0]+
  browserSource.slice(browserSource.indexOf('function sqlite(t)'),browserSource.indexOf("test('attachment, path and flag"))+
  '\nreturn sqlite')(require,__dirname)
for(const proof of ['match','other','unknown']){
  test('browser redownload protects the existing PDF reader with '+proof+' proof',async t=>{
    const {D,db,env,save}=browserPeer(t)
    await save('11111111')
    const primary=await D.queryPrimaryAttachment(71)
    const prior=marks('original',10)
    db.prepare('INSERT INTO pdf_annotations VALUES(71,?,?)').run(prior.annotationsJson,prior.modifiedTime)
    db.exec('INSERT INTO pdf_reading_states(articleId,currentPage) VALUES(71,8)')
    if(proof!=='unknown')await D.pdfRevisionEnds('row:71:11111111:'+primary.createdTime,primary.fileSize+':'+sha(aBytes))
    env.StorageService.resolveAttachmentPath=a=>a.id==='11111111'?'':'/new'
    env.StorageService.isExternalStorageAvailable=()=>true
    env.StorageService.sha256File=async()=>sha(proof==='match'?aBytes:bBytes)
    await save('22222222')
    const current=await D.queryPrimaryAttachment(71)
    assert.equal(current.id,proof==='match'?'22222222':'11111111')
    if(proof==='match')assert.equal(current.promotionDigest,sha(aBytes))
    assert.equal(db.prepare('SELECT currentPage FROM pdf_reading_states WHERE articleId=71').get().currentPage,8)
    assert.equal(db.prepare('SELECT annotationsJson FROM pdf_annotations WHERE articleId=71').get().annotationsJson,prior.annotationsJson)
  })
}
