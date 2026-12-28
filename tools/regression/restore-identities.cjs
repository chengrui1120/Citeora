'use strict'
// Exercise the full JSONL importer, its interruption journal and the native
// backup exporter. All documents and SQLite databases are confined to memory.
const {test}=require('node:test')
const assert=require('node:assert/strict')
const {readFileSync}=require('node:fs')
const {join}=require('node:path')
const read=name=>readFileSync(join(__dirname,name),'utf8')
const {side,marks,reading,sha,aBytes,bBytes}=Function('require','__dirname',
  read('pdf-sync-history.cjs').split('for(const strategy of')[0]+
  '\nreturn {side,marks,reading,sha,aBytes,bBytes}')(require,__dirname)
const schema=read('../../entry/src/main/ets/model/DBHelper.ets')
const siblings=[
  {id:319,hex:'11111111',bytes:aBytes,page:13,group:'A'},
  {id:318,hex:'22222222',bytes:bBytes,page:71,group:'B'}
]

function receiver(t){
  const f=side(t,false)
  const {db,run,all,files,rows,transfer}=f
  db.insertLiteratureUnlocked=db.insertLocalArticle
  db.notifyLibraryChangedForSync=()=>{}
  f.storage.isExternalStorageAvailable=()=>true
  f.state.output=''
  const execute=db.store.executeSql
  db.store.executeSql=(sql,args=[])=>sql.includes('citeora_app_metadata')?run(sql,...args):execute(sql,args)
  db.archiveHint=key=>all('SELECT metadataValue FROM citeora_app_metadata WHERE metadataKey=?',key)[0]?.metadataValue??''
  db.legacyReceiptValues=prefix=>new Map(all(
    'SELECT metadataKey,metadataValue FROM citeora_app_metadata WHERE metadataKey GLOB ?',prefix+'*'
  ).map(row=>[row.metadataKey.slice(prefix.length),row.metadataValue]))
  // The base fixture exposes only one reader. Keep separate state per owner,
  // including writes through DBHelper.replaceImportedReadingState.
  const positions=new Map()
  const insert=db.store.insert,remove=db.store.delete
  db.queryPdfReadingState=id=>positions.get(id)??null
  db.store.insert=(table,row)=>table==='pdf_reading_states'?positions.set(row.articleId,{...row}).size:insert(table,row)
  db.store.delete=where=>where.table==='pdf_reading_states'?Number(positions.delete(where.articleId)):remove(where)
  // Mirror the fixture's articles into SQLite so the candidate query uses
  // the production SQL, including DOI normalization and ordering.
  run(schema.split('const SQL_CREATE_LOCAL_ARTICLES_TABLE: string = `')[1].split('`')[0])
  run('ALTER TABLE local_articles ADD COLUMN hasPrimaryAttachment INTEGER DEFAULT 0')
  db.queryLiteratureItemsFromSql=(query,args=[])=>{
    run('DELETE FROM local_articles')
    const cols=db.ITEM_COLUMNS
    for(const row of rows.values()){
      const values=cols.map(k=>typeof row[k]==='boolean'?Number(row[k]):row[k]??'')
      run('INSERT INTO local_articles('+cols.join(',')+') VALUES('+cols.map(()=>'?').join(',')+')',...values)
    }
    return all(query,...args).map(row=>rows.get(row.id).clone())
  }
  f.storage.saveFileToHexStorage=(id,source,fileName,itemId)=>{
    const path='local/'+id+'/'+fileName
    files.set(path,files.get(source))
    return {id,itemId,fileName,path,relativePath:'Storage/'+id+'/'+fileName,fileSize:files.get(path).length,
      clone(){return {...this}}}
  }
  transfer.readMetadataText=path=>files.get(path)
  transfer.writeText=(path,value)=>files.set(path,value)
  return f
}

function legacy(f,doi='10.1234/example',items=siblings){
  const lines=[{recordType:'header',kind:'citeora-library',schemaVersion:2,exportedAt:50}]
  for(const s of items)lines.push({recordType:'collection',collection:{id:s.id,name:s.group,parentId:0,sortOrder:0}})
  for(const s of items){
    const relativePath='files/'+s.hex+'/paper.pdf'
    f.files.set('root/'+relativePath,s.bytes)
    lines.push({recordType:'item',item:{
      sourceId:s.id,item:f.make({id:s.id,doi}),collectionIds:[s.id],
      attachments:[{relativePath,sha256:sha(s.bytes),attachment:{id:s.hex,itemId:s.id,fileName:'paper.pdf',
        fileSize:s.bytes.length,isPrimary:true,mimeType:'application/pdf'}}],
      annotationsJson:marks(s.group,30).annotationsJson,annotationsModifiedTime:30,
      readingState:{...reading(s.page),articleId:s.id}
    }})
  }
  lines.push({recordType:'end',itemCount:items.length,attachmentCount:items.length})
  return lines.map(x=>JSON.stringify(x)).join('\n')
}

