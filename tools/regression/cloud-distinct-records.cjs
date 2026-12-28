'use strict'
// SQLite organization history and in-memory documents only. Exercise the
// production streaming importer, metadata exporter and single-ZIP guard.
const {test} = require('node:test')
const assert = require('node:assert/strict')
const {readFileSync} = require('node:fs')
const {join} = require('node:path')
const setup = readFileSync(join(__dirname,'pdf-sync-history.cjs'),'utf8').split('for(const strategy of')[0]
const {side,reading,marks,sha} = Function('require','__dirname',setup +
  '\nreturn {side,reading,marks,sha}')(require,__dirname)
const doi = '10.1234/shared'
const pdf = n => String(n).repeat(410+n)
const lines = text => text.trim().split('\n').map(JSON.parse)
const asText = rows => rows.map(row=>JSON.stringify(row)).join('\n')+'\n'
const items = text => lines(text).filter(row=>row.recordType==='item')
function receiver(t){
  const f = side(t,false)
  // The shared fixture only routes the original cloud metadata tables.
  // Also persist the local import receipts used by pre-UUID rows.
  const execute=f.db.store.executeSql, hint=f.db.archiveHint
  f.db.store.executeSql=(sql,args)=>sql.includes('citeora_app_metadata') && String(args?.[0]).startsWith('legacyRow:') ?
    f.run(sql,...args) : execute(sql,args)
  f.db.archiveHint=key=>key.startsWith('legacyRow:') ?
    f.all('SELECT metadataValue FROM citeora_app_metadata WHERE metadataKey=?',key)[0]?.metadataValue??'' : hint(key)
  const positions = new Map()
  const insert = f.db.store.insert, remove = f.db.store.delete
  f.db.queryPdfReadingState = id => positions.get(id)??null
  f.db.store.insert = (table,value)=>table==='pdf_reading_states' ?
    positions.set(value.articleId,{...value}).size : insert(table,value)
  f.db.store.delete = where=>where.table==='pdf_reading_states' ?
    Number(positions.delete(where.articleId)) : remove(where)
  f.db.getRestoreCandidates = () => [...f.rows.values()].filter(row=>row.doi===doi)
  const add = (n,metadata={},withPdf=true)=>{
    const id = f.add({doi,dateAdded:n*100,...metadata})
    if(withPdf) f.addPdf(String(n).repeat(8),pdf(n)).itemId = id
    return id
  }
  const accept = async text=>{
    f.transfer.readJsonlRecords = async(_,handle)=>{
      for(const [i,line] of text.trim().split('\n').entries()) await handle(line,i+1)
    }
    return f.transfer.importJsonlArchive('library.jsonl','root',{},true,false,undefined,undefined,undefined,[])
  }
  return Object.assign(f,{positions,addSibling:add,accept})
}
function legacy(text){
  const rows = lines(text)
  for(const line of rows) if(line.recordType==='item') delete line.origin
  return asText(rows)
}
function reverse(text){
  const rows = items(text).reverse()
  return asText(lines(text).map(line=>line.recordType==='item'?rows.shift():line))
}
function populate(a) {
  for(const n of [1,2]) {
    const id = a.addSibling(n)
    a.db.insertCollection('Folder '+n)
    a.run('INSERT INTO collection_articles VALUES (?,?)',n,id)
    a.run('INSERT INTO tags(name) VALUES (?)','Label '+n)
    a.run('INSERT INTO article_tags VALUES (?,?)',id,n)
    a.positions.set(id,{...reading(n*30),articleId:id})
    a.db.store.insert('pdf_annotations',{...marks('A'+n,31),articleId:id})
  }
}
function checkLocal(f){
  assert.equal(f.rows.size,2)
  for(const row of f.rows.values()) {
    const n = row.dateAdded/100
    assert.equal(f.positions.get(row.id).currentPage,n*30)
    assert.equal(f.db.queryPdfAnnotationSnapshot(row.id).annotationsJson,marks('A'+n,31).annotationsJson)
    assert.deepEqual(f.db.queryTagsByArticleId(row.id).map(t=>t.name),['Label '+n])
    const [folder] = f.db.queryCollectionIdsByArticleId(row.id)
    assert.equal(f.db.queryAllCollections().find(x=>x.id===folder).name,'Folder '+n)
    const [file] = f.db.queryAttachmentsByItemId(row.id)
    assert.equal(f.files.get(file.path),pdf(n))
  }
}
test('legacy metadata with two same-DOI sources matches PDFs, independent links and readers in reverse order',async t=>{
  const a=receiver(t), b=receiver(t)
  populate(a)
  b.addSibling(2)
  b.addSibling(1)
  const old=legacy((await a.save()).text)
  for(const text of [old,reverse(old),old]){
    const result=await b.accept(text)
    assert.ok(result.success,result.message)
    assert.equal(result.imported,0)
    checkLocal(b)
  }
  const updated=await b.save()
  assert.equal(new Set(items(updated.text).map(r=>r.origin)).size,2)
  assert.notEqual(updated.hash,(await b.accept(old)).contentSha)
  const c=receiver(t)
  await c.receive(updated)
  await c.receive(updated)
  assert.equal(c.rows.size,2)
  assert.equal((await c.save()).hash,updated.hash)
  for(const row of c.rows.values()) {
    const [version]=await c.db.pendingPdfVersions(row.id)
    assert.equal(version.digest,sha(pdf(row.dateAdded/100)))
    assert.equal(version.reading.currentPage,row.dateAdded/100*30)
  }
})
test('scoped cloud records survive fresh install and replay, scoped ZIP cannot cross owners',async t=>{
  const a=receiver(t), b=receiver(t)
  populate(a)
  const current=await a.save()
  await b.receive(current)
  await b.receive({...current,text:reverse(current.text)})
  assert.equal(b.rows.size,2)
  const keys=await Promise.all([...a.rows.values()].map(row=>a.transfer.artifactIdentity(row)))
  assert.notEqual(keys[0],keys[1])
  assert.ok(keys.every(k=>k.startsWith('doi2:')))
  const zip=await a.transfer.buildSingleItemArchiveJson(1,{})
  assert.equal(a.transfer.matchesItemMetadata(zip,keys[0]),true)
  assert.equal(a.transfer.matchesItemMetadata(zip,keys[1]),false)
  assert.equal(a.transfer.matchesItemMetadata(zip,'doi:'+doi),false)
  const verify=async (text,index)=>{
    const target=[...b.rows.values()].find(row=>row.dateAdded===(index+1)*100)
    assert.equal(await b.transfer.artifactIdentity(target),keys[index])
    b.transfer.readJsonlRecords=async(_,handle)=>{
      for(const [i,line] of text.trim().split('\n').entries()) await handle(line,i+1)
    }
    const result={}
    const row=await b.transfer.readItemPackage('root',keys[index],result,target,{})
    if(!row) assert.equal(result.zipIdentityMismatch,true)
    return !!row
  }
  for(const text of [zip,legacy(zip)]) {
    assert.equal(await verify(text,0),true)
    assert.equal(await verify(text,1),false)
  }
  const bad=lines(legacy(zip))
  const item=bad.find(r=>r.recordType==='item').item
  item.activeDigest=item.attachments[0].sha256=sha('unassigned')
  assert.equal(await verify(asText(bad),0),false)
})
test('same DOI and no identity proof never repurpose an unrelated local PDF',async t=>{
  const a=receiver(t),b=receiver(t)
  a.addSibling(1)
  a.addSibling(2)
  b.addSibling(3)
  const old=legacy((await a.save()).text)
  const result=await b.accept(old)
  assert.ok(result.success,result.message)
  assert.equal(result.imported,2)
  assert.equal((await b.accept(reverse(old))).imported,0)
  assert.equal(b.rows.size,3)
  assert.equal(b.files.get(b.attachments[0].path),pdf(3))
})
test('malformed duplicate cloud row or repeated UUID aborts without touching the local owners',async t=>{
  const a=receiver(t),b=receiver(t)
  populate(a)
  const current=await a.save()
  for(const cause of ['origin','sourceId']){
    const rows=lines(current.text)
    const [one,two]=rows.filter(r=>r.recordType==='item')
    if(cause==='origin') two.origin=one.origin
    else two.item.sourceId=one.item.sourceId
    const result=await b.accept(asText(rows))
    assert.equal(result.success,false)
    assert.equal(b.rows.size,0)
    assert.equal(b.db.queryAllCollections().length,0)
  }
})