function open(f,text){
  const {transfer:st,db}=f
  const digest=sha(text)
  f.files.set('root/library.jsonl',text)
  st.readJsonlRecords=async(_,handle)=>{
    for(const [index,line] of text.trim().split('\n').entries())await handle(line,index+1)
  }
  return {
    async preview(){
      const info={items:0,primary:0,attachments:0,history:0,issues:[],notes:0,annotations:0,reading:0,unlinked:0,
        matched:0,changed:0,uncertain:0,newItems:0,sha256:digest}
      const progress=[]
      await st.inspectBackup('root',info,(phase,count,files,total)=>progress.push([phase,count,files,total]),{})
      assert.deepEqual(progress.at(-1),[2,info.items,info.attachments,info.items])
      return info
    },
    async restore(policy){
      await db.beginBackupRestore(digest,JSON.stringify({digest,policy,started:1,fileName:'old.citeora'}))
      const result=await st.importJsonlArchive('library.jsonl','root',{},false,true,undefined,undefined,
        undefined,undefined,policy,digest)
      assert.ok(result.success,result.message)
      assert.equal(result.failed,0)
      return result
    }
  }
}

async function verify(f,items=siblings){
  assert.equal(f.rows.size,items.length)
  assert.equal(f.attachments.length,items.length)
  for(const s of items){
    const file=f.attachments.find(a=>f.files.get(a.path)===s.bytes)
    assert.ok(file?.isPrimary,s.group)
    const owner=file.itemId
    assert.deepEqual(f.all('SELECT name FROM collections JOIN collection_articles ON id=collectionId WHERE articleId=?',
      owner).map(x=>x.name),[s.group])
    assert.equal((await f.db.queryPdfReadingState(owner))?.currentPage,s.page)
    assert.equal((await f.db.queryPdfAnnotationSnapshot(owner))?.annotationsJson,marks(s.group,30).annotationsJson)
  }
}

for(const doi of ['10.1234/example',''])for(const policy of ['add','fill']){
  test('native restore keeps independent primary PDFs and reader data on replay, doi='+!!doi+', '+policy,async t=>{
    const f=receiver(t)
    const backup=open(f,legacy(f,doi))
    const preview=await backup.preview()
    assert.deepEqual([preview.newItems,preview.primary,preview.annotations,preview.reading],[2,2,2,2])
    const first=await backup.restore(policy)
    assert.deepEqual([first.imported,first.attachments],[2,2])
    await verify(f)
    assert.equal((await backup.preview()).newItems,0)
    assert.equal((await backup.restore(policy)).imported,0)
    const reversed=open(f,legacy(f,doi,[...siblings].reverse()))
    assert.equal((await reversed.restore(policy)).imported,0)
    await verify(f)
  })
}

for(const policy of ['add','fill'])test('a matching second PDF is reserved before the first same-DOI entry, '+policy,async t=>{
  const f=receiver(t)
  await open(f,legacy(f,undefined,[siblings[1]])).restore(policy)
  const backup=open(f,legacy(f))
  assert.equal((await backup.preview()).newItems,1)
  assert.equal((await backup.restore(policy)).imported,1)
  await verify(f)
  assert.equal(f.attachments.find(a=>a.itemId===1).id,siblings[1].hex)
})

test('interrupted add resumes the second DOI owner without redirecting to the first',async t=>{
  const f=receiver(t)
  const backup=open(f,legacy(f))
  const install=f.transfer.importAttachments
  let pause
  const stopped=new Promise(r=>pause=r)
  f.transfer.importAttachments=(record,...args)=>{
    if(record.sourceId!==siblings[1].id)return install(record,...args)
    pause()
    return new Promise(()=>{})
  }
  await Promise.race([stopped,backup.restore('add').then(()=>assert.fail('second owner skipped'))])
  assert.equal(f.rows.size,2)
  assert.equal(f.attachments.length,1)
  f.transfer.importAttachments=install
  assert.equal((await backup.restore('add')).imported,0)
  assert.deepEqual(await f.transfer.unfinishedRestores(),[])
  await verify(f)
})

test('exporting restored same-DOI siblings and restoring the new archive preserves both owners',async t=>{
  const f=receiver(t),next=receiver(t)
  await open(f,legacy(f)).restore('add')
  const result=await f.transfer.exportLibrary('root',{},0,true)
  assert.ok(result.success,result.message)
  assert.equal(result.attachments,2)
  for(const [key,bytes] of f.files)if(key.startsWith('archive/'))next.files.set(key.replace('archive/','root/'),bytes)
  const reimport=open(next,f.state.output)
  assert.equal((await reimport.restore('fill')).imported,2)
  await verify(next)
})