test('a deleted DOI sibling cannot apply its deletion clock to the surviving copy',async t=>{
  const a=receiver(t),b=receiver(t)
  a.addSibling(1)
  a.addSibling(2)
  const current=await a.save()
  await b.receive(current)
  const before=await a.transfer.artifactIdentity(a.rows.get(2))
  a.rows.get(1).deletedAt=50
  const remaining=await a.save()
  const marker=lines(remaining.text).find(x=>x.recordType==='tombstone').tombstones[0]
  assert.equal(marker.origin,items(current.text).find(r=>r.item.sourceId===1).origin)
  await b.receive(remaining)
  const live=[...b.rows.values()].filter(row=>!row.deletedAt)
  assert.equal(live.length,1)
  assert.equal(live[0].dateAdded,200)
  assert.equal(await b.transfer.artifactIdentity(live[0]),before)
  await b.receive(remaining)
  assert.equal(b.rows.size,2)
  assert.equal([...b.rows.values()].filter(row=>!row.deletedAt).length,1)
})

test('an old DOI-only record with unique creation metadata matches the right local sibling even without a PDF',async t=>{
  const a=receiver(t), b=receiver(t)
  a.addSibling(1,{},false)
  a.addSibling(2,{},false)
  b.addSibling(2,{},false)
  b.addSibling(1,{},false)
  a.run("INSERT INTO tags(name) VALUES ('First')")
  a.run('INSERT INTO article_tags VALUES (1,1)')
  const old=legacy((await a.save()).text)
  for(const text of [old,reverse(old)]){
    const result=await b.accept(text)
    assert.ok(result.success,result.message)
    assert.equal(result.imported,0)
    assert.equal(b.rows.size,2)
    assert.deepEqual(b.db.queryTagsByArticleId(1),[])
    assert.equal(b.db.queryTagsByArticleId(2)[0].name,'First')
  }
})

test('older anonymous siblings stay distinct and retain the correct pending versions after replay',async t=>{
  const a=receiver(t), b=receiver(t)
  populate(a)
  const rows=lines(legacy((await a.save()).text))
  for(const line of rows) if(line.recordType==='item')line.item.item.doi=''
  const old=asText(rows)
  for(const text of [old,reverse(old)]){
    const result=await b.accept(text)
    assert.ok(result.success,result.message)
    assert.equal(b.rows.size,2)
  }
  for(const row of b.rows.values()){
    const [version]=await b.db.pendingPdfVersions(row.id)
    assert.equal(version.digest,sha(pdf(row.dateAdded/100)))
    assert.equal(b.db.queryTagsByArticleId(row.id)[0].name,'Label '+row.dateAdded/100)
  }
  assert.notEqual(await b.transfer.artifactIdentity(b.rows.get(1)),await b.transfer.artifactIdentity(b.rows.get(2)))
})

test('hash evidence takes priority over a coincidentally matching source number or creation date', async t=>{
  const a=receiver(t), b=receiver(t)
  populate(a)
  b.addSibling(2,{dateAdded:100})
  b.addSibling(1,{dateAdded:200})
  const old=legacy((await a.save()).text)
  const result=await b.accept(old)
  assert.ok(result.success,result.message)
  assert.equal(result.imported,0)
  assert.equal(b.positions.get(1).currentPage,60)
  assert.equal(b.positions.get(2).currentPage,30)
  assert.equal(b.db.queryTagsByArticleId(1)[0].name,'Label 2')
  assert.equal(b.db.queryTagsByArticleId(2)[0].name,'Label 1')
})