test('single-source packages keep the existing DOI merge policy and active reader',async t=>{
  const f=receiver(t)
  await open(f,legacy(f,undefined,[siblings[0]])).restore('add')
  const other=open(f,legacy(f,undefined,[siblings[1]]))
  assert.equal((await other.preview()).newItems,0)
  assert.equal((await other.restore('add')).imported,0)
  await verify(f,[siblings[0]])
  const fill=await other.restore('fill')
  assert.deepEqual([fill.imported,fill.merged,fill.attachments],[0,1,1])
  assert.equal(f.rows.size,1)
  assert.equal(f.attachments.find(file=>file.isPrimary).id,siblings[0].hex)
  assert.equal((await f.db.queryPdfReadingState(1)).currentPage,siblings[0].page)
  assert.equal((await f.db.queryPdfAnnotationSnapshot(1)).annotationsJson,marks('A',30).annotationsJson)
})

function legacyCopies(f){
  const copies=new Map()
  f.storage.verifyPdfRevision=()=>false
  f.storage.preserveLegacyPdfCopy=(row,path,size,digest)=>{
    if(path!==row.path||size!==f.files.get(path).length||digest!==sha(f.files.get(path)))return false
    copies.set(row.id,digest)
    return true
  }
  f.storage.isPreservedLegacyPdfCopy=(row,path,size,digest)=>copies.get(row.id)===digest&&
    f.files.get(path).length===size&&sha(f.files.get(path))===digest
  f.storage.forgetLegacyPdfCopy=row=>copies.delete(row.id)
  return copies
}

for(const policy of ['add','fill'])test('legacy PDF copies round-trip through local backups only, '+policy,async t=>{
  const f=receiver(t)
  const copies=legacyCopies(f)
  const one=[{...siblings[0],bytes:'%PDF-1.4\n'+aBytes+'\n%%EOF\n'}]
  const old=open(f,legacy(f,undefined,one))
  const restored=await old.restore(policy)
  assert.deepEqual([restored.imported,restored.attachments,restored.preservedLegacyPdfs],[1,1,1])
  assert.equal(copies.get(one[0].hex),sha(one[0].bytes))
  assert.equal((await old.restore('fill')).attachments,0)
  await verify(f,one)
  assert.ok(!f.attachments[0].promotionDigest)
  await assert.rejects(f.transfer.buildSingleItemArchiveJson(1,{}),/Unconfirmed PDF revision/)
  const exported=await f.transfer.exportLibrary('root',{},0,true)
  assert.ok(exported.success,exported.message)
  assert.equal(exported.attachments,1)
  const row=f.state.output.trim().split('\n').map(JSON.parse).find(r=>r.recordType==='item')
  assert.equal(row.item.attachments[0].preservedLegacyPdf,true)
  for(const local of [true,false]){
    const next=receiver(t)
    const pending=legacyCopies(next)
    for(const [key,bytes] of f.files)if(key.startsWith('archive/'))next.files.set(key.replace('archive/','root/'),bytes)
    const current=open(next,f.state.output)
    if(local){
      assert.equal((await current.restore(policy)).preservedLegacyPdfs,1)
      await verify(next,one)
    }else{
      const blocked=await next.transfer.importJsonlArchive('library.jsonl','root',{},true,false)
      assert.equal(blocked.success,false)
      assert.equal(pending.size,0)
      assert.equal(next.attachments.length,0)
    }
  }
})

for(const v1 of [false,true])test('unnumbered PDF revisions without hashes or reading data survive reverse replay, v1='+v1,async t=>{
  const f=receiver(t)
  const restore=async items=>{
    const rows=legacy(f,undefined,items).split('\n').map(JSON.parse)
    for(const r of rows)if(r.recordType==='item'){
      delete r.item.attachments[0].sha256
      delete r.item.annotationsJson
      delete r.item.annotationsModifiedTime
      delete r.item.readingState
    }
    if(!v1){
      const source=open(f,rows.map(r=>JSON.stringify(r)).join('\n'))
      const preview=await source.preview()
      const result=await source.restore('add')
      return [preview.newItems,result.imported]
    }
    const archive={kind:'citeora-library',schemaVersion:1,collections:rows.filter(r=>r.collection).map(r=>r.collection),
      items:rows.filter(r=>r.item).map(r=>r.item)}
    const data=JSON.stringify(archive)
    f.files.set('root/library.json',data)
    const digest=sha(data)
    const preview={items:0,newItems:0,matched:0,changed:0,uncertain:0,attachments:0,notes:0,primary:0,sha256:digest}
    await f.transfer.inspectBackup('root',preview,undefined,{})
    await f.db.beginBackupRestore(digest,JSON.stringify({digest,policy:'add',started:1,fileName:'old.citeora'}))
    const result=await f.transfer.importArchiveData(archive,'root',{},'',true,undefined,undefined,'add',digest)
    assert.ok(result.success,result.message)
    return [preview.newItems,result.imported]
  }
  assert.deepEqual(await restore(siblings),[2,2])
  assert.deepEqual(await restore([...siblings].reverse()),[0,0])
  assert.equal(f.rows.size,2)
  assert.equal(f.attachments.length,2)
})