test('independent upgrades of one older DOI pair converge without duplicating or mixing files',async t=>{
  const old=receiver(t), a=receiver(t), b=receiver(t)
  populate(old)
  const initial=legacy((await old.save()).text)
  for(const f of [a,b]) {
    f.state.strategy='local'
    for(const n of f===a?[1,2]:[2,1]) f.addSibling(n)
    const result=await f.accept(f===a?initial:reverse(initial))
    assert.ok(result.success,result.message)
    assert.equal(result.imported,0)
    checkLocal(f)
  }
  for(const [sender,receiver] of [[a,b],[b,a],[a,b]]) {
    const result=await receiver.accept((await sender.save()).text)
    assert.ok(result.success,result.message)
    assert.equal(result.imported,0)
    checkLocal(receiver)
  }
})

test('first publication after deleting an unscoped DOI sibling leaves its live peer intact',async t=>{
  const a=receiver(t), b=receiver(t)
  a.addSibling(1)
  a.addSibling(2)
  a.rows.get(1).deletedAt=500
  const first=await a.save()
  const marker=lines(first.text).find(r=>r.recordType==='tombstone').tombstones[0]
  assert.ok(marker.origin)
  assert.ok(items(first.text)[0].origin)
  assert.notEqual(marker.origin,items(first.text)[0].origin)
  for(const snapshot of [first,await a.save()]) {
    await b.receive(snapshot)
    const live=[...b.rows.values()].filter(row=>!row.deletedAt)
    assert.equal(live.length,1)
    assert.equal(live[0].dateAdded,200)
    assert.equal(await b.transfer.artifactIdentity(live[0]),await a.transfer.artifactIdentity(a.rows.get(2)))
  }
})

test('legacy replay respects a scoped deletion on a replica with or without the trash row',async t=>{
  const a=receiver(t), b=receiver(t), c=receiver(t)
  populate(a)
  const initial=await a.save()
  await b.receive(initial)
  a.rows.get(1).deletedAt=500
  const removed=await a.save()
  for(const f of [b,c]) {
    await f.receive(removed)
    const result=await f.accept(legacy(initial.text))
    assert.ok(result.success,result.message)
    assert.equal(result.imported,0)
    const live=[...f.rows.values()].filter(row=>!row.deletedAt)
    assert.equal(live.length,1)
    assert.equal(live[0].dateAdded,200)
    const [version]=await f.db.pendingPdfVersions(live[0].id)
    assert.equal(version.digest,sha(pdf(2)))
    assert.equal(version.reading.currentPage,60)
  }
})

test('public ZIP retries verify the exact unbound sibling and reject stale pre-catalog keys',async t=>{
  const a=receiver(t)
  a.addSibling(1)
  const zip=await a.transfer.buildSingleItemArchiveJson(1,{})
  const key=await a.transfer.artifactIdentity(a.rows.get(1))
  a.addSibling(2)
  const read=async id=>{
    a.transfer.readJsonlRecords=async(_,handle)=>{
      for(const [i,line] of zip.trim().split('\n').entries()) await handle(line,i+1)
    }
    const result={}
    const match=await a.transfer.readItemPackage('root',key,result,a.rows.get(id),{})
    if(!match) assert.equal(result.zipIdentityMismatch,true)
    return !!match
  }
  assert.equal(await read(1),true)
  assert.equal(await read(2),false)
  await assert.rejects(a.transfer.buildSingleItemArchiveJson(2,{}),/shared DOI/)
  await a.save()
  assert.equal(await read(1),false)
  assert.equal(await read(2),false)
  assert.ok(await a.transfer.buildSingleItemArchiveJson(2,{}))
})

test('a paged-only store checks trashed DOI peers, and an actual SQL error blocks publication',async t=>{
  const a=side(t,false)
  a.add({doi})
  a.add({doi:'https://doi.org/'+doi.toUpperCase(),deletedAt:500})
  a.addPdf('11111111',pdf(1))
  a.db.store.querySql=undefined
  await assert.rejects(a.transfer.buildSingleItemArchiveJson(1,{}),/shared DOI/)
  a.rows.delete(2)
  assert.ok(await a.transfer.buildSingleItemArchiveJson(1,{}))
  a.db.store.querySql=()=>{throw new Error('identity query unavailable')}
  await assert.rejects(a.transfer.buildSingleItemArchiveJson(1,{}),/identity query unavailable/)
})
